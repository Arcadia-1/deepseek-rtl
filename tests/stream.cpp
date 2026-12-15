// Only the top-level protocol is visible here. No internal state is inspected.
#include "Vds_chip.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

static void check(bool predicate, const std::string& msg) {
    if (!predicate) throw std::runtime_error(msg);
}
static void tick(Vds_chip& d) {
    d.clk = 1; d.eval();
    d.clk = 0; d.eval();
}
static void reset(Vds_chip& d) {
    d.host_gate=0;
    d.cmd_valid=d.in_valid=d.req_ready=d.out_ready=d.rst_n=0;
    tick(d); tick(d); d.rst_n=1; d.eval();
    check(d.cmd_ready && !d.out_valid && !d.req_valid && !d.done && !d.error,"bad reset");
}
static void command(Vds_chip& d, int h, int f) {
    check(d.cmd_ready,"command channel busy");
    d.cmd_valid=1; d.hidden_blocks=h; d.ffn_blocks=f;
    tick(d); d.cmd_valid=0;
}
static void illegal(Vds_chip& d) {
    for (auto dims : {std::make_pair(0,1), {1,0}, {161,1}, {1,73}}) {
        command(d,dims.first,dims.second);
        check(d.done && d.error==1 && d.cmd_ready,"dimension guard");
        tick(d); check(!d.done,"done wider than 1 cycle");
    }
    std::puts("PASS invalid dimensions (4 cases)");
}
static uint32_t rng=0xd5141214;
static uint32_t bits() {
    rng^=rng<<13; rng^=rng>>17; rng^=rng<<5; return rng;
}
static void run(Vds_chip& d, const std::string& path, bool stalls,
                int fault=0, const std::string& save="") {
    std::ifstream file(path,std::ios::binary);
    uint32_t meta[16]={};
    file.read(reinterpret_cast<char*>(meta),sizeof(meta));
    const bool native=meta[1]>>31;
    const unsigned h=meta[0], f=meta[1]&0x7fffffffu;
    check(file.good() && h && h<=5120 && f && f<=2304,"bad header");
    const unsigned pre=native ? h*385 : 384+h/8, per=3*h*f/8, total=pre+7*per;
    std::vector<int64_t> golden(h),observed(h);
    file.read(reinterpret_cast<char*>(golden.data()),8*h);
    std::vector<uint16_t> bf(h),actual_bf(h);
    file.read(reinterpret_cast<char*>(bf.data()),2*h);
    std::vector<uint8_t> bytes(9*total);
    file.read(reinterpret_cast<char*>(bytes.data()),bytes.size());
    check(file.good() && file.peek()==EOF,"bad file length");
    if (fault==1) bytes[384*9]=0xff;                  // activation NaN
#ifdef DS_WIDE
    if (fault==2) bytes[385*9+8]++;                  // inconsistent host X scale
#else
    if (fault==2) bytes[(pre+1)*9+8]++;              // inconsistent weight scale
#endif
    if (fault==3) std::memset(bytes.data(),0,384*9); // zero score sum
    if (fault==4) bytes[pre*9+8]=255;                // invalid UE8M0
    if (fault==5) for (int i=0;i<4;++i) bytes[(pre+i)*9+8]=254;
    if (fault==6) bytes[1]=0x7f;
    if (fault==7) {
        for (unsigned i=0;i<h*2;++i) {
            bytes[9*i]=0; bytes[9*i+1]=0x40; // x=w=2 forces logit>=40
        }
    }
    if (fault==8 || fault==9) {
        // Fault only on the final lane of the final gate row.
        bytes[9*(pre-1)]=0x80; bytes[9*(pre-1)+1]=0x7f;
    }
    const bool retry=fault>=6;
    unsigned retry_stalls=0, retry_accepts=0;
    d.host_gate=!native;
    command(d,h/32,f/32);
    uint32_t cycles=0, sent=0, received=0, dispatch=0;
    unsigned stride=1, packets=0;
    unsigned matrix_start=0, matrix_cycles=0;
    bool req_held=false,out_held=false;
    unsigned last_id=0,last_coeff=0;
    uint64_t last_out=0; unsigned last_bf=0;
    d.in_valid=0;
    while (!d.done) {
        check(++cycles < total*5+100000,"timeout");
        const unsigned allowed=pre+per*dispatch;
        uint32_t r=stalls ? bits() : ~0u;
        if (!d.in_valid && sent<allowed && (r&7)) {
            d.in_valid=1;
#ifdef DS_WIDE
            // sent counts legacy groups of eight, even when the bus
            // consumes two scale groups. Reorder rows, never recompute results.
            uint8_t payload[32]={};
            stride=1;
            d.in_scale=0;
            if (sent<pre) {
                if (native && sent>=h) {
                    stride=4;
                    for (unsigned i=0;i<4;i++)
                        std::memcpy(payload+i*2,bytes.data()+9*(sent+i),2);
                    std::memcpy(payload+8,bytes.data()+9*(sent+3)+4,4);
                } else {
                    std::memcpy(payload,bytes.data()+9*sent,8);
                    d.in_scale=bytes[9*sent+8];
                }
            } else {
                unsigned offset=(sent-pre)%per;
                const bool shared=dispatch==7;
                const bool down=offset>=2*h*f/8;
                const unsigned k=down ? f : h;
                stride=shared || (k%64) ? 4 : 8;
                if (!down) {
                    const unsigned row=offset/(h/8);
                    // Each 64-row tile has 32 W1 then 32 W3 projections.
                    const unsigned old_row=(row/64)*64+2*(row%32)+(row%64)/32;
                    offset=old_row*(h/8)+offset%(h/8);
                }
                const unsigned start=pre+(dispatch-1)*per+offset;
                const unsigned n=shared ? 8 : 4;
                for (unsigned i=0;i<stride;i++) {
                    const auto* packet=bytes.data()+9*(start+i);
                    std::memcpy(payload+i*n,packet,n);
                    if (!(i%4)) d.in_scale|=unsigned(packet[8])<<(8*(i/4));
                }
            }
            std::memcpy(&d.in_data[0],payload,32);
#else
            std::memcpy(&d.in_data,bytes.data()+9*sent,8);
            d.in_scale=bytes[9*sent+8];
#endif
        }
        d.req_ready=(r>>3)&1;
        if (retry && retry_stalls<23) d.req_ready=0;
        d.out_ready=(r>>4)&1;
        d.eval();
        if (retry && d.req_valid) {
            check(sent==pre && d.req_id==511 && !d.req_alpha && d.error==16,
                  "bad native retry response");
            check(!d.in_ready && !d.cmd_ready && !d.out_valid,"retry accepted concurrent work");
            if (!d.req_ready) ++retry_stalls;
            else ++retry_accepts;
            if (fault==9 && retry_stalls==23) {
                reset(d);
                std::puts("PASS reset with stalled native gate retry");
                return;
            }
        }
        if (req_held) check(d.req_valid && d.req_id==last_id && d.req_alpha==last_coeff,
                            "unstable dispatch during stall");
        if (out_held) check(d.out_valid && d.out_data==last_out && d.out_bf16==last_bf,"unstable output during stall");
        req_held=d.req_valid && !d.req_ready;
        out_held=d.out_valid && !d.out_ready;
        last_id=d.req_id; last_coeff=d.req_alpha; last_out=d.out_data; last_bf=d.out_bf16;
        const bool accepted=d.in_valid && d.in_ready;
        if (d.req_valid && d.req_ready && !retry) {
            check(dispatch<7 && sent==allowed,"weight request out of sequence");
            if (fault!=3 && fault<6) {
                check(d.req_id==meta[2+dispatch] && d.req_alpha==meta[9+dispatch],
                      "ID/alpha mismatch at request "+std::to_string(dispatch));
            }
            ++dispatch; matrix_start=cycles;
        }
        if (accepted && dispatch) {
            ++packets;
            if (sent+stride==allowed) matrix_cycles+=cycles-matrix_start;
        }
        if (d.out_valid && d.out_ready) {
            check(received<h && dispatch==7,"unexpected row");
            int64_t got=static_cast<int64_t>(d.out_data);
            if (!fault && got!=golden[received]) {
                throw std::runtime_error(path+" row "+std::to_string(received)+" got "+
                    std::to_string(got)+" expected "+std::to_string(golden[received]));
            }
            if (!fault) check(d.out_bf16==bf[received],"BF16 mismatch at row "+std::to_string(received));
            actual_bf[received]=d.out_bf16;
            observed[received++]=got;
        }
        tick(d);
        if (accepted) { sent+=stride; d.in_valid=0; }
        if (fault==-1 && sent>=pre+per+13) {
            reset(d); std::puts("PASS reset during second expert"); return;
        }
    }
    if (retry) {
        check(retry_accepts==1 && retry_stalls>=23 && sent==pre && !dispatch && !received &&
              !packets && d.cmd_ready && !d.req_valid && d.error==16,"incorrect retry retirement");
        std::printf("PASS native fault %d, one retry after %u stalls, no experts or outputs\n",
                    fault,retry_stalls);
    } else check(sent==total && dispatch==7 && received==h,"wrong transaction counts");
    if (fault && !retry) {
        unsigned must[]={0,2,4,8,2,4};
        check((d.error&must[fault])==must[fault],"missing error flag "+std::to_string(fault));
        std::printf("PASS fault injection %d, flags=0x%x\n",fault,d.error);
    } else if (!retry) {
        check(!d.error,"unexpected error");
        std::printf("PASS %s %ux%u requests=%u inputs=%u outputs=%u mismatches=0 cycles=%u stalls=%d\n",
                    path.c_str(),h,f,dispatch,sent,received,cycles,stalls);
    }
    if (!save.empty()) {
        double active=double(packets)/matrix_cycles;
        check(active>=0.95,"MoE active-cycle ratio below 95 percent");
        std::printf("Matrix intake active=%u window=%u utilization=%.6f (all experts, no external stalls)\n",
                    packets,matrix_cycles,active);
        std::ofstream out(save,std::ios::binary);
        out.write(reinterpret_cast<const char*>(observed.data()),8*h);
        check(out.good(),"failed to store output");
        std::ofstream words(save.substr(0,save.size()-3)+"bf16",std::ios::binary);
        words.write(reinterpret_cast<const char*>(actual_bf.data()),2*h);
        check(words.good(),"failed to store BF16");
    }
    d.in_valid=0; d.req_ready=0; d.out_ready=0;
    tick(d); check(!d.done && d.cmd_ready && !d.out_valid,"did not return idle");
    if (retry) check(d.error==16 && !d.req_valid,"retry lost status or repeated request");
}
int main(int argc,char** argv) try {
    Verilated::commandArgs(argc,argv);
    Vds_chip d;
    reset(d);
    if (argc==2 && std::string(argv[1])=="real") {
#ifdef DS_WIDE
        run(d,"build/real.bin",false,0,"build/wide-output.i64");
#else
        run(d,"build/real.bin",false,0,"build/rtl-output.i64");
#endif
    } else {
        illegal(d);
        for (int fault : {-1,1,2,3,4,5}) run(d,"build/v0.bin",true,fault);
        for (int fault : {6,7,9,8}) run(d,"build/v9.bin",true,fault);
        for (int i=0;i<=10;++i) run(d,"build/v"+std::to_string(i)+".bin",true);
    }
    d.final();
    return 0;
} catch (const std::exception& ex) {
    std::fprintf(stderr,"FAIL %s\n",ex.what());
    return 1;
}
