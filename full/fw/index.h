// Four sources, two 256 MiB banks per source. A 512-byte slot holds
// 256+32 bytes of KV and 64+4 bytes of index data at full dimensions.
enum { KV_WORDS=D/8+(D/16+3)/4, KEY_WORDS=ID/8+(ID/32+3)/4 };
_Static_assert(D%16==0 && ID%32==0 && MAXLEN<=(1<<20),"KV dimensions");
_Static_assert((KV_WORDS+KEY_WORDS)*sizeof(u32)<=512,"KV slot layout");
static u32 slot_bank(int src,int index){return 16+src*2+(index>>19);}
static u32 slot_offset(int index){return (index&0x7ffffu)<<9;}
static volatile u32 *slot_at(int src,int index){
    IO[30]=slot_bank(src,index);
    return (volatile u32*)(uintptr_t)(0x10000000u+slot_offset(index));
}

static float iq[IH*ID],ik[ID];
#ifndef DS_PREFILL
static float iw[IH],gather[KEEP][D];
static unsigned char candidate[(MAXLEN+BS-1)/BS];
#endif
static int chosen[KEEP];
typedef struct {float score;int idx;} Hit;
static Hit positions[KEEP],blocks[BLOCKS];
static int weaker(Hit a,Hit b){
    return a.score<b.score || (a.score==b.score && a.idx>b.idx);
}
// Bounded min-heap. The root is always the worst retained score.
static int insert(Hit*h,int n,int capacity,float score,int idx){
    Hit v={score,idx};
    if(n<capacity){
        int c=n;
        while(c && weaker(v,h[(c-1)/2])){
            h[c]=h[(c-1)/2]; c=(c-1)/2;
        }
        h[c]=v;return n+1;
    }
    if(!weaker(h[0],v))return n;
    int p=0;
    while(2*p+1<n){
        int c=2*p+1;
        if(c+1<n && weaker(h[c+1],h[c]))c++;
        if(!weaker(h[c],v))break;
        h[p]=h[c];p=c;
    }
    h[p]=v;return n;
}
static void write_cache(const Layer*l,int src,int index,int first_pos){
    linear(l->ik,tmp,ik,ID,D,BF16,1);
    norm(ik,ID,l->ikn);
    rotate(ik,ID,first_pos,1,0);
    rotate(tmp,D,first_pos,1,0);
    volatile u32*slot=slot_at(src,index);
    quant4(tmp,D,16,slot);
    quant4(ik,ID,32,slot+KV_WORDS);
}
static void select_slots(const Layer*l,int layer,int src,int pos,int count){
    if(count<=KEEP){
        for(int i=0;i<count;i++)chosen[i]=i;
    }else{
#ifdef DS_PREFILL
        // QB will read the same unmodified rank vector later in the layer.
        projection_one(l->iq,qr,iq,IH*ID,Q);
#else
        linear(l->iq,qr,iq,IH*ID,Q,FP8,1);
#endif
        float factor=invsqrt((float)(IH*ID));
        for(int h=0;h<IH;h++){
            rotate(iq+h*ID,ID,pos,1,0);
            quant4(iq+h*ID,ID,32,0);
            iw[h]=bf(iw[h]*factor);
        }
        int np=0,nb=0;
        float peak=-1e30f;
        for(int i=0;i<count;i++){
            if(layer>20 && !candidate[i/BS])continue;
            unpack4(ik,ID,32,slot_at(src,i)+KV_WORDS);
            float score=0;
            for(int h=0;h<IH;h++){
                float dot=0;
                for(int j=0;j<ID;j++)dot+=iq[h*ID+j]*ik[j];
                if(dot>0)score+=bf(dot)*iw[h];
            }
            np=insert(positions,np,KEEP,score,i);
            if(layer==20){
                if(score>peak)peak=score;
                if(i+1==count || (i+1)%BS==0){
                    // The newest block is mandatory even when only partially filled.
                    nb=insert(blocks,nb,BLOCKS,i+1==count?1e35f:peak,i/BS);
                    peak=-1e30f;
                }
            }
        }
        if(layer==20){
            memset(candidate,0,(count+BS-1)/BS);
            for(int j=0;j<nb;j++)candidate[blocks[j].idx]=1;
        }
        if(np!=KEEP)stop(0x201);
        for(int j=0;j<np;j++){
            int p=j;
            while(p && chosen[p-1]>positions[j].idx){
                chosen[p]=chosen[p-1];p--;
            }
            chosen[p]=positions[j].idx;
        }
    }
    int take=count<KEEP?count:KEEP;
    for(int j=0;j<take;j++){
        unpack4(gather[j],D,16,slot_at(src,chosen[j]));
    }
}
