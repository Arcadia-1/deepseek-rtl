// Independent IEEE binary32 division followed by integer BF16 rounding.
#include "Vds_value_normalize.h"
#include <cfenv>
#include <cstdint>
#include <cstring>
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
int main(){
    static_assert(std::numeric_limits<float>::is_iec559 && sizeof(float)==4);
    volatile float tiny=value(1);
    if(std::fegetround()!=FE_TONEAREST || bits(tiny*2.f)!=2)
        throw std::runtime_error("requires gradual underflow and nearest even");
    Vds_value_normalize t;
    auto tick=[&](){
        t.clk=0;t.eval();t.clk=1;t.eval();t.clk=0;t.eval();
    };
    auto reset=[&](){
        t.rst_n=0;t.active=0;t.start=0;tick();
        if(t.valid || t.fault)throw std::runtime_error("response survived reset");
        t.rst_n=1;t.active=1;
    };
    auto launch=[&](uint32_t n,uint32_t d){
        t.numerator=n;t.denominator=d;t.start=1;tick();t.start=0;
        t.numerator=0x7fc00000;t.denominator=0;
    };
    for(unsigned phase=0;phase<=10;phase++){
        reset();
        launch(0x3f800000,0x3fa34567);
        for(unsigned i=0;i<phase;i++)tick();
        reset();
        for(unsigned i=0;i<12;i++){
            tick();
            if(t.valid || t.fault)throw std::runtime_error("stale response");
        }
    }
    unsigned checked=0,errors=0,even_down=0,odd_up=0;
    std::mt19937 rng(1214);
    auto check=[&](uint32_t n,uint32_t d){
        bool bad=(n&0x7f800000)==0x7f800000 || d<0x3f800000 || d>0x44204000;
        uint16_t expected=0;
        if(!bad){
            volatile float ratio=value(n)/value(d);
            uint32_t u=bits(ratio);
            expected=uint16_t((u+32767+((u>>16)&1))>>16);
            bad=(expected&0x7f80)==0x7f80;
            if((u&0xffff)==0x8000){
                // Exact comparison (at most 48 bits) distinguishes cases
                // that would round differently in a direct BF16 divide.
                double midpoint=double(value(u&0x7fffffff))*value(d);
                double abs_n=value(n&0x7fffffff);
                even_down+=!(u&0x10000) && abs_n>midpoint;
                odd_up+=(u&0x10000) && abs_n<midpoint;
            }
        }
        launch(n,d);
        unsigned steps=0;
        while(!t.valid){
            if(++steps>10 || t.fault)throw std::runtime_error("response latency");
            if((rng()&7)==0){
                t.active=0;tick();t.active=1;
                if(t.valid || t.fault)throw std::runtime_error("progress while paused");
            }
            tick();
        }
        for(int pause=0;pause<2;pause++){
            if(!t.valid || t.fault!=bad || (!bad && t.result!=expected)){
                std::cerr<<std::hex<<"n="<<n<<" d="<<d<<" got="<<t.result
                         <<" want="<<expected<<" fault="<<int(t.fault)<<" want="<<bad<<"\n";
                throw std::runtime_error("normalization response");
            }
            t.active=0;tick();
        }
        t.active=1;tick();
        if(t.valid || t.fault)throw std::runtime_error("repeated response");
        checked++;errors+=bad;
    };
    const uint32_t edges[]={0,1,0x7fff,0x8000,0x8001,0x18000,0x7f8000,0x7fffff,
        0x800000,0x800001,0x3f7f8000,0x3f808000,0x3f818000,0x7f7f7fff,0x7f7f8000,
        0x7f7fffff,0x7f800000,0x7fc00000};
    const uint32_t den[]={0x3f800000,0x3f800001,0x3fa34567,0x3fffffff,0x40000000,
        0x40400000,0x43000000,0x43800000,0x44000000,0x44203fff,0x44204000};
    for(auto d:den){
        for(auto n:edges)for(auto s:{0u,0x80000000u})check(n|s,d);
        for(unsigned exp=0;exp<255;exp++)for(unsigned frac:{0u,1u,64u,127u}){
            // Probe either side of both midpoint parities, including
            // carries from a subnormal into the smallest normal number.
            uint32_t mid=(exp<<23)|(frac<<16)|0x8000;
            double target=double(value(mid))*value(d);
            if(target>std::numeric_limits<float>::max())continue;
            uint32_t center=bits(float(target));
            for(int j=-2;j<=2;j++)for(auto s:{0u,0x80000000u})check((center+j)|s,d);
        }
    }
    for(auto d:{0u,0x3f7fffffu,0x44204001u,0x7f800000u,0x7fc00000u,0xbf800000u})
        check(0,d);
    for(int i=0;i<150000;i++){
        uint32_t n=rng(),d=0x3f800000u+(rng()%0x04a04001u);
        check(n,d);
    }
    t.final();
    if(!even_down || !odd_up || !errors)throw std::runtime_error("missing rounding or fault cases");
    std::cout<<"PASS attention normalization inputs="<<checked<<" faults="<<errors
             <<" double-round corrections even="<<even_down<<" odd="<<odd_up<<"\n";
}
