// Single-query sparse indexer. Each source owns a logical region of 2^20
// slots. A slot holds the decoded KV and its index key, in separate fields.
_Static_assert((D+ID)*sizeof(float)<=4096,"KV page layout");
static volatile float *slot_at(int src,int index){
    IO[30]=16+src*16+(index>>16);
    return (volatile float*)(uintptr_t)(0x10000000u+((index&65535u)<<12));
}

static float iq[IH*ID],iw[IH],ik[ID],gather[KEEP][D];
static unsigned char candidate[(MAXLEN+BS-1)/BS];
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
    quant4(ik,ID,32);
    rotate(tmp,D,first_pos,1,0);
    quant4(tmp,D,16);
    volatile float*slot=slot_at(src,index);
    for(int i=0;i<D;i++)slot[i]=tmp[i];
    for(int i=0;i<ID;i++)slot[D+i]=ik[i];
}
static void select_slots(const Layer*l,int layer,int src,int pos,int count){
    if(count<=KEEP){
        for(int i=0;i<count;i++)chosen[i]=i;
    }else{
        linear(l->iq,qr,iq,IH*ID,Q,FP8,1);
        float factor=invsqrt((float)(IH*ID));
        for(int h=0;h<IH;h++){
            rotate(iq+h*ID,ID,pos,1,0);
            quant4(iq+h*ID,ID,32);
            iw[h]=bf(iw[h]*factor);
        }
        int np=0,nb=0;
        float peak=-1e30f;
        for(int i=0;i<count;i++){
            if(layer>20 && !candidate[i/BS])continue;
            volatile float*slot=slot_at(src,i);
            for(int j=0;j<ID;j++)ik[j]=slot[D+j];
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
        volatile float*slot=slot_at(src,chosen[j]);
        for(int d=0;d<D;d++)gather[j][d]=slot[d];
    }
}
