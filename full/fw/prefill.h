// The projection DMA owns ordinary work RAM from the doorbell through
// final write response. IO[40] reads the capacity and writes count - 1.
typedef enum { QA, QB, KV, OA, OB } Projection;
static void project_tile(Tensor w,Projection op,int n,int rows,int k,int group){
    point(0,w.w);point(1,w.s);
    IO[6]=k;IO[7]=rows|(FP8<<24);
    for(int t=0;t<n;t++){
        TokenContext *c=&context[t];
        float *src,*dst;
        switch(op){
            case QA:src=c->input;dst=c->rank;break;
            case QB:src=c->rank;dst=c->query;break;
            case KV:src=c->input;dst=c->local_kv;break;
            case OA:src=c->heads+group*k;dst=c->reduced+group*rows;break;
            default:src=c->reduced;dst=c->output;break;
        }
        IO[32+t]=(u32)(uintptr_t)src;
        IO[36+t]=(u32)(uintptr_t)dst;
    }
    // Compiler barriers complement the SoC's posted-store fence and
    // per-line invalidation. No CPU access retires during the transfer.
    __asm__ volatile("" ::: "memory");
    IO[40]=n-1;
    if(IO[15]&32)stop(0x120);
    __asm__ volatile("" ::: "memory");
}

static int step_tile(int first,int n,int need_logits){
    for(int t=0;t<n;t++){
        bind_token(t);
        embed(first+t);
    }
    for(int i=0;i<LAYERS;i++){
        const Layer*l=MODEL->layer+i;
        IO[3]=(first<<8)|i;
        for(int t=0;t<n;t++){
            int pos=first+t;
            bind_token(t);
            if(i==1 || i==14)engram(l,i==14,pos);
            mix(l->hc[0]);
            norm(x,H,l->norm[0]);
            prepare_attention(l,i,pos);
        }
        project_tile(l->qa,QA,n,Q,H,0);
        for(int t=0;t<n;t++){
            bind_token(t);
            // Compressed slots are append-only. Limit the visible prefix
            // by this position, including when a compression pair spans tiles.
            prepare_query(l,i,first+t);
        }
        project_tile(l->qb,QB,n,N*D,Q,0);
        project_tile(l->kv,KV,n,D,H,0);
        for(int t=0;t<n;t++){
            int pos=first+t;
            bind_token(t);
            // Stage KV separately so even T > WIN cannot overwrite a value
            // needed by an earlier query. Publish exactly one position here.
            float *w=window[i][pos%WIN];
            memcpy(w,context[t].local_kv,D*sizeof(float));
            attention_heads(l,i,pos,w);
        }
        for(int g=0;g<G;g++){
            const int width=N*D/G;
            Tensor group={l->oa.w+g*O*width,l->oa.s+g*(O/32)*(width/32)};
            project_tile(group,OA,n,O,width,g);
        }
        for(int t=0;t<n;t++)quant8(context[t].reduced,G*O);
        project_tile(l->ob,OB,n,H,G*O,0);
        for(int t=0;t<n;t++){
            bind_token(t);
            expand();
            mix(l->hc[1]);
            norm(x,H,l->norm[1]);
            // Keep top-6 selection, expert order and alpha local to a token.
            moe(l,x,y);
            expand();
        }
    }
    bind_token(n-1);
    return need_logits ? predict() : 0;
}
