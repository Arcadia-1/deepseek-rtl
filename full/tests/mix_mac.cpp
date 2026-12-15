// Compare the RTL with separate native IEEE binary32 multiply and add.
#include "Vds_mix_mac.h"
#include <cfenv>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <iostream>
#include <limits>
#include <random>
#include <stdexcept>

static float value(uint32_t u){
    float x;
    std::memcpy(&x,&u,4);
    return x;
}
static uint32_t bits(float x){
    uint32_t u;
    std::memcpy(&u,&x,4);
    return u;
}
struct Item {bool valid, error; uint32_t result,a,b,c;};
int main(){
    static_assert(std::numeric_limits<float>::is_iec559 && sizeof(float)==4);
    if(std::fegetround()!=FE_TONEAREST || bits(value(1)*2.0f)!=2)
        throw std::runtime_error("host requires gradual underflow and nearest even");
    Vds_mix_mac t;
    std::deque<Item> q;
    unsigned checked=0,errors=0;
    auto send=[&](uint32_t a,uint16_t b,uint32_t c,bool first,bool issue=true){
        t.issue=issue;t.coefficient=a;t.sample=b;t.accumulator=c;t.multiply_only=first;
        t.clk=0;t.eval();t.clk=1;t.eval();t.clk=0;t.eval();
        if(!t.rst_n){
            q.clear();
            if(t.valid || t.fault)throw std::runtime_error("reset did not flush MAC");
            return;
        }
        uint32_t x=uint32_t(b)<<16;
        volatile float p=value(a)*value(x);
        float r=first ? float(p) : float(p)+value(c);
        bool bad=!std::isfinite(p) || !std::isfinite(r);
        q.push_back({issue,bad,bits(r),a,x,c});
        Item w{};
        if(q.size()==10){w=q.front();q.pop_front();}
        if(t.valid!=w.valid || t.fault!=(w.valid && w.error) ||
           (w.valid && !w.error && t.result!=w.result)){
            std::cerr<<std::hex<<"a="<<w.a<<" b="<<w.b<<" c="<<w.c
                     <<" got="<<t.result<<" want="<<w.result<<" valid="<<int(t.valid)
                     <<" fault="<<int(t.fault)<<" expected fault="<<w.error<<"\n";
            throw std::runtime_error("MAC latency, status or bits");
        }
        if(w.valid){checked++;errors+=w.error;}
    };
    t.rst_n=0;send(0,0,0,false);t.rst_n=1;
    for(int i=0;i<7;i++)send(0x7f800000,0x3f80,0,false);
    t.rst_n=0;send(0,0,0,false);t.rst_n=1;
    const uint32_t edge[]={0,1,2,0x007fffff,0x00800000,0x00800001,0x33800000,
        0x3f000000,0x3f7fffff,0x3f800000,0x3f800001,0x3fc00000,0x40000000,
        0x7f7fffff,0x7f800000,0x7fc00000};
    for(auto a:edge)for(auto c:edge)for(auto b:edge)for(unsigned s=0;s<8;s++)
        send(a^((s&1)<<31),uint16_t((b>>16)^((s&2)<<14)),c^((s&4)<<29),false);
    std::mt19937 rng(1214);
    for(unsigned i=0;i<65536;i++){
        send(0x3f800001,i,0x7fc00000,true);
        send(0x3f800000,i,(i<<16)^0x80000000u,false);
        for(int j=0;j<4;j++){
            uint32_t a=rng(),c=rng();
            send(a,i,c,false,(rng()&7)!=0);
        }
    }
    for(int i=0;i<12;i++)send(0,0,0,false,false);
    t.final();
    if(checked<300000 || !errors)throw std::runtime_error("insufficient arithmetic coverage");
    std::cout<<"PASS residual MAC results="<<checked<<" expected faults="<<errors<<"\n";
}
