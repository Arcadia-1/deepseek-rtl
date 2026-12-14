// Native property test of the exact heap routine compiled into the firmware.
#include <stdio.h>
#include <stdlib.h>
#define section(s) unused  // ignore the RISC-V linker section for the native build
#define _start firmware_entry
#define memset ds_memset
#define memcpy ds_memcpy
#include "../fw/main.c"
#undef memcpy
#undef memset
#undef _start
#undef section

static int order(const void *a,const void *b) {
    const Hit *x=a,*y=b;
    if(x->score!=y->score) return x->score>y->score?-1:1;
    return (x->idx>y->idx)-(x->idx<y->idx);
}
int main(void){
    Hit *all=malloc(sizeof(Hit)*MAXLEN);
    if(!all)return 1;
    for(int i=0;i<2;i++){
        const int size=i?MAXLEN/BS:MAXLEN;
        const int k=i?BLOCKS:KEEP;
        Hit *selected=i?blocks:positions;
        for(int test=0;test<3;test++){
            unsigned r=1214;
            int n=0;
            for(int j=0;j<size;j++){
                r=1664525*r+1013904223;
                float score=test==0?(float)(r%8192)-4096:test==1?-1.f:-(float)j;
                if(i && j==size-1)score=1e35f;
                all[j]=(Hit){score,j};
                n=insert(selected,n,k,score,j);
            }
            if(n!=k)return 2;
            qsort(all,size,sizeof(Hit),order);qsort(selected,k,sizeof(Hit),order);
            for(int j=0;j<k;j++)if(selected[j].idx!=all[j].idx)return 3;
            printf("PASS input=%d k=%d test=%d\n",size,k,test);
        }
    }
    free(all);return 0;
}
