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
#include <utility>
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
    void tick(){
        t.clk=0;t.eval();t.clk=1;t.eval();t.clk=0;t.eval();
    }
    void reset(){
        t.rst_n=0;t.active=1;t.write_reg=t.ram_ready=0;
        tick();tick();t.rst_n=1;
        require(!t.busy && !t.fault && !t.ram_valid,"bad reset");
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
            require(!t.ram_valid,"invalid descriptor issued traffic");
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
    void dot(unsigned a,unsigned b,unsigned n,bool invalid=false){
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
            t.ram_ready=(rng()&3)==0;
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
        if(invalid){check_bad();return;}
        require(reads==requests.size() && t.dot_result==bits(expected),"dot count or FP32 result");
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
    void launch_axpy(unsigned src,unsigned dst,uint32_t scalar,unsigned n,bool init){
        reg(1,scalar);reg(2,src);reg(3,dst);reg(6,n|(init?0x10000u:0u));
    }
    void axpy(unsigned src,unsigned dst,uint32_t scalar,unsigned n,bool init,bool invalid=false){
        auto expected=mem;
        std::vector<std::pair<unsigned,bool>> ops;
        for(unsigned j=0;j<n;j++){
            if(!j || !((src+4*j)&4))ops.push_back({src+4*j,false});
            if(!init && src!=dst && (!j || !((dst+4*j)&4)))ops.push_back({dst+4*j,false});
            ops.push_back({dst+4*j,true});
            volatile float prod=value(mem[src/4+j])*value(scalar);
            volatile float acc=init ? 0.0f : value(mem[dst/4+j]);
            expected[dst/4+j]=bits(acc+prod);
        }
        launch_axpy(src,dst,scalar,n,init);
        unsigned step=0,cycles=0;
        bool held=false;
        uint64_t saved_addr=0;
        unsigned saved_mask=0,saved_data=0;
        while(t.busy && !t.fault){
            require(++cycles<120*n,"axpy timeout");
            if(held)require(t.ram_valid && t.ram_addr==saved_addr &&
                t.ram_strb==saved_mask && (!saved_mask || saved_data==t.ram_wdata),"unstable AXPY RAM offer");
            t.ram_ready=(rng()&3)==0;
            held=t.ram_valid && !t.ram_ready;
            if(t.ram_valid){
                require(step<ops.size() && t.ram_addr==ops[step].first &&
                        t.ram_strb==(ops[step].second?15u:0u),"axpy RAM order");
                saved_addr=t.ram_addr;saved_mask=t.ram_strb;saved_data=t.ram_wdata;
                unsigned k=(t.ram_addr&~7u)/4;
                t.ram_rdata=uint64_t(mem[k+1])<<32|mem[k];
                if(t.ram_ready){
                    if(ops[step].second){
                        require(t.ram_wdata==expected[t.ram_addr/4],"wrong axpy FP32 result");
                        mem[t.ram_addr/4]=t.ram_wdata;
                    }
                    step++;
                }
            }
            tick();
        }
        t.ram_ready=0;
        require(!held && !t.ram_valid && t.fault==invalid,"axpy completion");
        if(invalid){check_bad();return;}
        require(step==ops.size() && mem==expected,"axpy count or memory mismatch");
    }
    void axpy_tests(){
        reset();
        for(unsigned n:{32u,64u,512u}){
            for(bool init:{true,false}){
                for(unsigned src:{r-4,r})for(unsigned dst:{v,v+4,src}){
                    std::fill(mem.begin(),mem.end(),0x7fc0ffffu);
                    for(unsigned j=0;j<n;j++){
                        // Full 24-bit FP32 operands in both src and dst.
                        float a=std::ldexp(float(int(rng()%16777215)-8388607),int(rng()%25)-30);
                        float b=std::ldexp(float(int(rng()%16777215)-8388607),int(rng()%25)-30);
                        mem[src/4+j]=bits(a);
                        if(src!=dst)mem[dst/4+j]=bits(b);
                    }
                    uint32_t prob=bf(std::ldexp(float(int(rng()%255)-127),-7));
                    axpy(src,dst,prob,n,init);
                }
            }
        }
        // Signed zero contract: 0.0f + (-0.0f) == +0.0f when init=true.
        std::fill(mem.begin(),mem.end(),0x80000000u);
        axpy(r,v,0x3f800000u,32,true);
        for(unsigned j=0;j<32;j++)require(mem[v/4+j]==0x00000000u,"axpy init signed zero");
        // Mode switching without reset: axpy -> dot -> run -> axpy.
        std::fill(mem.begin(),mem.end(),0x3f800000u);
        dot(r,v,32);
        run(32,false);
        axpy(r,v,0x3f000000u,32,false);
        // Fault checks: bad length, non-BF16 scalar, wrong coeff count, partial overlap, OOB, NaN/Inf.
        for(auto n:{0u,31u,20512u,0x20020u}){
            reset();launch_axpy(r,v,0x3f800000u,n,true);check_bad();
        }
        reset();launch_axpy(r,v,0x3f800001u,32,true);check_bad(); // non-BF16 prob
        reset();reg(2,r);reg(3,v);reg(6,32);check_bad();          // missing coeff
        reset();reg(1,0);reg(1,0);reg(2,r);reg(3,v);reg(6,32);check_bad(); // extra coeff
        reset();launch_axpy(r,r+4,0x3f800000u,32,false);check_bad();       // partial overlap
        reset();launch_axpy(r,0x3dfff84u,0x3f800000u,32,true);check_bad(); // crosses stack
        reset();std::fill(mem.begin(),mem.end(),0x3f800000u);
        mem[r/4+5]=0x7fc00000u;axpy(r,v,0x3f800000u,32,true,true);         // NaN src
        reset();std::fill(mem.begin(),mem.end(),0x3f800000u);
        mem[v/4+7]=0x7f800000u;axpy(r,v,0x3f800000u,32,false,true);        // Inf dst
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
    b.dot_tests();
    b.axpy_tests();
    b.t.final();
    std::cout<<"PASS ordered BF16 dots 32..20480, line reuse, alias, reset and faults\n";
    std::cout<<"PASS FP32xBF16 AXPY 32..512, init/acc, line reuse, in-place, signed zero and faults\n";
    std::cout<<"PASS residual DMA 32/64/5120 columns, stalls, in-place updates, reset and faults\n";
}
