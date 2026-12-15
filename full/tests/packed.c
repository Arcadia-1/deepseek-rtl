// Native comparison against the pre-packing quantizer at e9ef265.
#include <stdio.h>
#define section(s) unused
#define _start firmware_entry
#define memset ds_memset
#define memcpy ds_memcpy
#include "../fw/main.c"
#undef memcpy
#undef memset
#undef _start
#undef section

static void reference(float *x,int n,int group){
    static const float fp4[]={0,.5f,1,1.5f,2,3,4,6};
    for(int i=0;i<n;i+=group){
        float m=group==16 ? 6.f/512 : 6.f*0x1p-126f;
        for(int j=i;j<i+group;j++) if(ab(x[j])>m)m=ab(x[j]);
        float s;
        if(group==16)s=e4(m/6);
        else{
            s=val(bits(m/6)&0x7f800000);
            if(s*6<m)s*=2;
        }
        for(int j=i;j<i+group;j++){
            int k=0; float v=ab(x[j])/s;
            while(k<7){
                float mid=(fp4[k]+fp4[k+1])*.5f;
                if(v<mid || (v==mid && !(k&1)))break;
                k++;
            }
            x[j]=bf((x[j]<0?-s:s)*fp4[k]);
        }
    }
}

static int hot_paths(void){
    // Include large Engram offsets, exact final elements and a displacement
    // that would wrap back to the same 64-bit address range if added first.
    const u64 slot=1ull<<40;
    for(u32 width=1;width<=4;width*=2){
        for(u64 i=1;i<=63;i++){
            u64 base=i*slot;
            if(!scalar_span_valid(base,slot-32*width,32,width) ||
               !scalar_span_valid(base+slot-width,0,1,width) ||
               !scalar_span_valid(base,384016681ull*256,256,width))return 22;
            if(scalar_span_valid(base,slot-32*width,33,width) ||
               scalar_span_valid(base+slot-width,width,1,width) ||
               scalar_span_valid(base,~(u64)0-width+1,2,width) ||
               scalar_span_valid(base,0,0,width))return 23;
            for(u32 mis=1;mis<width;mis++)
                if(scalar_span_valid(base+mis,0,1,width) ||
                   scalar_span_valid(base,mis,1,width))return 24;
        }
    }
    if(scalar_span_valid(0,0,1,1) || scalar_span_valid(64*slot,0,1,1) ||
       scalar_span_valid(slot,0,1,0) || scalar_span_valid(slot,0,1,3) ||
       scalar_span_valid(~(u64)0,1,1,1))return 25;
    puts("PASS scalar span bounds, slot carries and natural alignment");
    // Every legal page survives intact, including address bit 31. All
    // sixteen excess bits must reach the hardware reserved-bit check.
    for(u64 page=0;page<(1u<<17);page++){
        if(scalar_page((page<<31)|0x7fffffffu)!=page)return 20;
    }
    for(int bit=48;bit<64;bit++)
        if(scalar_page((1ull<<bit)|(1ull<<40))<=0x1ffffu)return 21;
    u32 seed=1214;
    _Alignas(4) unsigned char src[80],dst[80];
    for(int j=0;j<80;j++)src[j]=(unsigned char)(j*37);
    for(int a=0;a<4;a++)for(int b=0;b<4;b++)for(int n=0;n<=64;n++){
        for(int j=0;j<80;j++)dst[j]=0xcd;
        if(ds_memcpy(dst+a,src+b,n)!=dst+a)return 10;
        for(int j=0;j<80;j++)
            if(dst[j]!=(j>=a && j<a+n ? src[j-a+b] : 0xcd))return 11;
        if(ds_memset(dst+a,0x1a5,n)!=dst+a)return 12;
        for(int j=0;j<80;j++)
            if(dst[j]!=(j>=a && j<a+n ? 0xa5 : 0xcd))return 13;
    }
    for(int trial=0;trial<1024;trial++){
        float a[32],ref[32],m=.0001f;
        float sum=1.f+trial*.625f,inv=1.f/sum;
        for(int i=0;i<32;i++){
            seed=1664525u*seed+1013904223u;
            float z=val((seed&0x807fffff)|((u32)((trial+i)%254)<<23));
            if(i==0)z=-0.f;
            a[i]=ref[i]=z;
            if(ab(z)>m)m=ab(z);
            if(bits(normalize_bf(z,sum,inv))!=bits(bf(z/sum)))return 14;
            float edge=val(0x3f808000u+(u32)(i-16))*sum;
            if(bits(normalize_bf(edge,sum,inv))!=bits(bf(edge/sum)))return 15;
        }
        float scale=val(bits(m/448.f)&0x7f800000);
        if(scale*448<m)scale*=2;
        quant8(a,32);
        for(int i=0;i<32;i++)
            if(bits(a[i])!=bits(e4(ref[i]/scale)*scale))return 16;
    }
    puts("PASS aligned and unaligned memory, FP8 scales and BF16 normalization");
    return 0;
}

int main(void){
    if(encode8(val(0x7fc00000u))!=0x7f || encode8(val(0xff800001u))!=0x7f ||
       encode8(val(0x7f800000u))!=0x7e || encode8(val(0xff800000u))!=0xfe ||
       (0x3800u|encode8(val(0x7fc00000u)))!=0x387f)return 17;
    int failed=hot_paths();
    if(failed)return failed;
    u32 seed=1214;
    for(int src=0;src<4;src++){
        for(int i=0;i<(1<<20);i++){
            u64 actual=((u64)slot_bank(src,i)<<28)+slot_offset(i);
            if(actual!=(1ULL<<32)+((u64)src<<29)+((u64)i<<9)) return 1;
        }
    }
    for(int trial=0;trial<512;trial++){
        u32 slot[128];
        float inputs[D+ID],ref[D+ID],decoded[D+ID];
        for(int i=0;i<128;i++)slot[i]=0xa5a5a5a5;
        for(int i=0;i<D+ID;i++){
            seed=seed*1664525+1013904223;
            float x=val((seed&0x807fffff)|((110+trial%32)<<23));
            if(!trial)x=0;
            if(trial==1)x=(i&1)?-0.f:-0x1p-100f;
            if(trial==2)x=(float[]){6,.25f,.75f,1.25f,-1.75f,2.5f,-3.5f,5}[i&7];
            if(trial==3)x=(i&1)?0x1p-126f:-0x1p-126f;
            inputs[i]=ref[i]=x;
        }
        reference(ref,D,16);
        reference(ref+D,ID,32);
        quant4(inputs,D,16,slot);
        quant4(inputs+D,ID,32,slot+KV_WORDS);
        unpack4(decoded,D,16,slot);
        unpack4(decoded+D,ID,32,slot+KV_WORDS);
        if(trial==2 && (slot[0]!=0x6e4c2207 || (slot[D/8]&255)!=0x38 ||
                       (slot[KV_WORDS+ID/8]&255)!=127))return 2;
        for(int i=0;i<D+ID;i++)
            if(bits(ref[i])!=bits(decoded[i]))return 3;
        for(int i=KV_WORDS+KEY_WORDS;i<128;i++)if(slot[i]!=0xa5a5a5a5)return 4;
    }
    printf("PASS packed KV: %u bytes in 512, 512 bit-exact cases, 4 x 2^20 addresses\n",
           4u*(KV_WORDS+KEY_WORDS));
    return 0;
}
