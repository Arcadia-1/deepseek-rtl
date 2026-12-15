// Freestanding RV32IMC inference firmware. No host math callbacks or libc.
#include "model.h"
#ifdef DS_PROFILE_PHASES
// Diagnostic ELF only. Bits 27:0 retain the position and layer protocol.
static u32 profile_layer;
#define PHASE(id) do { IO[3]=profile_layer|((u32)(id)<<28); } while(0)
#else
#define PHASE(id) ((void)0)
#endif
typedef u32 alias_word __attribute__((__may_alias__));
void *memcpy(void *dst,const void *src,unsigned n){
    unsigned char *d=dst;
    const unsigned char *s=src;
    if(!(((uintptr_t)d|(uintptr_t)s)&3)){
        while(n>=4){
            *(alias_word*)d=*(const alias_word*)s;
            d+=4;s+=4;n-=4;
        }
    }
    while(n--)*d++=*s++;
    return dst;
}
void *memset(void *dst,int b,unsigned n){
    unsigned char *d=dst;
    while(n && ((uintptr_t)d&3)){*d++=(unsigned char)b;n--;}
    u32 word=0x01010101u*(unsigned char)b;
    while(n>=4){*(alias_word*)d=word;d+=4;n-=4;}
    while(n--)*d++=(unsigned char)b;
    return dst;
}
static float invsqrt(float x){
    float y=val(0x5f375a86-(bits(x)>>1));
    for(int i=0;i<4;i++) y*=1.5f-0.5f*x*y*y;
    return y;
}
static float expf0(float x){
    if(x< -80.f) return 0;
    if(x>80.f) x=80.f;
    int e=(int)(x*1.44269504089f+(x<0?-.5f:.5f));
    float z=(x-e*.693145751953125f)-e*1.42860676e-6f;
    float r=1+z*(1+z*(.5f+z*(1.f/6+z*(1.f/24+z*(1.f/120+z/720)))));
    return r*val((u32)(e+127)<<23);
}
static float sigmoid(float x){return 1/(1+expf0(-x));}
enum { MixCoeff=41, MixStreams=42, MixVector=43, MixStart=44, DotStart=45, DotCapacity=46 };
#ifdef DS_DOT
_Static_assert(4*H<=20480 && Q<=20480 && D<=20480 && ID<=20480 &&
               H%32==0 && Q%32==0 && D%32==0 && ID%32==0,"ordered dot dimensions");
#endif
// Only use for BF16 values stored in padded FP32 slots. Preserve the
// sequential add order, including the initial addition to positive zero.
static float ordered_dot(const float*a,const float*b,int n){
#ifdef DS_DOT
    IO[MixStreams]=(u32)(uintptr_t)a;
    IO[MixVector]=(u32)(uintptr_t)b;
    __asm__ volatile("" ::: "memory");
    IO[DotStart]=n;
    u32 result=IO[DotStart];
    __asm__ volatile("" ::: "memory");
    return val(result);
#else
    float sum=0;
    for(int j=0;j<n;j++)sum+=a[j]*b[j];
    return sum;
#endif
}
static float rms(const float*x,int n){
    return invsqrt(ordered_dot(x,x,n)/n+1e-20f);
}
static void norm(float*x,int n,Tensor w){
    float r=rms(x,n);
#ifdef DS_RMS_SCALE
    // Validate the full tensor before splitting it. A carry at a chunk
    // boundary must never select a different shard or truncate a pointer.
    if((w.w>>46) || ((w.w^(w.w+2u*n-1))>>40))stop(0x123);
    for(int j=0;j<n;j+=512){
        unsigned length=n-j<512?n-j:512;
        u64 gain=w.w+2u*j;
        IO[MixCoeff]=bits(r);
        IO[MixStreams]=(u32)gain;
        IO[MixVector]=(u32)(uintptr_t)(x+j);
        __asm__ volatile("" ::: "memory");
        IO[MixStart]=(1u<<31)|((length/32)<<24)|(u32)(gain>>32);
        (void)IO[MixCoeff];
        __asm__ volatile("" ::: "memory");
    }
#else
    for(int j=0;j<n;j++)x[j]=bf(x[j]*r*bload(w.w,j));
#endif
}
static float decode8(unsigned code){
    int e=(code>>3)&15;
    float v=e ? val(((u32)(e+120)<<23)|((code&7)<<20)) : (code&7)/512.f;
    return code&128 ? -v : v;
}
static float e4(float x){
    float t=ab(x);
    if(t>=448) t=448;
    else if(t<.015625f){
        float y=t*512; int m=(int)y;
        if(y-m>.5f || (y-m==.5f && (m&1)))m++;
        t=m/512.f;
    }else{
        u32 b=bits(t); t=val((b+0x7ffff+((b>>20)&1))&0xfff00000);
    }
    return x<0?-t:t;
}
// The fast path only changes the exponent of normal binary32 values.
// Keep IEEE rounding at underflow, overflow and non-finite boundaries.
static inline float shift_scale(float x,int delta,float scale,int divide){
    u32 u=bits(x);
    int e=(u>>23)&255;
    if((unsigned)(e-1)<254 && (unsigned)(e+delta-1)<254)
        return val(u+((u32)delta<<23));
    if(!(u<<1))return x;
    return divide ? x/scale : x*scale;
}
static inline float normalize_bf(float x,float sum,float inv){
    // One rounded reciprocal and product can perturb the last binary32
    // bits. Near a BF16 midpoint use the original single division.
    float approx=x*inv;
    u32 b=bits(approx);
    if((((b>>23)&255)-1u)>=254 || ((b&65535)-0x7ffcu)<=8u)
        return bf(x/sum);
    return bf(approx);
}
static void quant8(float *x,int n){
    for(int i=0;i<n;i+=32){
        float m=.0001f;
        for(int j=i;j<i+32;j++) if(ab(x[j])>m)m=ab(x[j]);
        float scale=val(bits(m/448.f)&0x7f800000);
        if(scale*448<m)scale*=2;
        int delta=(int)(bits(scale)>>23)-127;
        for(int j=i;j<i+32;j++){
            float code=e4(shift_scale(x[j],-delta,scale,1));
            x[j]=shift_scale(code,delta,scale,0);
        }
    }
}
static u32 encode8(float a);
static const float fp4[]={0,.5f,1,1.5f,2,3,4,6};
// Queries are quantized in place. Cached vectors use little-endian E2M1
// nibbles followed by one scale byte per group, rounded up to a word.
static void quant4(float *x,int n,int group,volatile u32 *dst){
    u32 scales=0;
    for(int i=0;i<n;i+=group){
        float m=group==16 ? 6.f/512 : 6.f*0x1p-126f;
        for(int j=i;j<i+group;j++) if(ab(x[j])>m)m=ab(x[j]);
        float s;
        if(group==16)s=e4(m/6);
        else{
            s=val(bits(m/6)&0x7f800000);
            if(s*6<m)s*=2;
        }
        if(dst){
            int g=i/group;
            u32 code=group==16 ? encode8(s) : bits(s)>>23;
            scales|=code<<((g&3)*8);
            if((g&3)==3 || i+group==n){
                dst[n/8+g/4]=scales;
                scales=0;
            }
        }
        // E4M3 scales and powers of two represent every scaled midpoint
        // exactly. Use positive float bit order, retaining even-code ties.
        static const float mid[7]={.25f,.75f,1.25f,1.75f,2.5f,3.5f,5.f};
        u32 threshold[7];
        for(int k=0;k<7;k++)threshold[k]=bits(mid[k]*s);
        u32 word=0;
        for(int j=i;j<i+group;j++){
            int k=0; u32 v=bits(x[j])&0x7fffffff;
            while(k<7){
                if(v<threshold[k] || (v==threshold[k] && !(k&1)))break;
                k++;
            }
            if(dst){
                word|=(u32)(k|(x[j]<0 ? 8 : 0))<<((j&7)*4);
                if((j&7)==7){dst[j/8]=word;word=0;}
            }else x[j]=bf((x[j]<0?-s:s)*fp4[k]);
        }
    }
}
static void unpack4(float *x,int n,int group,const volatile u32 *src){
    u32 scales=0;
    for(int i=0;i<n;i+=group){
        int g=i/group;
        if((g&3)==0)scales=src[n/8+g/4];
        u32 code=scales&255;
        scales>>=8;
        float s=group==16 ? decode8(code) : val(code<<23);
        for(int j=i;j<i+group;j+=8){
            u32 word=src[j/8];
            for(int k=0;k<8;k++,word>>=4)
                x[j+k]=bf(((word&8)?-s:s)*fp4[word&7]);
        }
    }
}
static void linear(Tensor w,const float*x,float*y,int n,int k,int fmt,int rounded){
    point(0,w.w);point(1,w.s);
    IO[6]=k; IO[7]=n|(fmt<<24);
    for(int j=0;j<k;j++) IO[4]=bits(x[j])>>16;
    IO[5]=1;
    for(int j=0;j<n;j++){
        float z=val(IO[8]); y[j]=rounded?bf(z):z;
    }
    if(IO[15]&32)stop(0x120);
}
// Alternate frontend uses dense BF16 projection for out-of-range fixed gates.
// log(1+v) = 2*atanh(v/(2+v)); here v <= 1.
static float gate_score(float a){
    float v=expf0(-ab(a)),t=v/(2+v),z=t*t;
    float log1p=2*t*(1+z*(1.f/3+z*(1.f/5+z*(1.f/7+z*(1.f/9+z/11)))));
    float r=(a>0?a:0)+log1p;
    return r*invsqrt(r);
}
static u32 encode8(float a){
    u32 mag=bits(a)&0x7fffffffu;
    if(mag>0x7f800000u)return 0x7f; // E4M3FN NaN must fit in its lane
    if(mag==0x7f800000u)return 0x7e|((bits(a)>>24)&128);
    float v=ab(e4(a));
    u32 code=v<.015625f?(u32)(v*512):((bits(v)>>20)-(120<<3));
    return (code&127)|(a<0?128:0);
}
static void alternate_gate(const Layer*l,const float*x){
    static float score[384];
    linear(l->gate,x,score,384,H,BF16,0);
    IO[9]=0x10000|(H/32)|((F/32)<<8);
    for(int i=0;i<384;i++){
        float b=fload(l->bias.w,i)*65536;
        IO[28]=(u32)(int)(b+(b<0?-.5f:.5f));
        IO[10]=(u32)(gate_score(score[i])*65536+.5f);
    }
    for(int j=0;j<H;j+=32){
        float m=.0001f;
        for(int k=0;k<32;k++)if(ab(x[j+k])>m)m=ab(x[j+k]);
        float scale=val(bits(m/448.f)&0x7f800000);
        if(scale*448<m)scale*=2;
        int delta=(int)(bits(scale)>>23)-127;
        IO[29]=bits(scale)>>23;
        for(int k=0;k<32;k+=8){
            u64 word=0;
            for(int b=0;b<8;b++)
                word|=(u64)encode8(shift_scale(x[j+k+b],-delta,scale,1))<<(8*b);
            IO[28]=word>>32;IO[10]=(u32)word;
        }
    }
}
static u32 dispatch(const Layer*l,float*y){
    PHASE(14);
    for(int p=0;p<7;p++){
        int e=IO[12]&511;
        if(e>384 || (e==384)!=(p==6)) stop(0x181);
        for(int j=0;j<3;j++){
            Tensor t=l->expert[e][j];point(2*j,t.w);point(2*j+1,t.s);
        }
        IO[13]=1;
    }
    for(int j=0;j<H;j++)y[j]=val(IO[14]<<16);
    return IO[15];
}
static void moe(const Layer*l,const float*x,float*y){
    PHASE(13);
    int wide=0;
    for(int j=0;j<H;j++)if(ab(x[j])>=32)wide=1;
    if(!wide){
        IO[9]=(H/32)|((F/32)<<8);
        for(int j=0;j<H;j++)IO[10]=bits(x[j])>>16;
        // The burst front end retains all 384 biases during a single DMA.
        u32 gate_table=IO[31]&1;
        for(int e=0;e<384;e++){
            float b=fload(l->bias.w,e)*65536;
            u32 value=(u32)(int)(b+(b<0?-.5f:.5f));
            if(gate_table) IO[31]=value;
            else{
                point(0,l->gate.w+2*H*e);
                IO[11]=value;
            }
        }
        if(gate_table){
            point(0,l->gate.w);
            IO[11]=0;
        }
        u32 e=dispatch(l,y);
        if(!e)return;
        if(!(e&16))stop(0x100|e);
    }
    PHASE(13);
    alternate_gate(l,x);
    u32 err=dispatch(l,y);
    if(err)stop(0x100|err);
}

#ifdef DS_PREFILL
// Every context owns its scores, candidate mask and retrieved vectors until
// the next index-source layer. The causal ring and compression pairs stay
// sequence-local and are updated in increasing position order.
#include "projection.h"
typedef struct {
    float streams[4*H], input[H], output[H], query[N*D], rank[Q], heads[N*D], reduced[G*O];
    float local_kv[D], before[4], after[4], mixing[4][4], index_weight[IH];
    float retrieved[KEEP][D];
    unsigned char candidates[(MAXLEN+BS-1)/BS];
} TokenContext;
_Static_assert(__builtin_offsetof(TokenContext,streams)==0,"trace requires streams first");
#ifndef REDUCED
// The block-0 debugger reads the first live context, never the pointer globals.
_Static_assert(__builtin_offsetof(TokenContext,input)==20480*4 &&
               __builtin_offsetof(TokenContext,output)==25600*4 &&
               __builtin_offsetof(TokenContext,before)==106240*4,"block-0 capture offsets");
#endif
static TokenContext context[Tile] __attribute__((aligned(64)));
static float *residual,*x,*y,*q,*qr,*o,*low,*pre,*post,(*comb)[4],*iw,(*gather)[D];
static unsigned char *candidate;
static void bind_token(int t){
    TokenContext *c=&context[t];
    residual=c->streams; x=c->input; y=c->output; q=c->query;
    qr=c->rank; o=c->heads; low=c->reduced;
    pre=c->before; post=c->after; comb=c->mixing;
    iw=c->index_weight; gather=c->retrieved; candidate=c->candidates;
}
#else
static float residual[4*H], x[H], y[H], q[N*D], qr[Q], o[N*D], low[G*O];
static float pre[4],post[4],comb[4][4];
#endif
static float window[40][WIN][D];
static float pending[3][D], gate0[3][D], tmp[D], gate1[D];
static float eg_in[24*EG],eg_out[5*H];
// RAM scratch region visible to a system debugger after each token.
#define logits ((volatile float*)0x05400000u)
_Static_assert(0x05400000u+V*sizeof(float)<=0x05800000u,"logits overlap prompt");
static u32 seq[MAXLEN];

#ifdef DS_RESIDUAL
_Static_assert(H>0 && H<=5120 && H%32==0,"residual DMA dimensions");
static void transform(int expansion){
    for(int i=0;i<4;i++) IO[MixCoeff]=bits(expansion ? post[i] : pre[i]);
    if(expansion)
        for(int k=0;k<4;k++)
            for(int i=0;i<4;i++) IO[MixCoeff]=bits(comb[k][i]);
    IO[MixStreams]=(u32)(uintptr_t)residual;
    IO[MixVector]=(u32)(uintptr_t)(expansion ? y : x);
    __asm__ volatile("" ::: "memory");
    IO[MixStart]=H|(expansion<<16);
    (void)IO[MixCoeff];
    __asm__ volatile("" ::: "memory");
}
#endif
static void collapse(void){
#ifdef DS_RESIDUAL
    transform(0);
#else
    for(int j=0;j<H;j++){
        float z=0;for(int i=0;i<4;i++) z+=pre[i]*residual[i*H+j];
        x[j]=bf(z);
    }
#endif
}
static void mix(const Tensor*t){
    // Collapse with previous pre coefficients before replacing them.
    collapse();
    float a[24],s[3],r=rms(residual,4*H);
    linear(t[0],residual,a,24,4*H,FP32,0);
    for(int i=0;i<3;i++)s[i]=fload(t[1].w,i);
    for(int i=0;i<24;i++)a[i]=a[i]*r*s[i<4?0:i<8?1:2]+fload(t[2].w,i);
    for(int i=0;i<4;i++){
        pre[i]=sigmoid(a[i])+1e-6f;
        post[i]=2*sigmoid(a[i+4]);
        float m=a[8+4*i],sum=0;
        for(int j=1;j<4;j++)if(a[8+4*i+j]>m)m=a[8+4*i+j];
        for(int j=0;j<4;j++)sum+=(comb[i][j]=expf0(a[8+4*i+j]-m));
        for(int j=0;j<4;j++)comb[i][j]=comb[i][j]/sum+1e-6f;
    }
    for(int it=0;it<20;it++){
        if(it)for(int i=0;i<4;i++){
            float sum=1e-6f;
            for(int j=0;j<4;j++)sum+=comb[i][j];
            for(int j=0;j<4;j++)comb[i][j]/=sum;
        }
        for(int j=0;j<4;j++){
            float sum=1e-6f;
            for(int i=0;i<4;i++)sum+=comb[i][j];
            for(int i=0;i<4;i++)comb[i][j]/=sum;
        }
    }
}
static void expand(void){
#ifdef DS_RESIDUAL
    transform(1);
#else
    for(int j=0;j<H;j++){
        float old[4];
        for(int i=0;i<4;i++) old[i]=residual[i*H+j];
        for(int i=0;i<4;i++){
            float z=post[i]*y[j];
            for(int k=0;k<4;k++)z+=comb[k][i]*old[k];
            residual[i*H+j]=bf(z);
        }
    }
#endif
}
static void engram(const Layer*l,int which,int pos){
    u64 hash=0;u32 offset=0;
    for(int back=0;back<4;back++){
        hash^=MULT[4*which+back]*MAP[back>pos?2:seq[pos-back]];
        if(!back)continue;
        for(int head=0;head<8;head++){
            int c=(back-1)*8+head;
            u32 prime=PRIMES[24*which+c],row=offset+(u32)(hash%prime);
            offset+=prime;
            u64 pw=l->table.w+(u64)row*EG,ps=l->table.s+(u64)row*(EG/32);
            for(int j=0;j<EG;j+=32){
                u32 e=byte_at(ps+j/32);
                float sc=e?val(e<<23):val(0x400000);
                for(int k=0;k<32;k++)eg_in[c*EG+j+k]=bf(decode8(byte_at(pw+j+k))*sc);
            }
        }
    }
#ifdef DS_PREFILL
    projection_one(l->ew,eg_in,eg_out,5*H,24*EG);
#else
    quant8(eg_in,24*EG);
    linear(l->ew,eg_in,eg_out,5*H,24*EG,FP8,1);
#endif
    for(int i=0;i<4;i++){
        float *v=residual+i*H,*key=eg_out+i*H;
        float a=0;
        for(int j=0;j<H;j++)a+=v[j]*key[j]*bload(l->eq.w,i*H+j)*bload(l->ek.w,i*H+j);
        a*=rms(v,H)*rms(key,H)*invsqrt((float)H);
        float b=ab(a)<1e-6f?1e-6f:ab(a);
        float gate=sigmoid((a<0?-b:b)*invsqrt(b));
        for(int j=0;j<H;j++)v[j]=bf(v[j]+gate*eg_out[4*H+j]);
    }
}
static void rotate(float*v,int dim,int pos,int yarn,int inverse){
    const float*t=ROT+(yarn*(INFO[0]+INFO[1])+pos)*R;
    v+=dim-R;
    for(int j=0;j<R;j+=2){
        float a=v[j],b=v[j+1],c=t[j],s=inverse?-t[j+1]:t[j+1];
        v[j]=bf(a*c-b*s);v[j+1]=bf(a*s+b*c);
    }
}
#include "index.h"
static void compress(const Layer*l,int pos,int src){
    int pair=src!=3;
    linear(l->ck,x,tmp,D,H,BF16,!pair);
    if(pair){
        linear(l->cg,x,gate1,D,H,BF16,0);
        if(!(pos&1)){
            memcpy(pending[src],tmp,sizeof tmp);
            memcpy(gate0[src],gate1,sizeof gate1);
            return;
        }
        for(int j=0;j<D;j++){
            float w=sigmoid(gate0[src][j]-gate1[j]);
            tmp[j]=bf(pending[src][j]*w+tmp[j]*(1-w));
        }
    }
    norm(tmp,D,l->cn);
    write_cache(l,src,pos>>pair,pos-pair);
}
static int source_id(int layer){
    return layer<2?-1:layer<8?0:layer<14?1:layer<20?2:3;
}
static int compressed_count(int src,int pos){
    return src<0?0:(pos+1)/(src==3?1:2);
}
static int updates_index(int layer){
    return layer==2||layer==8||layer==14||layer==20||
           layer==24||layer==28||layer==32||layer==36;
}
static void prepare_attention(const Layer*l,int layer,int pos){
    PHASE(3);
    int src=source_id(layer),count=compressed_count(src,pos);
    int index_source=updates_index(layer);
    if(index_source && count>KEEP)linear(l->iw,x,iw,IH,H,BF16,1);
    if(layer==2||layer==8||layer==14||layer==20)compress(l,pos,src);
#ifndef DS_PREFILL
    PHASE(4);quant8(x,H);
#endif
}
static void prepare_query(const Layer*l,int layer,int pos){
    int src=source_id(layer),count=compressed_count(src,pos);
    int index_source=updates_index(layer);
    PHASE(2);norm(qr,Q,l->qn);
#ifndef DS_PREFILL
    PHASE(4);quant8(qr,Q);
#endif
    PHASE(3);
    if(index_source){
#ifdef DS_LONG_WINDOW
        // Diagnostic images expose the actual querying position inside
        // the tile. Fence each interval so external reads are attributable.
        IO[3]=0x80000000u|((u32)pos<<8)|layer;
#endif
        select_slots(l,layer,src,pos,count);
#ifdef DS_LONG_WINDOW
        IO[3]=0x40000000u|((u32)pos<<8)|layer;
#endif
    }
}
#ifdef DS_VALUES
// The CPU's private stack is outside the DMA aperture. Keep the scatter
// list in linker-allocated RAM and fence its reuse at command completion.
typedef struct { u32 address, probability; } ValueSlot;
static ValueSlot values[WIN+KEEP] __attribute__((aligned(8)));
_Static_assert(sizeof(ValueSlot)==8 && WIN+KEEP<=640 && D<=512 && D%32==0,
               "attention value DMA dimensions");
static void sum_values(int n,float *out,float sum){
    u32 command=D|(1u<<17)|((u32)n<<18);
#ifdef DS_RAW_VALUES
    (void)sum;
#else
    // Include the sink and use the unrounded exponentials, as in the CPU path.
    IO[MixCoeff]=bits(sum);
    command|=1u<<28;
#endif
    IO[MixStreams]=(u32)(uintptr_t)values;
    IO[MixVector]=(u32)(uintptr_t)out;
    __asm__ volatile("" ::: "memory");
    IO[MixStart]=command;
    (void)IO[MixCoeff];
    __asm__ volatile("" ::: "memory");
}
#endif
static void attention_heads(const Layer*l,int layer,int pos,float*w){
    int src=source_id(layer),count=compressed_count(src,pos);
    if(count>KEEP)count=KEEP;
    int local=pos+1<WIN?pos+1:WIN;
    PHASE(2);norm(w,D,l->kn);
    PHASE(8);rotate(w,D,pos,src>=0,0);
    PHASE(4);quant8(w,D);
    PHASE(8);
    const float* slots[WIN+KEEP];
    for(int i=0;i<local;i++)slots[i]=window[layer][(pos+1-local+i)%WIN];
    for(int i=0;i<count;i++)slots[i+local]=gather[i];
    float scores[WIN+KEEP];
    for(int h=0;h<N;h++){
        float *query=q+h*D,*res=o+h*D;
        rotate(query,D,pos,src>=0,0);
        float sink=fload(l->sink.w,h),peak=sink;
        for(int i=0;i<local+count;i++){
            float z=ordered_dot(query,slots[i],D);
            scores[i]=z*invsqrt((float)D);
            if(scores[i]>peak)peak=scores[i];
        }
        float sum=expf0(sink-peak);
#ifndef DS_VALUES
        memset(res,0,D*sizeof(float));
#endif
        for(int i=0;i<local+count;i++){
            float a=expf0(scores[i]-peak);sum+=a;
            float prob=bf(a);
#ifdef DS_VALUES
            values[i]=(ValueSlot){(u32)(uintptr_t)slots[i],bits(prob)};
#else
            for(int j=0;j<D;j++)res[j]+=prob*slots[i][j];
#endif
        }
#ifdef DS_VALUES
        sum_values(local+count,res,sum);
#endif
#if !defined(DS_VALUES) || defined(DS_RAW_VALUES)
        float inv_sum=1.f/sum;
        for(int j=0;j<D;j++)res[j]=normalize_bf(res[j],sum,inv_sum);
#endif
        rotate(res,D,pos,src>=0,1);
    }
#ifndef DS_PREFILL
    PHASE(4);quant8(o,N*D);
#endif
}
#ifndef DS_PREFILL
static void attention(const Layer*l,int layer,int pos){
    prepare_attention(l,layer,pos);
    PHASE(5);linear(l->qa,x,qr,Q,H,FP8,1);
    prepare_query(l,layer,pos);
    PHASE(6);linear(l->qb,qr,q,N*D,Q,FP8,1);
    float *w=window[layer][pos%WIN];
    PHASE(7);linear(l->kv,x,w,D,H,FP8,1);
    attention_heads(l,layer,pos,w);
    PHASE(9);
    for(int g=0;g<G;g++){
        const int width=N*D/G;
        Tensor group={l->oa.w+g*O*width,l->oa.s+g*(O/32)*(width/32)};
        linear(group,o+g*width,low+g*O,O,width,FP8,1);
    }
    PHASE(4);quant8(low,G*O);
    PHASE(10);linear(l->ob,low,y,H,G*O,FP8,1);
}
#endif
static void embed(int pos){
    const Model*m=MODEL;
    for(int j=0;j<H;j++){
        float e=bload(m->embedding.w,seq[pos]*H+j);
        for(int i=0;i<4;i++)residual[i*H+j]=e;
    }
    for(int i=0;i<4;i++)pre[i]=i==0;
}
static int predict(void){
    const Model*m=MODEL;
    PHASE(15);
    collapse();norm(x,H,m->norm);linear(m->head,x,(float*)logits,V,H,BF16,0);
    int best=0;
    for(int j=1;j<V;j++) if(logits[j]>logits[best])best=j;
    return best;
}
#ifdef DS_PREFILL
#include "prefill.h"
#else
static int step(int pos,int need_logits){
    const Model*m=MODEL;
    embed(pos);
    for(int i=0;i<LAYERS;i++){
        IO[3]=(pos<<8)|i;
#ifdef DS_PROFILE_PHASES
        profile_layer=(pos<<8)|i;
#endif
        const Layer*l=m->layer+i;
        if(i==1 || i==14)engram(l,i==14,pos);
        PHASE(1);mix(l->hc[0]);
        PHASE(2);norm(x,H,l->norm[0]);
        attention(l,i,pos);
        PHASE(11);expand();
        PHASE(12);mix(l->hc[1]);
        PHASE(2);norm(x,H,l->norm[1]);
        moe(l,x,y);
        PHASE(11);expand();
    }
    return need_logits ? predict() : 0;
}
#endif
__attribute__((section(".start"),noreturn)) void _start(void){
    int plen=INFO[0],gen=INFO[1];
    if(INFO[2]!=H || plen<1 || gen<1 || plen>MAXLEN || gen>MAXLEN || plen+gen>MAXLEN)stop(1);
    for(int i=0;i<plen;i++){
        seq[i]=INFO[i+3];if(seq[i]>=V)stop(2);
    }
#ifdef DS_RESIDUAL
    if(IO[MixCoeff]!=20)stop(0x124);
#endif
#ifdef DS_DOT
    if(IO[DotCapacity]!=20480)stop(0x125);
#endif
#if defined(PROJECTION_PROBE)
    // Slot zero uses the original BOS embedding. Rotate the other three
    // inputs to exercise slot identity with the same pinned weight range.
    const Layer*l=MODEL->layer;
    if(IO[ProjectionLaunch]!=Tile)stop(0x122);
    for(int t=0;t<Tile;t++){
        float *src=context[t].input;
        for(int j=0;j<H;j++)src[j]=bload(MODEL->embedding.w,(j+137*t)%H);
        norm(src,H,l->norm[0]);
    }
    __asm__ volatile("" ::: "memory");
    IO[3]=1;
    __asm__ volatile("" ::: "memory");
#if PROJECTION_PROBE == 1
    for(int t=0;t<Tile;t++){
        quant8(context[t].input,H);
        linear(l->qa,context[t].input,context[t].rank,Q,H,FP8,1);
    }
#else
    project_tile(l->qa,QA,Tile,Q,H,0);
#endif
    __asm__ volatile("" ::: "memory");
    IO[3]=2;
    __asm__ volatile("" ::: "memory");
    for(int t=0;t<Tile;t++)
        for(int j=0;j<Q;j++)IO[1]=bits(context[t].rank[j]);
    stop(0);
#elif defined(PROBE)
    // Diagnostic firmware: export raw FP32 projection words, NOT token IDs.
    const Layer*l=MODEL->layer;
    for(int j=0;j<H;j++)x[j]=bload(MODEL->embedding.w,j);
    norm(x,H,l->norm[0]);
    for(int j=0;j<H;j++)IO[1]=bits(x[j]);
    quant8(x,H);
    for(int j=0;j<H;j++)IO[1]=bits(x[j]);
    linear(l->qa,x,qr,Q,H,FP8,0);
    for(int j=0;j<Q;j++)IO[1]=bits(qr[j]);
    stop(0);
#elif defined(MOE_PROBE)
    // Diagnostic only. Input comes from the logits scratch area, and
    // one raw BF16 result per cycle of the output handshake is exported.
    for(int j=0;j<H;j++)x[j]=logits[j];
    moe(&MODEL->layer[0],x,y);
    for(int j=0;j<H;j++)IO[1]=bits(y[j])>>16;
    stop(0);
#endif
#ifdef DS_PREFILL
    if(IO[ProjectionLaunch]!=Tile)stop(0x122);
#endif
    for(int pos=0;pos<plen+gen-1;){
#ifdef DS_PREFILL
        // Never speculate on a token that has not been selected yet.
        int n=pos<plen ? plen-pos : 1;
        if(n>Tile)n=Tile;
        int next=step_tile(pos,n,pos+n>=plen);
        pos+=n;
#else
        int next=step(pos,pos+1>=plen);
        pos++;
#endif
        if(pos<plen)continue;
        IO[1]=next;
        if(next==1)break;
        seq[pos]=next;
    }
    stop(0);
}
