// Compare back-to-back and stalled beats against independent floating point
// arithmetic. All generated products and sums are exactly representable in
// binary64 and in Q40.56, so the final binary32 encoding must match bitwise.
#include "Vds_dense.h"
#include <cstdint>
#include <iostream>
#include <vector>
#include <cmath>
#include <cstring>
#include <stdexcept>
#include <random>
constexpr uint64_t W=(7ULL<<40)+0x1004, S=(8ULL<<40)+0x2000;
#ifdef DS_WIDE
constexpr unsigned Words=4;
static void drive(Vds_dense &t, unsigned i, uint64_t value){
    t.data[i*2]=uint32_t(value);
    t.data[i*2+1]=uint32_t(value>>32);
}
#else
constexpr unsigned Words=1;
static void drive(Vds_dense &t, unsigned, uint64_t value){t.data=value;}
#endif
static std::mt19937 rng(1214);
static void check(bool pass,const char *msg){if(!pass)throw std::runtime_error(msg);}
static uint32_t bits(float x){uint32_t u;std::memcpy(&u,&x,4);return u;}
static float fp(uint32_t u){float x;std::memcpy(&x,&u,4);return x;}
static double fp8(unsigned a){
    int e=(a>>3)&15;
    return (a&128?-1:1)*std::ldexp(double((a&7)+(e?8:0)),(e?e:1)-10);
}
static void tick(Vds_dense &t){t.clk=1;t.eval();t.clk=0;t.eval();}
static void run(unsigned fmt,unsigned k,unsigned rows,bool stalls,bool invalid=false){
    Vds_dense t;
    t.clk=0;t.rst_n=0;t.push=t.start=t.ready=t.consume=0;t.eval();tick(t);
    t.rst_n=1; t.fmt=fmt;t.weights=W;t.scales=S;t.width_k=k;t.nrows=rows;
    std::vector<double> x(k);
    for(unsigned j=0;j<k;j++){
        t.x=(rng()&0x807f)|((125+rng()%4)<<7);
        x[j]=fp(uint32_t(t.x)<<16);
        t.push=1;tick(t);
    }
    unsigned lanes=2u<<fmt;
    std::vector<uint64_t> words(rows*k/lanes);
    std::vector<uint8_t> scales(((rows+31)/32)*(k/32));
    for(auto &v:scales)v=122+rng()%4;
    std::vector<uint32_t> result;
    for(unsigned row=0;row<rows;row++){
        double sum=0;
        for(unsigned j=0;j<k;j++){
            uint64_t value;
            double coeff;
            if(fmt==2){
                value=rng()%256;
                if((value&127)==127)value--;
                coeff=std::ldexp(fp8(value),int(scales[(row/32)*(k/32)+j/32])-127);
            }else{
                uint32_t raw=(rng()&0x807fffff)|((125+rng()%4)<<23);
                if(fmt==1)raw&=0xffff0000;
                value=raw>>(fmt==1?16:0); coeff=fp(raw);
            }
            words[(row*k+j)/lanes]|=value<<((j%lanes)*(64/lanes));
            sum+=coeff*x[j];
        }
        result.push_back(bits(float(sum)));
    }
    if(invalid){
        if(fmt==2)words[0]|=0x7fULL<<56;
        else words[0]|=0x7f800000ULL<<32;
    }
    t.push=0;t.start=1;tick(t);t.start=0;
    unsigned beats=0,samples=0,out=0;
    uint64_t held=0;
    bool wait=false,hold_out=false;
    for(unsigned cycle=0;t.busy;cycle++){
        check(cycle<2000000,"timeout");
        t.ready=!stalls || ((rng()&3)!=0);
        t.consume=!stalls || ((rng()&3)==0);
        t.eval();
        if(wait)check(t.request && t.address==held,"address changed under backpressure");
        if(hold_out)check(t.valid,"dropped row");
        if(t.request){
            held=t.address;
            if(t.address>=S){
                unsigned pack=Words==4 && k%256==0 ? 8 : 1;
                check(fmt==2 && t.read_bytes==pack && held==S+samples &&
                      samples+pack<=scales.size() && t.stream_bytes==0,"scale layout");
                uint64_t value=0;
                for(unsigned i=0;i<pack;i++)value|=uint64_t(scales[samples+i])<<(i*8);
                drive(t,0,value);
                if(t.ready)samples+=pack;
            }else{
                check(t.read_bytes==8*Words && held==W+8*beats && beats+Words<=words.size()
                      && t.stream_bytes==8*(words.size()-beats),"weight layout");
                for(unsigned i=0;i<Words;i++)drive(t,i,words[beats+i]);
                if(t.ready)beats+=Words;
            }
        }
        wait=t.request && !t.ready;
        hold_out=t.valid && !t.consume;
        if(t.valid){
            check(out<rows && (invalid || t.result==result[out]),"incorrect FP32 value");
            if(t.consume)out++;
        }
        tick(t);
    }
    if(invalid){
        check(!out && !t.request && !t.valid && beats==Words,"fault leaked a row or later request");
    }else check(out==rows && beats==words.size() && samples==(fmt==2?scales.size():0),"transfer count");
    check(bool(t.fault)==invalid,"fault");
    t.final();
}
// Subnormal times a large finite operand is exactly representable.
static void subnormal(unsigned fmt, uint16_t x, uint32_t w, float expected){
    Vds_dense t;
    t.clk=0;t.rst_n=0;t.push=t.start=t.ready=t.consume=0;t.eval();tick(t);
    t.rst_n=1;t.fmt=fmt;t.width_k=32;t.nrows=1;t.push=1;
    for(unsigned i=0;i<32;i++){t.x=i?0:x;tick(t);}
    t.push=0;t.start=1;tick(t);t.start=0;t.ready=1;
    for(unsigned j=0;j<Words;j++)drive(t,j,j?0:w);
    for(unsigned i=0;i<100 && !t.valid;i++)tick(t);
    check(!t.fault && t.valid && t.result==bits(expected),"subnormal product");
    t.final();
}
static void reject(unsigned fmt,unsigned k,unsigned pushed,unsigned rows,bool concurrent=false){
    Vds_dense t;
    t.clk=0;t.rst_n=0;t.push=t.start=t.ready=t.consume=0;t.eval();tick(t);
    t.rst_n=1;t.fmt=fmt;t.width_k=k;t.nrows=rows;t.push=1;t.x=0x3f80;
    for(unsigned j=0;j<pushed;j++)tick(t);
    t.push=concurrent;t.start=1;tick(t);
    check(t.fault && !t.busy && !t.request && !t.valid,"bad command accepted");
    // A rejected command resets the write pointer. Retry without resetting
    // and retire a complete zero-weight row to check sticky fault handling.
    t.start=0;t.fmt=1;t.width_k=32;t.nrows=1;t.push=1;
    for(unsigned j=0;j<32;j++)tick(t);
    t.push=0;t.start=1;tick(t);t.start=0;t.ready=1;
    for(unsigned j=0;j<Words;j++)drive(t,j,0);
    for(unsigned j=0;j<100 && !t.valid;j++)tick(t);
    check(!t.fault && t.valid && t.result==0,"restart after rejection failed");
    t.consume=1;tick(t);
    check(!t.fault && !t.busy,"restarted row did not retire");
    t.final();
}
int main(){
    reject(3,32,32,1);reject(2,32,31,2);reject(1,33,33,1);
    reject(2,0,0,1);reject(0,32,32,0);reject(0,32800,32800,1);
    reject(2,32768,32769,1);reject(2,32,65568,1);reject(2,32,32,1,true);
    for(unsigned fmt=0;fmt<3;fmt++){
        run(fmt,32,1,false);
        run(fmt,96,65,true);
        run(fmt,5120,33,false);
        run(fmt,32768,2,true);
        run(fmt,256,33,true,true);
    }
    subnormal(0,0x0040,0x7f000000,1.f);
    subnormal(1,0x8040,0x7f00,-1.f);
    subnormal(0,0x7f00,0x00400000,1.f);
    subnormal(1,0x7f00,0x8040,-1.f);
    std::cout<<"PASS dense "<<8*Words<<" lanes: 15 arithmetic + 9 rejection/restart cases, FP32/BF16/FP8, K=32..32768, 32-row scale reuse, stalls, nonfinite faults\n";
}
