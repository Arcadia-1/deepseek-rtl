typedef enum { QA, QB, KV, OA, OB } Projection;
static void project_tile(Tensor w,Projection op,int n,int rows,int k,int group){
    projection_shape(w,rows,k);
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
        projection_slot(t,src,dst);
    }
    projection_run(n);
}

static int step_tile(int first,int n,int need_logits){
    for(int t=0;t<n;t++){
        bind_token(t);
        embed(first+t);
    }
    for(int i=0;i<LAYERS;i++){
        const Layer*l=MODEL->layer+i;
        IO[3]=(first<<8)|i;
#ifdef DS_PROFILE_PHASES
        profile_layer=(first<<8)|i;
#endif
        for(int t=0;t<n;t++){
            int pos=first+t;
            bind_token(t);
            if(i==1 || i==14)engram(l,i==14,pos);
            PHASE(1);mix(l->hc[0]);
            PHASE(2);norm(x,H,l->norm[0]);
            prepare_attention(l,i,pos);
        }
        PHASE(5);project_tile(l->qa,QA,n,Q,H,0);
        for(int t=0;t<n;t++){
            bind_token(t);
            // Compressed slots are append-only. Limit the visible prefix
            // by this position, including when a compression pair spans tiles.
            prepare_query(l,i,first+t);
        }
        PHASE(6);project_tile(l->qb,QB,n,N*D,Q,0);
        PHASE(7);project_tile(l->kv,KV,n,D,H,0);
        for(int t=0;t<n;t++){
            int pos=first+t;
            bind_token(t);
            // Stage KV separately so even T > WIN cannot overwrite a value
            // needed by an earlier query. Publish exactly one position here.
            float *w=window[i][pos%WIN];
            memcpy(w,context[t].local_kv,D*sizeof(float));
            attention_heads(l,i,pos,w);
        }
        PHASE(9);
        for(int g=0;g<G;g++){
            const int width=N*D/G;
            Tensor group={l->oa.w+g*O*width,l->oa.s+g*(O/32)*(width/32)};
            project_tile(group,OA,n,O,width,g);
        }
        PHASE(10);project_tile(l->ob,OB,n,H,G*O,0);
        for(int t=0;t<n;t++){
            bind_token(t);
            PHASE(11);expand();
            PHASE(12);mix(l->hc[1]);
            PHASE(2);norm(x,H,l->norm[1]);
            // Keep top-6 selection, expert order and alpha local to a token.
            moe(l,x,y);
            PHASE(11);expand();
        }
    }
    bind_token(n-1);
    return need_logits ? predict() : 0;
}
