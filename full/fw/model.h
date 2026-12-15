// Descriptor layout is serialized by deploy/image.py. All fields little-endian.
#include <stdint.h>
typedef uint32_t u32;
typedef uint64_t u64;
typedef struct {u64 w,s;} Tensor;
typedef struct {
    Tensor norm[2],hc[2][3];
    Tensor qa,qn,qb,kv,kn,sink,oa,ob;
    Tensor ck,cg,cn;
    Tensor table,ew,eq,ek;
    Tensor gate,bias,expert[385][3];
    Tensor iq,iw,ik,ikn;
} Layer;
typedef struct { Tensor embedding,norm,head; Layer layer[40]; } Model;
_Static_assert(sizeof(Layer)==(29+385*3)*16,"descriptor layout");
#define MODEL ((const Model*)0x4000000)
#define INFO ((volatile u32*)0x5800000)
#define MAP ((const u32*)0x5100000)
#define MULT ((const u64*)0x5200000)
#define PRIMES ((const u32*)0x5200040)
#define ROT ((const float*)0x20000000)
#define IO ((volatile u32*)0x40000000)
#ifdef REDUCED
enum { H=32,F=32,Q=32,D=32,N=1,R=8,G=1,O=32,V=64,EG=32,ID=32,IH=1 };
#ifdef DS_LONG_WINDOW
enum { WIN=128,KEEP=8,BS=8,BLOCKS=2,MAXLEN=256 };
#else
enum { WIN=2,KEEP=1,BS=1,BLOCKS=2,MAXLEN=64 };
#endif
#else
enum { H=5120,F=2304,Q=1280,D=512,N=64,R=64,G=8,O=1024,V=129280,EG=256,WIN=128,ID=128,IH=32,KEEP=512,BS=8,BLOCKS=2048,MAXLEN=1048576 };
#endif
enum { LAYERS=40, FP32=0, BF16=1, FP8=2 };
static inline u32 bits(float f){union{float f;u32 u;}v={f};return v.u;}
static inline float val(u32 u){union{u32 u;float f;}v={u};return v.f;}
static inline float ab(float f){return val(bits(f)&0x7fffffff);}
static inline float bf(float f){u32 b=bits(f); return val((b+32767+((b>>16)&1))&0xffff0000);}
static inline void point(int slot,u64 addr){IO[16+2*slot]=(u32)addr;IO[17+2*slot]=addr>>32;}
static inline u32 scalar_page(u64 p){
    // The 33rd page bit would disappear on the RV32 store. Fold it into
    // a reserved bit so every address above 48 bits faults at register 0.
    return (u32)(p>>31) | ((u32)(p>>32)&0x80000000u);
}
static inline u32 fetch(u64 p){
    IO[0]=scalar_page(p);
    return *(volatile u32*)(uintptr_t)(0x80000000|((u32)p&0x7ffffffc));
}
__attribute__((noreturn)) static void stop(u32 status){IO[2]=status;for(;;){}}

// Check the original descriptor before adding a row displacement. Testing
// only the resulting page would allow a carry into another mapped slot.
static inline int scalar_span_valid(u64 base,u64 offset,u32 count,u32 width){
    const u64 limit=1ull<<40;
    u64 slot=base>>40,available=limit-(base&(limit-1));
    if(!slot || slot>63 || !count || (width!=1 && width!=2 && width!=4))return 0;
    if((base|offset)&(width-1))return 0;
    return offset<available && (u64)count*width<=available-offset;
}
typedef struct {u64 next;u32 left,width,word;} ScalarStream;
static inline ScalarStream scalar_stream(u64 base,u64 offset,u32 count,u32 width){
    if(!scalar_span_valid(base,offset,count,width))stop(0x126);
    u64 p=base+offset;
    // Prime a partial leading word. Every subsequent refill is aligned.
    return (ScalarStream){p,count,width,(p&3)?fetch(p):0};
}
static inline u32 scalar_next(ScalarStream*s){
    if(!s->left)stop(0x126);
    u64 p=s->next;
    if(!(p&3))s->word=fetch(p);
    s->left--;
    s->next=p+s->width;
    return (s->word>>((p&3)*8)) & (0xffffffffu>>(32-8*s->width));
}
static inline float next_bf16(ScalarStream*s){return val(scalar_next(s)<<16);}
static inline float next_fp32(ScalarStream*s){return val(scalar_next(s));}
