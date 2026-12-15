// Exercise RAM ownership, in-place updates and descriptor faults at the pins.
#include "Vds_residual_dma.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <random>
#include <stdexcept>
#include <vector>
static uint32_t bits(float f){
    uint32_t x;
    std::memcpy(&x,&f,4);
    return x;
}
static float value(uint32_t x){
    float f;
    std::memcpy(&f,&x,4);
    return f;
}
static uint32_t bf(float f){
    uint32_t u=bits(f);
    return (u+32767+((u>>16)&1))&0xffff0000u;
}
static void require(bool ok,const char *msg){
    if(!ok)throw std::runtime_error(msg);
}
struct Bench {
    Vds_residual_dma t;
    std::mt19937 rng{1214};
    static constexpr unsigned r=0x10004,v=0x30000;
    std::vector<uint32_t> mem=std::vector<uint32_t>(0x48000/4,0x7fc0ffff);
    std::array<uint32_t,512> partial{};
    unsigned sum_reads=0,sum_writes=0;
    void tick(){
        t.clk=0;t.eval();
        require(!(t.sum_we && t.sum_re && t.sum_wa==t.sum_ra),"partial sum collision");
        uint32_t rd=t.sum_rdata;
        if(t.sum_re){rd=partial.at(t.sum_ra);sum_reads++;}
        if(t.sum_we){partial.at(t.sum_wa)=t.sum_wdata;sum_writes++;}
        t.clk=1;t.eval();t.sum_rdata=rd;t.clk=0;t.eval();
    }
    void reset(){
        t.rst_n=0;t.active=1;t.write_reg=t.ram_ready=t.gain_ready=0;
        tick();tick();t.rst_n=1;
        require(!t.busy && !t.fault && !t.ram_valid && !t.gain_valid,"bad reset");
    }
    void reg(unsigned addr,uint32_t data,bool full=true){
        t.write_reg=1;t.full_word=full;t.reg_id=addr;t.arg=data;tick();t.write_reg=0;
    }
    void setup(unsigned n,unsigned mode,unsigned src=r,unsigned vec=v,unsigned count=4){
        for(unsigned i=0;i<count;i++)reg(1,0x3f800000);
        reg(2,src);reg(3,vec);reg(4,n|mode);
    }
    void check_bad(){
        for(int i=0;i<10;i++){
            require(!t.ram_valid && !t.gain_valid && !t.sum_we,"traffic or write after fault");
            tick();
        }
        require(t.busy && t.fault,"missing sticky fault");
    }
    void bad_data(uint32_t data,uint32_t coeff){
        reset();
        reg(1,coeff);
        for(int i=1;i<4;i++)reg(1,0);
        setup(32,0,r,v,0);
        for(int j=0;j<160 && !t.fault;j++){
            require(!t.ram_valid || !t.ram_strb,"write after arithmetic fault");
            t.ram_rdata=uint64_t(data)<<32|data;
            t.ram_ready=t.ram_valid;
            tick();
        }
        require(t.fault,"bad data accepted");
        check_bad();
    }
    void launch_dot(unsigned a,unsigned b,unsigned n){
        reg(2,a);reg(3,b);reg(5,n);
    }
    void dot(unsigned a,unsigned b,unsigned n,bool invalid=false,bool no_stalls=false){
        float expected=0;
        std::vector<unsigned> requests;
        for(unsigned j=0;j<n;j++){
            // The first access may start in the high lane. Each later
            // access must fetch a new line, independently per operand.
            if(!j || !((a+4*j)&4))requests.push_back(a+4*j);
            if(a!=b && (!j || !((b+4*j)&4)))requests.push_back(b+4*j);
            volatile float p=value(mem[a/4+j])*value(mem[b/4+j]);
            expected+=p;
        }
        launch_dot(a,b,n);
        unsigned reads=0,cycles=0;
        bool held=false;
        while(t.busy && !t.fault){
            require(++cycles<100*n,"dot timeout");
            require(!t.ram_strb && (!held || t.ram_valid),"dot write or lost offer");
            require(!t.sum_re && !t.sum_we && !t.gain_valid,"dot used another memory port");
            if(cycles>1)require(!t.dot_result,"early dot publication");
            t.ram_ready=no_stalls || (rng()&3)==0;
            held=t.ram_valid && !t.ram_ready;
            if(t.ram_valid){
                require(reads<requests.size() && t.ram_addr==requests[reads],"dot RAM order");
                unsigned k=(requests[reads]&~7u)/4;
                t.ram_rdata=uint64_t(mem[k+1])<<32|mem[k];
                if(t.ram_ready)reads++;
            }
            tick();
        }
        t.ram_ready=0;
        require(!held && !t.ram_valid && t.fault==invalid,"dot completion");
        if(invalid){
            require(!t.dot_result,"failed dot published a partial sum");
            check_bad();return;
        }
        require(reads==requests.size() && t.dot_result==bits(expected),"dot count or FP32 result");
        // One descriptor check, the initial line(s), issue, N-1 gaps
        // of seven clocks, then ten clocks to retire the last result.
        if(no_stalls)require(cycles==7*n+6+(a!=b),"ordered dot issue or drain latency");
    }
    void stalled_overflow(unsigned a,unsigned b,bool interrupt){
        reset();
        launch_dot(a,b,32);
        tick(); // descriptor check
        t.ram_ready=1;
        t.ram_rdata=0x7f7f00007f7f0000ULL;
        for(unsigned addr:{a,b}){
            require(t.ram_valid && !t.ram_strb && t.ram_addr==addr,"first pair");
            tick();
        }
        t.ram_ready=0;
        tick(); // the first product overflows while the next line stalls
        unsigned next=(a&4)?a+4:b+4;
        for(int i=0;i<35;i++){
            require(t.ram_valid && t.ram_addr==next && !t.ram_strb &&
                    !t.gain_valid && t.busy && !t.fault && !t.dot_result,
                    "lost outstanding read on product overflow");
            tick();
        }
        if(interrupt){reset();return;}
        t.ram_ready=1;t.ram_rdata=0;
        tick();
        require(t.fault && !t.ram_valid && !t.dot_result,"overflow lost during drain");
        check_bad();
    }
    void dot_tests(){
        reset();
        for(unsigned n:{32u,128u,512u,1280u,5120u,20480u}){
            for(unsigned a:{r-4,r})for(unsigned b:{r-4,r,r+4,v,v+4}){
                std::fill(mem.begin(),mem.end(),0x7fc0ffffu);
                for(unsigned addr:{a,b})for(unsigned j=0;j<n;j++){
                    float x=std::ldexp(float(int(rng()%65537)-32768),int(rng()%41)-36);
                    mem[addr/4+j]=bf(x);
                }
                dot(a,b,n);
                dot(a,b,n,false,true);
            }
        }
        // Switch modes without reset. Successful commands consume both pointers.
        run(32,true);
        dot(r,v,32);
        run(32,false);
        dot(r,v,32);
        reg(5,32);check_bad();
        for(auto n:{0u,1u,33u,20512u,0x10020u,0x80000020u}){
            reset();launch_dot(r,v,n);check_bad();
        }
        for(auto p:{0xfffcu,0x10001u,0x3dfff84u,0x3ffe000u,0x3ffff84u,0xffffff80u}){
            reset();launch_dot(p,v,32);check_bad();
            reset();launch_dot(r,p,32);check_bad();
        }
        // Exact exclusive end remains legal. Use one constant 64-bit line
        // as the responder for every read at the top of the work region.
        reset();launch_dot(0x03dfff80,0x03dfff80,32);
        t.ram_ready=1;t.ram_rdata=0x3f8000003f800000ULL;
        unsigned lines=0;
        for(unsigned i=0;t.busy && i<1000;i++){
            require(!t.fault && !t.ram_strb,"rejected exact work limit");
            if(t.ram_valid){
                require(t.ram_addr==0x03dfff80+8*lines,"work limit line address");
                lines++;
            }
            tick();
        }
        require(!t.busy && lines==16 && t.dot_result==bits(32.0f),"exact dot limit");
        reset();reg(2,r);reg(5,32);check_bad();
        reset();reg(3,v);reg(5,32);check_bad();
        reset();reg(1,0);launch_dot(r,v,32);check_bad();
        reset();reg(2,r);reg(3,v);reg(5,32,false);check_bad();
        for(auto bad:{0x3f800001u,0x7fc00000u,0xff800000u}){
            for(unsigned addr:{r,v})for(unsigned j:{0u,1u,31u}){
                reset();
                std::fill(mem.begin(),mem.end(),0x3f800000u);
                mem[addr/4+j]=bad;
                dot(r,v,32,true);
            }
        }
        reset();
        std::fill(mem.begin(),mem.end(),0x3f800000u);
        mem[r/4]=0x7f7f0000;
        dot(r,r,32,true); // product overflow
        reset();mem[r/4+1]=0x7f7f0000;
        dot(r,v,32,true); // sum overflow
        // The penultimate product can fail while the final one is in
        // flight. A valid result for the older term cannot release the CPU.
        reset();
        std::fill(mem.begin(),mem.end(),0x3f800000u);
        mem[v/4+30]=0x7f7f0000;
        dot(v,v,32,true,true);
        stalled_overflow(r,v,false);
        stalled_overflow(r-4,v+4,false);
        stalled_overflow(r,v+4,true);
        reset();
        std::fill(mem.begin(),mem.end(),0x80000000u);
        dot(r,v,32);
        mem[r/4]=0x00010000;mem[v/4]=0x3f000000;
        dot(r,v,32); // subnormal result
        mem[r/4]=0x4b800000;mem[r/4+1]=0x3f800000;mem[r/4+2]=0xcb800000;
        std::fill_n(mem.begin()+v/4,3,0x3f800000u);
        dot(r,v,32); // (2^24 + 1) - 2^24 must round to zero
        launch_dot(r,v,32);t.ram_ready=1;t.ram_rdata=0;
        for(int i=0;i<7;i++)tick();
        reset();
        require(t.dot_result==0,"stale dot result after reset");
        dot(v,v,32);
    }
    static constexpr unsigned list=0x40000;
    static uint32_t command(unsigned n,unsigned slots){
        return (slots<<18)|(1u<<17)|n;
    }
    void launch_values(unsigned n,unsigned slots,unsigned src=list,unsigned dst=v){
        reg(2,src);reg(3,dst);reg(4,command(n,slots));
    }
    static constexpr uint32_t normalize=1u<<28;
    void values(unsigned n,unsigned slots,bool stall,uint32_t denominator=0){
        // Revisit and reorder three source vectors. Both alignments occur,
        // with invalid data on either side of each live span.
        std::fill(mem.begin(),mem.end(),0x7fc0ffffu);
        std::array<unsigned,3> addr{r,0x13000,0x15004};
        for(auto a:addr)for(unsigned j=0;j<n;j++){
            float x=std::ldexp(float(int(rng()%65537)-32768),int(rng()%41)-36);
            mem[a/4+j]=bf(x);
        }
        for(auto a:addr){
            mem[a/4]=0x80000000;
            mem[a/4+1]=0x00010000;
        }
        mem[r/4+2]=0x4b800000;mem[addr[1]/4+2]=bits(1.f);
        mem[addr[2]/4+2]=0xcb800000;
        std::vector<float> expected(n,0.f);
        std::vector<unsigned> reads;
        for(unsigned i=0;i<slots;i++){
            unsigned a=addr[i<3?i:rng()%3];
            uint32_t p=i<3?bits(1.f):i==3?0:bf(float(rng()%256)/256);
            mem[list/4+2*i]=a;
            mem[list/4+2*i+1]=p;
            reads.push_back(list+8*i);
            for(unsigned j=0;j<n;j++){
                if(!j || !((a+4*j)&4))reads.push_back(a+4*j);
                volatile float product=value(p)*value(mem[a/4+j]);
                expected[j]+=product;
            }
        }
        sum_reads=sum_writes=0;
        if(denominator)reg(1,denominator);
        launch_values(n|(denominator?normalize:0),slots);
        unsigned transfers=n*(slots+bool(denominator));
        unsigned got=0,writes=0,cycles=0;
        bool held=false;
        uint64_t held_addr=0;
        unsigned held_data=0,held_mask=0;
        while(t.busy){
            require(++cycles<50*(slots+1)*n && !t.fault,"unexpected value fault or timeout");
            if(held)require(t.ram_valid && t.ram_addr==held_addr && t.ram_strb==held_mask &&
                            (!held_mask || t.ram_wdata==held_data),"unstable value transfer");
            t.ram_ready=!stall || (rng()&3)==0;
            held=t.ram_valid && !t.ram_ready;
            if(t.ram_valid){
                held_addr=t.ram_addr;held_data=t.ram_wdata;held_mask=t.ram_strb;
                if(t.ram_strb){
                    require(got==reads.size() && sum_writes==transfers &&
                            writes<n && t.ram_strb==15 && t.ram_addr==v+4*writes,
                            "premature or misplaced value write");
                    uint32_t want=denominator?bf(expected[writes]/value(denominator)):bits(expected[writes]);
                    require(t.ram_wdata==want,"value sum mismatch");
                    if(t.ram_ready)writes++;
                }else{
                    require(got<reads.size() && t.ram_addr==reads[got],"extra or misplaced value read");
                    unsigned k=(reads[got]&~7u)/4;
                    t.ram_rdata=uint64_t(mem[k+1])<<32|mem[k];
                    if(t.ram_ready)got++;
                }
            }
            tick();
        }
        t.ram_ready=0;
        require(!held && writes==n && sum_reads==transfers && sum_writes==transfers,
                "value traffic mismatch");
        if(!stall)require(cycles<=slots*(n+20)+2*n+4+(denominator?13*n:0),"lost streaming throughput");
    }
    void bad_values(uint32_t address,uint32_t prob,uint32_t last,bool interrupt=false,bool norm=false){
        reset();
        std::fill(mem.begin(),mem.end(),bits(1.f));
        mem[list/4]=r;mem[list/4+1]=bits(1.f);
        mem[list/4+2]=address;mem[list/4+3]=prob;
        // Overflow is possible only on the second addition.
        if(last==0x7f7f0000u)mem[r/4+31]=norm?0x7b000000u:last;
        mem[0x13000/4+31]=last;
        // 2^119 + max BF16 is finite as FP32 but ties up to BF16 infinity.
        sum_reads=sum_writes=0;
        if(norm)reg(1,bits(1.f));
        launch_values(32|(norm?normalize:0),2);
        t.ram_ready=1;
        for(unsigned i=0;i<800 && !t.fault;i++){
            require(!t.ram_strb,"external write before fault");
            if(t.ram_valid){
                unsigned k=(t.ram_addr&~7ULL)/4;
                t.ram_rdata=uint64_t(mem.at(k+1))<<32|mem.at(k);
            }
            if(interrupt && (norm?sum_writes==80:i==24)){
                if(norm)for(int j=0;j<5;j++){
                    require(!t.ram_valid && !t.fault,"unexpected transfer during normalization");
                    tick();
                }
                reset();return;
            }
            tick();
        }
        require(!interrupt && t.fault,"missed fault or reset window");
        if(norm)require(sum_writes==95 && sum_reads==64,"wrong final-column overflow point");
        check_bad();
    }
    void value_tests(){
        reset();
        partial.fill(0x7fc00000);
        values(32,1,false);values(32,3,true);
        values(512,129,false);values(512,640,true);
        values(32,1,false,0x3f800000);
        values(32,3,true,0x3fa34567);
        values(512,129,false,bits(129.5f));
        values(512,640,true,bits(641.f));
        launch_values(normalize|32,1);check_bad(); // fresh pointers, stale denominator
        for(auto d:{0u,0xbf800000u,0x3f7fffffu,0x44204001u,0x7f800000u,0x7fc00000u}){
            reset();reg(1,d);launch_values(normalize|32,1);check_bad();
        }
        reset();reg(1,bits(1.f));reg(1,bits(1.f));launch_values(normalize|32,1);check_bad();
        reset();reg(1,bits(1.f));launch_values(normalize|0x20000020,1);check_bad();
        bad_values(0x13000,bits(1.f),0x7f7f0000u,false,true);
        bad_values(0x13000,bits(1.f),bits(1.f),true,true);
        values(32,2,false,0x3f800001); // overwrite a partially normalized SRAM
        values(32,1,true);
        reg(4,command(32,1));check_bad();
        for(unsigned n:{0u,31u,33u,544u,0x10020u,0x10000020u}){
            reset();launch_values(n,1);check_bad();
        }
        for(unsigned slots:{0u,641u}){reset();launch_values(32,slots);check_bad();}
        for(unsigned src:{list+4,0x3dffff8u,0xfffffff8u,v-8}){
            reset();launch_values(32,2,src);check_bad();
        }
        reset();launch_values(32,2,list,0x3dfff84);check_bad();
        reset();reg(1,0);launch_values(32,2);check_bad();
        for(auto p:{0x3f800001u,0xbf800000u,0x40000000u,0x7f800000u})
            bad_values(0x13000,p,0);
        for(auto a:{v-4,list-4,r+1,0x3dfff84u,0xfffffffcu})
            bad_values(a,bits(1.f),0);
        for(auto bad:{0x3f800001u,0x7fc00000u,0x7f7f0000u})
            bad_values(0x13000,bits(1.f),bad);
        bad_values(0x13000,bits(1.f),0,true);
        values(32,2,true);
        run(32,true);dot(r,v,32);
        values(64,4,false);
    }
    static constexpr uint64_t gain_base=0x12abfffffffeULL;
    static unsigned scale_cmd(unsigned n,uint64_t base){
        return 0x80000000u|((n/32)<<24)|unsigned(base>>32);
    }
    void scale_setup(unsigned n,uint64_t base,unsigned x,uint32_t factor){
        reg(1,factor);reg(2,uint32_t(base));reg(3,x);reg(4,scale_cmd(n,base));
    }
    enum Pass { ValueSum, RmsInput, RmsGain };
    void overlapping_fault(Pass pass,int delay){
        reset();
        sum_writes=sum_reads=0;
        const bool gain=pass==RmsGain;
        const unsigned src=pass==ValueSum?r-4:v;
        // Column 0 succeeds. Column 1 overflows on addition, on the
        // first multiply, or only when the gain result narrows to BF16.
        if(pass==ValueSum)launch_values(32,2);
        else scale_setup(32,gain_base,v,gain?0x3f806000u:bits(2.f));
        unsigned descriptors=0;
        const unsigned prior=pass==RmsInput?0:32;
        for(unsigned i=0;sum_writes<prior+1;i++){
            require(i<256 && t.busy && !t.fault && !t.ram_strb,"missing leading retirement");
            t.ram_ready=t.gain_ready=0;
            if(t.ram_valid){
                if(pass==ValueSum && t.ram_addr==list+8*descriptors){
                    t.ram_rdata=0x3f80000000000000ULL|src;
                    descriptors++;
                    t.ram_ready=1;
                }else{
                    t.ram_rdata=t.ram_addr==src?0x7f7f00003f800000ULL:0;
                    t.ram_ready=gain || (pass==ValueSum && descriptors==1) || t.ram_addr==src;
                }
            }
            if(t.gain_valid){
                t.gain_data=0x3f803f803f803f80ULL;
                t.gain_ready=t.gain_addr==gain_base;
            }
            tick();
        }
        // Consecutive issues put the fault on this edge. Also acknowledge
        // the unrelated port during the stall to catch a wrong drain mux.
        auto pending=[&](){
            require(t.busy && !t.fault && !t.ram_strb && !t.sum_we &&
                    (gain ? t.gain_valid && !t.ram_valid && t.gain_addr==gain_base+8 :
                            t.ram_valid && !t.gain_valid && t.ram_addr==src+8),
                    "lost read or committed another result on arithmetic failure");
        };
        t.ram_ready=gain;
        t.gain_ready=!gain;
        for(int i=0;i<(delay<0?32:delay);i++){
            pending();
            tick();
        }
        pending();
        if(delay<0){reset();return;}
        t.ram_ready=!gain;
        t.gain_ready=gain;
        tick();
        require(t.fault && sum_writes==prior+1,"missed fault or repeated read after ACK");
        check_bad();
    }
    enum Mode { Normal, Dirty, BadX, BadGain, FirstOverflow, SecondOverflow, NarrowOverflow, Interrupt };
    void scale(unsigned n,unsigned x,uint64_t base,bool stall,Mode mode=Normal){
        std::fill(mem.begin(),mem.end(),0x7fc0ffffu);
        std::vector<uint32_t> gains(n),want(n),first(n);
        uint32_t factor=mode==NarrowOverflow?0x3f806000u:mode==FirstOverflow?bits(2.f):0x3f123457u;
        for(unsigned j=0;j<n;j++){
            auto sample=[&](){
                return bf(std::ldexp(float(int(rng()%65537)-32768),int(rng()%81)-56));
            };
            uint32_t &input=mem.at(x/4+j);
            input=sample();gains[j]=sample();
            if(j<4){
                input=j<2?0x80000000u:0x00010000u;
                gains[j]=bits(j&1?-1.f:1.f);
            }
            if(j==n-1){
                if(mode==Dirty)input|=1;
                if(mode==BadX)input=0x7f800000;
                if(mode==BadGain)gains[j]=0x7fc00000;
                if(mode==FirstOverflow || mode==SecondOverflow || mode==NarrowOverflow){
                    input=0x7f7f0000;
                    gains[j]=bits(mode==SecondOverflow?2.f:1.f);
                }
            }
            volatile float p=value(input)*value(factor);
            first[j]=bits(p);
            want[j]=bf(p*value(gains[j]));
        }
        sum_reads=sum_writes=0;
        scale_setup(n,base,x,factor);
        unsigned reads=0,groups=0,writes=0,cycles=0;
        unsigned lines=n/2+bool(x&4);
        bool hold_ram=false,hold_gain=false;
        while(t.busy && !t.fault){
            require(++cycles<n*60,"RMS timeout");
            require(!(t.gain_valid && t.ram_valid),"dual Lite request");
            require((!hold_ram || t.ram_valid) && (!hold_gain || t.gain_valid),"lost RMS request");
            t.ram_ready=!stall || (rng()&3)==0;
            t.gain_ready=!stall || (rng()&7)==0;
            hold_ram=t.ram_valid && !t.ram_ready;
            hold_gain=t.gain_valid && !t.gain_ready;
            if(t.ram_valid && !t.ram_strb){
                unsigned addr=reads?(x&~7u)+8*reads:x;
                require(reads<lines && t.ram_addr==addr && !groups,"RMS input line");
                unsigned k=(addr&~7u)/4;
                t.ram_rdata=uint64_t(mem.at(k+1))<<32|mem.at(k);
                if(t.ram_ready)reads++;
            }else if(t.ram_valid){
                require(mode==Normal && sum_writes==2*n && groups==n/4 && writes<n &&
                        t.ram_strb==15 && t.ram_addr==x+4*writes && t.ram_wdata==want[writes],
                        "premature or incorrect RMS store");
                if(t.ram_ready)writes++;
            }
            if(t.gain_valid){
                require(reads==lines && groups<n/4 && t.gain_addr==base+8*groups,"RMS weight order");
                if(!groups)require(sum_writes==n && !sum_reads,"early RMS gain");
                t.gain_data=0;
                for(unsigned k=0;k<4;k++)
                    t.gain_data|=uint64_t(gains[4*groups+k]>>16)<<(16*k);
                if(t.gain_ready)groups++;
            }
            if(mode==Interrupt && sum_writes>n+3){reset();return;}
            tick();
            if(sum_writes && sum_writes<=n)
                require(partial[sum_writes-1]==first[sum_writes-1],"RMS first rounding");
        }
        t.gain_ready=t.ram_ready=0;
        if(mode!=Normal){
            require(mode!=Interrupt && t.fault && !writes,"missing RMS fault or interrupt");
            if(mode==Dirty || mode==BadX || mode==FirstOverflow)
                require(!groups,"second pass after RMS fault");
            else require(sum_reads==n && sum_writes==2*n-1,"RMS last-column retirement");
            check_bad();
            return;
        }
        require(!t.fault && !hold_ram && !hold_gain && reads==lines && groups==n/4 &&
                writes==n && sum_reads==2*n && sum_writes==2*n,"RMS traffic");
        if(!stall)require(cycles<=n*4+n/4+32,"RMS throughput");
    }
    void scale_tests(){
        for(auto pass:{ValueSum,RmsInput,RmsGain})
            for(int delay:{0,32,-1})overlapping_fault(pass,delay);
        reset();
        partial.fill(0x7fc00000);
        for(unsigned n=32;n<=512;n+=32){
            scale(n,v,0x10000000000ULL,false);
            scale(n,r,gain_base,true);
        }
        scale(32,r,0x3fffffffffc0ULL,false); // exact shard offset limit
        reg(2,uint32_t(gain_base));reg(3,v);reg(4,scale_cmd(32,gain_base));check_bad();
        for(auto p:{0ULL,0x400000000000ULL,0x10000000001ULL,0x1ffffffffc2ULL}){
            reset();scale_setup(32,p,v,bits(1.f));check_bad();
        }
        for(auto addr:{0xfffcu,0x10002u,0x03dfff84u,0x03ffe000u,0xffffff80u}){
            reset();scale_setup(32,gain_base,addr,bits(1.f));check_bad();
        }
        for(auto f:{0u,0x80000000u,0xbf800000u,0x7fc00000u,0x7f800000u}){
            reset();scale_setup(32,gain_base,v,f);check_bad();
        }
        for(auto cmd:{0x80000100u,0x91000100u,0x81010100u,0x81020100u,0x81100100u,0xa1000100u}){
            reset();reg(1,bits(1.f));reg(2,0);reg(3,v);reg(4,cmd);check_bad();
        }
        reset();reg(1,bits(1.f));scale_setup(32,gain_base,v,bits(1.f));check_bad();
        reset();reg(1,bits(1.f));reg(3,v);reg(4,scale_cmd(32,gain_base));check_bad();
        reset();reg(1,bits(1.f));reg(2,0);reg(4,scale_cmd(32,gain_base));check_bad();
        for(auto mode:{Dirty,BadX,BadGain,FirstOverflow,SecondOverflow,NarrowOverflow,Interrupt}){
            reset();scale(32,r,gain_base,true,mode);
        }
        scale(512,v,gain_base,true);
        values(32,2,false);scale(32,v,gain_base,false);dot(v,v,32);
        run(32,true);
    }
    void run(unsigned n,bool expand){
        std::array<float,20> c{};
        auto next=[&](){return std::ldexp(float(int(rng()%131073)-65536),-16);};
        for(unsigned i=0;i<(expand?20:4);i++){
            c[i]=next();reg(1,bits(c[i]));
        }
        for(unsigned i=0;i<4*n;i++)mem[r/4+i]=bf(next());
        for(unsigned i=0;i<n;i++)mem[v/4+i]=bf(next());
        auto expected=mem;
        for(unsigned j=0;j<n;j++){
            for(unsigned i=0;i<(expand?4u:1u);i++){
                float z=expand ? c[i]*value(mem[v/4+j]) : 0.0f;
                for(unsigned k=0;k<4;k++){
                    volatile float p=c[expand?4+4*k+i:k]*value(mem[r/4+k*n+j]);
                    z+=p;
                }
                expected[expand?r/4+i*n+j:v/4+j]=bf(z);
            }
        }
        setup(n,expand?0x10000:0,r,v,0);
        unsigned index=0,cycles=0;
        const unsigned accesses=expand?9:5;
        bool held=false;
        uint64_t saved_addr=0;
        unsigned saved_mask=0,saved_data=0;
        while(t.busy){
            require(!t.fault && ++cycles<n*300,"unexpected fault or timeout");
            if(held)require(t.ram_valid && t.ram_addr==saved_addr &&
                t.ram_strb==saved_mask && (!saved_mask || saved_data==t.ram_wdata),"unstable RAM offer");
            t.ram_ready=(rng()&3)==0;
            held=t.ram_valid && !t.ram_ready;
            if(t.ram_valid){
                unsigned j=index/accesses,op=index%accesses;
                bool store=op>=(expand?5:4);
                unsigned addr;
                if(expand)addr=op==0?v+4*j:r+4*(((op-1)%4)*n+j);
                else addr=store?v+4*j:r+4*(op*n+j);
                require(j<n && t.ram_addr==addr && t.ram_strb==(store?15:0),"RAM order");
                saved_addr=addr;saved_mask=t.ram_strb;saved_data=t.ram_wdata;
                unsigned k=(addr&~7u)/4;
                t.ram_rdata=uint64_t(mem[k+1])<<32|mem[k];
                if(t.ram_ready){
                    if(store){
                        require(t.ram_wdata==expected[addr/4],"wrong residual result");
                        mem[addr/4]=t.ram_wdata;
                    }
                    index++;
                }
            }
            tick();
        }
        t.ram_ready=0;
        require(!held && index==n*accesses && !t.ram_valid && mem==expected,"early completion");
    }
};
int main(){
    Bench b;
    b.reset();b.run(32,false);b.run(32,true);b.run(5120,true);b.run(5120,false);
    b.reg(4,32);b.check_bad();
    for(auto n:{0u,31u,5152u,0x20020u}){b.reset();b.setup(n,0);b.check_bad();}
    for(auto addr:{0x1000u,0x10001u,0x3fffffcu,0xffffff80u,Bench::v-4}){
        b.reset();b.setup(32,0,addr);b.check_bad();
    }
    b.reset();b.setup(32,0,0x3dffe04u);b.check_bad(); // four streams cross the stack
    b.reset();b.setup(32,0,Bench::r,0x3dfff84u);b.check_bad();
    b.reset();b.setup(32,0x10000);b.check_bad();
    b.reset();b.reg(1,0,false);b.check_bad();
    b.reset();b.reg(1,0x7fc00000);b.check_bad();
    b.reset();for(int i=0;i<21;i++)b.reg(1,0);b.check_bad();
    b.bad_data(0x3f800001,0x3f800000);
    b.bad_data(0x7f800000,0x3f800000);
    b.bad_data(0x7f7f0000,0x40000000);
    b.bad_data(0x3f800000,0x7f7fffff);
    b.reset();b.setup(32,0);b.t.ram_ready=1;b.t.ram_rdata=0;
    for(int i=0;i<7;i++)b.tick();
    b.reset();b.run(64,true);
    b.dot_tests();b.value_tests();b.scale_tests();b.t.final();
    std::cout<<"PASS value and RMS read drain on faults, coincident ACK, delayed ACK and reset\n";
    std::cout<<"PASS RMS scale 32..512, FP32 products, BF16 writeback, stalls, faults and reset\n";
    std::cout<<"PASS attention value DMA, 1..640 slots, raw and normalized, late overflow, stalls and recovery\n";
    std::cout<<"PASS ordered BF16 dots 32..20480, seven-cycle issue, line reuse, alias, stalled overflow and reset\n";
    std::cout<<"PASS residual DMA 32/64/5120 columns, stalls, in-place updates, reset and faults\n";
}
