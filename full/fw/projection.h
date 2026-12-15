// Projection inputs are unquantized BF16 values in the high halves of
// binary32 words. The DMA quantizes while loading each private vector bank.
enum { Tile=4, ProjectionSrc=32, ProjectionDst=36, ProjectionLaunch=40 };
_Static_assert(H<=8192 && Q<=8192 && N*D/G<=8192 && G*O<=8192 && 24*EG<=8192,
               "projection DMA input capacity");
_Static_assert(H%32==0 && Q%32==0 && (N*D/G)%32==0 && (G*O)%32==0 && (24*EG)%32==0,
               "each projection starts on a fresh quantization group");
static void projection_shape(Tensor w,int rows,int k){
    point(0,w.w);point(1,w.s);
    IO[6]=k;IO[7]=rows|(FP8<<24);
}
static void projection_slot(int t,const float *src,float *dst){
    IO[ProjectionSrc+t]=(u32)(uintptr_t)src;
    IO[ProjectionDst+t]=(u32)(uintptr_t)dst;
}
static void projection_run(int n){
    // The command drains older CPU stores and blocks RAM access until all
    // results have been committed and their cache lines invalidated.
    __asm__ volatile("" ::: "memory");
    IO[ProjectionLaunch]=n-1;
    if(IO[15]&32)stop(0x120);
    __asm__ volatile("" ::: "memory");
}
static void projection_one(Tensor w,const float *src,float *dst,int rows,int k){
    projection_shape(w,rows,k);
    projection_slot(0,src,dst);
    projection_run(1);
}
