// RV32 diagnostic. Each pair in the test image is a base and byte offset.
// Interleave different slots to exercise both page handoff and retained lanes.
#include "../fw/model.h"

__attribute__((section(".start"),noreturn)) void _start(void){
    enum { Count=33 };
    ScalarStream bytes=scalar_stream(MODEL->embedding.w,MODEL->embedding.s,Count,1);
    ScalarStream halves=scalar_stream(MODEL->norm.w,MODEL->norm.s,Count,2);
    ScalarStream words=scalar_stream(MODEL->head.w,MODEL->head.s,Count,4);
    for(int j=0;j<Count;j++){
        IO[1]=scalar_next(&bytes);
        IO[1]=bits(next_bf16(&halves));
        IO[1]=bits(next_fp32(&words));
    }
    if(INFO[3])IO[1]=scalar_next(&halves);
    stop(0);
}
