// Compare the RTL with separate native IEEE binary32 multiply and add.
#include "Vds_mix_mac.h"
#include <algorithm>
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
    unsigned checked=0,errors=0, cooldown=0;
    float running=0;
    t.ordered=0;
    auto send=[&](uint32_t a,uint16_t b,uint32_t c,bool first,bool issue=true){
        if(t.rst_n && t.ordered && issue && cooldown)
            throw std::runtime_error("test issued dependent terms too close together");
        t.issue=issue;t.coefficient=a;t.sample=b;t.accumulator=c;t.multiply_only=first;
        t.clk=0;t.eval();t.clk=1;t.eval();t.clk=0;t.eval();
        if(!t.rst_n){
            q.clear();cooldown=0;running=0;
            if(t.valid || t.fault || t.last_valid || !t.ordered_ready)
                throw std::runtime_error("reset did not flush MAC");
            return;
        }
        if(issue)cooldown=6;
        else if(cooldown)cooldown--;
        if(t.ordered_ready!=(cooldown==0))throw std::runtime_error("wrong ordered issue interval");
        if(t.ordered)c=bits(running);
        else running=0;
        uint32_t x=uint32_t(b)<<16;
        volatile float p=value(a)*value(x);
        float r=first ? float(p) : float(p)+value(c);
        if(t.ordered && issue)running=r;
        bool bad=!std::isfinite(p) || !std::isfinite(r);
        q.push_back({issue,bad,bits(r),a,x,c});
        Item w{};
        if(q.size()==10){w=q.front();q.pop_front();}
        bool last=w.valid && std::none_of(q.begin(),q.end(),[](Item x){return x.valid;});
        if(t.valid!=w.valid || t.last_valid!=last || t.fault!=(w.valid && w.error) ||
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
    // Poison the external addend. Every intermediate result must match
    // the sequential binary32 fold, including when two products are live.
    for(unsigned gap:{7u,8u,9u,10u,11u,19u}){
        t.ordered=1;
        for(unsigned j=0;j<1024;j++){
            uint32_t a=bits(std::ldexp(float(int(rng()%255)-127),int(rng()%51)-25));
            uint16_t b=uint16_t(bits(float(int(rng()%255)-127))>>16);
            if(j<3){a=j==0?0x4b800000u:j==1?0x3f800000u:0xcb800000u;b=0x3f80;}
            if(j==3){a=0x00010000;b=0x3f00;}
            send(a,b,0x7fc00000,false);
            for(unsigned k=1;k<gap;k++)send(0,0,0,false,false);
        }
        for(int i=0;i<11;i++)send(0,0,0,false,false);
        t.ordered=0;
        send(0,0,0,false,false);
    }
    // Reset with both the previous addition and next product in flight.
    t.ordered=1;
    send(0x7f7f0000,0x7f7f,0,false);
    for(int i=0;i<6;i++)send(0,0,0,false,false);
    send(0x3f800000,0x3f80,0,false);
    t.rst_n=0;send(0,0,0,false,false);t.rst_n=1;
    send(0x3f800000,0x3f80,0,false);
    for(int i=0;i<12;i++)send(0,0,0,false,false);
    t.ordered=0;
    send(0x40000000,0x4000,0x40400000,false);
    for(int i=0;i<12;i++)send(0,0,0,false,false);
    t.final();
    if(checked<300000 || !errors)throw std::runtime_error("insufficient arithmetic coverage");
    std::cout<<"PASS residual MAC results="<<checked<<" expected faults="<<errors<<"\n";
    std::cout<<"PASS ordered MAC 6144 terms, gaps 7/8/9/10/11/19 and reset with two pending\n";
}
