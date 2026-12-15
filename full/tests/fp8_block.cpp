// Independent positive E4M3FN codebook search. Do not use the RTL's
// exponent-gap algorithm for the oracle. Only public pins are sampled.
#include "Vds_fp8_block.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <iostream>
#include <random>
#include <stdexcept>

using Block=std::array<uint16_t,32>;
static double real(uint16_t b){
    unsigned e=(b>>7)&255;
    return std::ldexp((b&127)+(e?128:0),int(e?e:1)-134);
}
static double code(unsigned i){
    return i<8 ? i/512.0 : std::ldexp(8+(i&7),int(i>>3)-10);
}
static uint16_t reference(uint16_t b,double scale){
    double magnitude=real(b)/scale;
    unsigned best=0;
    double delta=magnitude;
    for(unsigned i=1;i<=126;i++){
        double d=std::abs(magnitude-code(i));
        if(d<delta || (d==delta && !(i&1))){best=i;delta=d;}
    }
    if(!best)return 0;
    float result=float(code(best)*scale);
    uint32_t raw;
    std::memcpy(&raw,&result,sizeof raw);
    if(!std::isfinite(result) || (raw&65535))throw std::runtime_error("bad oracle case");
    return (b&0x8000)|(raw>>16);
}

struct Bench {
    Vds_fp8_block t;
    struct Item { uint16_t value; bool last; };
    std::deque<Item> queue;
    std::mt19937 rng{1214};
    unsigned checked=0;
    bool continuous=false;
    void tick(){
        t.clk=0;t.eval();t.clk=1;t.eval();t.clk=0;t.eval();
    }
    void reset(){
        queue.clear();
        t.take=t.end_vector=0;t.rst_n=0;tick();t.rst_n=1;
        if(t.valid || t.last || t.fault)throw std::runtime_error("reset");
    }
    void send(bool take=false,uint16_t value=0,bool last=false){
        t.take=take;t.sample=value;t.end_vector=last;tick();
        if(t.fault || (!t.valid && t.last))throw std::runtime_error("unexpected fault or last");
        if(!t.valid){
            if(continuous && checked && !queue.empty())
                throw std::runtime_error("bubble in continuous output");
            return;
        }
        if(queue.empty())throw std::runtime_error("orphan result");
        auto want=queue.front();queue.pop_front();
        if(t.result!=want.value || bool(t.last)!=want.last){
            std::cerr<<"sample "<<checked<<" got "<<t.result<<" expected "<<want.value<<"\n";
            throw std::runtime_error("value or boundary mismatch");
        }
        checked++;
    }
    void block(const Block &v,bool last,bool gaps){
        double peak=1e-4;
        for(auto b:v)peak=std::max(peak,real(b));
        double scale=1;
        while(448*scale<peak)scale*=2;
        while(224*scale>=peak)scale/=2;
        for(unsigned i=0;i<32;i++){
            if(gaps)for(unsigned delay=rng()%4;delay;delay--)send();
            bool end=last && i==31;
            queue.push_back({reference(v[i],scale),end});
            send(true,v[i],end);
        }
    }
    void drain(){
        for(int i=0;i<48;i++)send();
        if(!queue.empty())throw std::runtime_error("missing output");
    }
    void reject(uint16_t b,bool early){
        reset();
        for(int i=0;i<72 && !t.fault;i++){
            t.take=i<32;t.sample=b;t.end_vector=i==(early?2:31);tick();
        }
        if(!t.fault)throw std::runtime_error("missing fault");
        t.take=0;tick();
        if(!t.fault)throw std::runtime_error("fault not sticky");
    }
};

int main(){
    Bench b;
    b.reset();
    Block v{};
    // Continuous input for many alternating banks, both signs, including
    // both zeros, BF16 subnormals and carry into the next exponent.
    b.continuous=true;
    for(unsigned sign:{0u,32768u}){
        for(unsigned first=0;first<0x7f00;first+=32){
            for(unsigned i=0;i<32;i++)v[i]=sign|unsigned(first+i);
            b.block(v,((first/32)%4)==3,false);
        }
        for(unsigned first=0;first<120;first+=32){
            for(unsigned i=0;i<32;i++)v[i]=sign|0x7f00u|std::min(119u,first+i);
            b.block(v,true,false);
        }
    }
    b.drain();
    b.continuous=false;
    // Force all significands through both sides of the 448 scale boundary
    // and every normal / subnormal / zero rounding interval.
    for(unsigned peak:{95u,96u,97u}){
        for(unsigned gap=1;gap<=20;gap++){
            for(unsigned fraction=0;fraction<128;fraction++){
                for(unsigned j=0;j<31;j++)
                    v[j]=((j&1)<<15)|((150-gap)<<7)|((fraction+j)&127);
                v[31]=(150<<7)|peak;
                b.block(v,true,true);
            }
        }
    }
    b.drain();
    b.block(v,true,false);
    for(int i=0;i<10;i++)b.send();
    b.reset();b.drain();
    b.reject(0x7fc1,false);b.reject(0xff80,false);b.reject(0x3f80,true);
    for(unsigned x=0x7f78;x<=0x7f7f;x++){
        b.reject(x,false);b.reject(x|0x8000,false);
    }
    b.reset();v.fill(0);b.block(v,true,false);b.drain();
    b.t.final();
    std::cout<<"PASS "<<b.checked<<" BF16 operands, scaled E4M3 codebook, bubbles, reset and faults\n";
}
