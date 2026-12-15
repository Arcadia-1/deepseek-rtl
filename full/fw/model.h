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
static inline float bload(u64 p,int i){
    p+=2*i;return val((fetch(p)>>((p&2)*8))<<16);
}
static inline float fload(u64 p,int i){return val(fetch(p+i*4));}
static inline u32 byte_at(u64 p){return (fetch(p)>>((p&3)*8))&255;}
__attribute__((noreturn)) static void stop(u32 status){IO[2]=status;for(;;){}}
