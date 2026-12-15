// AXI4-Lite memory slave for the physical integration top. No DUT internals.
#ifdef DS_BURST
#include "Vds_soc_burst.h"
#include <deque>
using Model=Vds_soc_burst;
#else
#include "Vds_soc_axi.h"
using Model=Vds_soc_axi;
#endif
#include <array>
#include <algorithm>
#include <vector>
#include <cstring>
#include <fstream>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <map>
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <cstdlib>

#include "../tests/halt.hpp"

// Sample the pins before each active edge. Every offered transfer remains
// owned by its source until acceptance, even under unrelated channel stalls.
struct HeldTransfer {
    bool held=false;
    uint64_t payload=0, sideband=0;
    void sample(const char *name, bool valid, bool ready, uint64_t data, uint64_t meta=0){
        if(held && (!valid || data!=payload || meta!=sideband))
            throw std::runtime_error(std::string("unstable channel: ")+name);
        held=valid && !ready;
        payload=data;
        sideband=meta;
    }
};
using Page=std::array<unsigned char,4096>;
static std::unordered_map<uint64_t,Page> pages;
static constexpr uint64_t ram_end=1ULL<<35;
// Count external transactions. The linker reserves the final 2 MiB below
// the model descriptors for the stack. Work data also includes constants.
enum RegionKind { Fetch, Stack, Work, PackedKV, Weight, Other, Categories };
static const char *const names_lite[Categories]={"fetch","stack","work","kv","weight","other"};
using Traffic=std::array<uint64_t,Categories>;
static unsigned region(uint64_t address,bool instr){
    if(instr)return Fetch;
    if(address>=ram_end)return Weight;
    if(address>=0x03e00000 && address<0x04000000)return Stack;
    if(address>=0x00010000 && address<0x03e00000)return Work;
    if(address>=(16ULL<<28) && address<(24ULL<<28))return PackedKV;
    return Other;
}
struct Region {const unsigned char *p; uint64_t size;};
static std::map<uint64_t,Region> weights;
static unsigned char *at(uint64_t p){
    return &pages[p>>12][p&4095];
}
#include "layer_trace.hpp"
#ifdef DS_SLICED
#include "slice.hpp"
#endif

static void load(const std::string &dir){
    constexpr uint64_t limit=1ULL<<40;
    std::ifstream in(dir+"/axi.txt");
    if(!in)throw std::runtime_error("missing axi.txt");
    std::map<uint64_t,uint64_t> ram_ranges;
    std::string row;
    while(std::getline(in,row)){
        std::istringstream s(row);
        char kind;uint64_t p;std::string file;
        if(!(s>>kind>>p) || (kind!='R' && kind!='W'))throw std::runtime_error("bad region");
        std::getline(s>>std::ws,file);
        if(kind=='W'){
            int fd=open(file.c_str(),O_RDONLY);
            if(fd<0)throw std::runtime_error("cannot open "+file);
            auto n=lseek(fd,0,SEEK_END);
            if(n<=0 || (n&7) || (p&7) || p<ram_end || p>=limit || uint64_t(n)>limit-p){
                close(fd);
                throw std::runtime_error("bad AXI region");
            }
            auto bytes=mmap(nullptr,n,PROT_READ,MAP_PRIVATE,fd,0);
            close(fd);
            if(bytes==MAP_FAILED)throw std::runtime_error("mmap failed");
            if(!weights.emplace(p,Region{static_cast<const unsigned char*>(bytes),uint64_t(n)}).second)
                throw std::runtime_error("duplicate weight region");
            continue;
        }
        if(kind!='R' || p>=ram_end)throw std::runtime_error("bad RAM address");
        const uint64_t start=p;
        std::ifstream f(dir+"/"+file,std::ios::binary);
        if(!f)throw std::runtime_error("missing "+file);
        while(f.peek()!=EOF){
            if(p>=ram_end)throw std::runtime_error("RAM image crosses weight aperture");
            size_t pos=p&4095;
            f.read(reinterpret_cast<char*>(pages[p>>12].data()+pos),4096-pos);
            if(f.gcount()==0)throw std::runtime_error("read error "+file);
            p+=f.gcount();
        }
        if(!f.eof() || f.bad() || p==start)throw std::runtime_error("bad RAM image");
        if(!ram_ranges.emplace(start,p).second)throw std::runtime_error("duplicate RAM region");
    }
    if(!in.eof() || in.bad())throw std::runtime_error("incomplete axi.txt");
    // Real-weight tests may map just the sampled ranges of a shard.
    // Gaps are legal. A later mapping must never shadow earlier bytes.
    uint64_t previous_end=0;
    for(const auto &region:ram_ranges){
        if(region.first<previous_end)throw std::runtime_error("overlapping AXI RAM");
        previous_end=region.second;
    }
    previous_end=ram_end;
    for(const auto &region:weights){
        if(region.first<previous_end)throw std::runtime_error("overlapping AXI weights");
        previous_end=region.first+region.second.size;
    }
}
static unsigned rnd(uint32_t &x){
    x^=x<<13;x^=x>>17;return x^=x<<5;
}
int main(int argc,char **argv)try{
    if(argc==2 && std::string(argv[1])=="--halt-test")return halt_test();
    // Optional test-only stop at the next layer boundary. The write-through
    // RAM contains the architectural data, with no access to DUT internals.
    bool snapshot=argc==3 && std::string(argv[2])=="--capture-layer0";
    if(argc!=2 && !snapshot)return 2;
    load(argv[1]);
    Verilated::randReset(2);
    Model t;
#ifdef DS_BURST
    struct Read {uint64_t addr,due; unsigned beats,width;};
    std::deque<Read> queue;
    uint64_t burst_bytes=0,beats=0,bursts=0,peak=0,gaps=0,first=UINT64_MAX,last=0;
    t.w_axi_arready=t.w_axi_rvalid=t.w_axi_rlast=t.w_axi_rresp=0;
#endif
    t.clk=0;t.rst_n=0;t.m_axi_rvalid=0;t.m_axi_bvalid=0;
    t.m_axi_rresp=0;t.m_axi_bresp=0;
    t.m_axi_arready=0;t.m_axi_awready=0;t.m_axi_wready=0;t.token_ready=0;t.eval();
    t.cfg_valid=t.cfg_run=t.fault_clear=0;
    auto tick=[&](){t.clk=1;t.eval();t.clk=0;t.eval();};
    for(int i=0;i<6;i++)tick();
    t.rst_n=1;tick();
    if(std::getenv("DS_TEST_RESTART")){
        // Start with a truncated entry, then soft-clear and boot the same SoC.
        t.cfg_valid=1;t.cfg_data=1;tick();t.cfg_valid=0;
        t.cfg_run=1;tick();t.cfg_run=0;
        if(!t.fault_irq || !t.halted || t.status!=0x306 || t.cfg_ready)
            throw std::runtime_error("missing configuration fault");
        t.fault_clear=1;tick();t.fault_clear=0;tick();
        if(t.fault_irq || t.halted || t.status || !t.cfg_ready)
            throw std::runtime_error("configuration restart failed");
        std::cerr<<"PASS top-level config fault, IRQ and soft clear before boot\n";
    }
    std::ifstream config(std::string(argv[1])+"/map.cfg",std::ios::binary);
    if(!config)throw std::runtime_error("missing map.cfg");
    char byte;
    while(config.get(byte)){
        if(!t.cfg_ready)throw std::runtime_error("configuration rejected");
        t.cfg_data=uint8_t(byte);t.cfg_valid=1;tick();
    }
    t.cfg_valid=0;t.cfg_run=1;tick();t.cfg_run=0;
    if(t.fault_irq || t.cfg_ready)throw std::runtime_error("invalid map");
    HeldTransfer lite_ar, lite_aw, lite_w, token;
#ifdef DS_BURST
    HeldTransfer burst_ar;
#endif
    bool aw=false,w=false;
    uint64_t addr=0,data=0,reads=0,writes=0,tokens=0,n=0;
    unsigned mask=0;
    uint64_t weight_reads=0;
    Traffic lite_reads{},lite_writes{};
    const char *profile_flag=std::getenv("DS_PROFILE");
    const bool profile=profile_flag && !std::strcmp(profile_flag,"1");
    // The diagnostic block-0 ELF encodes the phase in spare progress bits.
    // Sample the external buses at boundaries before counting the next edge.
    struct Boundary {
        unsigned phase;
        uint64_t cycles, reads, writes, bursts, beats;
        Traffic rd,wr;
    };
    std::vector<Boundary> boundaries;
#ifndef DS_BURST
    constexpr uint64_t burst_bytes=0,bursts=0,beats=0,first=0,last=0;
#endif
    uint32_t previous=~0u, random_state=1214;
#ifdef DS_SLICED
    const uint64_t start=std::stoull(std::getenv("DS_SLICE_START")?std::getenv("DS_SLICE_START"):"0");
    const uint64_t stop=std::stoull(std::getenv("DS_SLICE_STOP")?std::getenv("DS_SLICE_STOP"):"0");
    const bool resume=start!=0;
    if(stop<=start || snapshot || std::getenv("DS_TEST_RESTART"))
        throw std::runtime_error("invalid slice configuration");
#else
    constexpr bool resume=false;
#endif
    const char *columns=std::getenv("DS_LOGITS");
    std::ofstream logits;
    unsigned vocab=129280;
    if(columns){
        uint32_t hidden;
        std::memcpy(&hidden,at(0x05800008u),4);
#ifdef DS_PREFILL_TEST
        if(hidden==32)vocab=64;
#endif
        if((hidden!=5120 && vocab!=64) || std::string(columns)!=std::to_string(vocab) || snapshot)
            throw std::runtime_error("logit trace requires a matching firmware image and vocabulary");
        logits.open(std::string(argv[1])+"/logits.f32",
                    std::ios::binary|(resume?std::ios::app:std::ios::trunc));
        if(!logits)throw std::runtime_error("cannot create logit trace");
    }
    LayerTrace layers;
    if(const char *layout=std::getenv("DS_TRACE_LAYOUT")){
        if(!columns || !profile)throw std::runtime_error("residual trace requires logits and profile");
        layers.open(argv[1],layout,vocab,resume);
    }
#ifdef DS_PREFILL_TEST
    // A reduced record is 20 bytes of packed KV and 20 bytes of index
    // data. Track individual byte strobes, including the upper word lane.
    const bool reduced=columns && vocab==64;
    constexpr uint64_t kv_base=uint64_t(16)<<28,kv_limit=uint64_t(24)<<28;
    constexpr uint64_t complete_record=(1ULL<<40)-1;
    std::array<std::array<uint64_t,256>,4> written{};
    uint32_t prompt_size=0;
    if(reduced)std::memcpy(&prompt_size,at(0x05800000u),4);
    const bool trace_queries=reduced && prompt_size>64;
    bool sparse_replay=false;
#endif
    uint64_t limit=std::getenv("DS_LIMIT")?strtoull(std::getenv("DS_LIMIT"),nullptr,10):UINT64_MAX;
#ifdef DS_SLICED
    if(!reduced || !layers.enabled || !profile || start>=limit)
        throw std::runtime_error("slices require a reduced trace workload");
    // Both directions follow the same field order. The reloaded image and
    // trace layout come from the digest-checked input set in the driver.
    auto checkpoint=[&](auto &io){
        io(t,n,random_state,previous,aw,w,addr,data,mask,reads,writes,weight_reads,tokens);
        for(auto &v:lite_reads)io(v);
        for(auto &v:lite_writes)io(v);
        io(burst_bytes,beats,bursts,peak,gaps,first,last,sparse_replay);
        for(auto *h:{&lite_ar,&lite_aw,&lite_w,&token,&burst_ar})io.channel(*h);
        uint32_t count=queue.size();
        io(count);
        if(count>16)throw std::runtime_error("invalid saved read count");
        queue.resize(count);
        for(auto &r:queue)io(r.addr,r.due,r.beats,r.width);
        for(auto &source:written)for(auto &record:source)io(record);
        io.ram();
        layers.checkpoint(io);
        io.close();
    };
    if(resume){
        SliceIO<VerilatedRestore> input("DS_LOAD_STATE");
        checkpoint(input);
        if(n!=start || t.clk || !t.rst_n || t.halted || t.trap)
            throw std::runtime_error("invalid restored cycle or clock");
    }
#endif
    for(;n<limit && !t.halted && !t.trap;n++){
#ifdef DS_SLICED
        // Stop before observing this cycle, after the preceding falling
        // edge and every slave side effect. Resume at the very same point.
        if(n==stop){
            logits.close();
            std::cout.flush();
            std::cerr.flush();
            if(!logits || !std::cout || !std::cerr)
                throw std::runtime_error("failed to flush slice outputs");
            SliceIO<VerilatedSave> output("DS_SAVE_STATE");
            checkpoint(output);
            return 75;
        }
#endif
        if(profile && previous!=t.progress){
            previous=t.progress;
            if(layers.enabled)layers.progress(previous);
#ifdef DS_PREFILL_TEST
            if(trace_queries && (previous>>30)){
                std::cerr<<"KV_QUERY tag="<<(previous>>30)<<" pos="<<((previous>>8)&0xfffff)
                         <<" layer="<<(previous&255)<<"\n";
            }else
#endif
            {
                if(snapshot)boundaries.push_back({previous>>28,n,reads,writes,bursts,beats,lite_reads,lite_writes});
                std::cerr<<"pos="<<((previous>>8)&0xfffff)<<" layer="<<(previous&255)
                         <<" cycles="<<n<<" reads="<<reads<<" writes="<<writes;
#ifdef DS_BURST
                std::cerr<<" beats="<<beats<<" bursts="<<bursts<<" bytes="<<burst_bytes
                         <<" lite_weights="<<weight_reads;
#endif
                std::cerr<<"\n";
            }
        }
        if(snapshot && t.progress==1)break;
        unsigned v=rnd(random_state);

        t.token_ready=(v&1)!=0;
        t.m_axi_arready=!t.m_axi_rvalid && (v&6);
        t.m_axi_awready=!aw && !t.m_axi_bvalid && (v&8);
        t.m_axi_wready=!w && !t.m_axi_bvalid && (v&16);
#ifdef DS_BURST
        t.w_axi_arready=queue.size()<16 && (v&0xE0);
        if(!queue.empty() && !t.w_axi_rvalid && n>=queue.front().due && (v&0x1F00)){
            const auto &read=queue.front();
            t.w_axi_rvalid=1; t.w_axi_rlast=read.beats==1; t.w_axi_rresp=0;
            // A sparse fixture may not contain the padding outside a tensor.
            // Poison the missing lanes, and DECERR a wholly unmapped beat.
            unsigned present=0;
            for(int j=0;j<8;j++){
                uint64_t a=(read.addr&~31ULL)+4*j;
                if(a<read.addr || a>=read.addr+read.width){t.w_axi_rdata[j]=0xdeadbeef;continue;}
                auto it=weights.upper_bound(a);
                t.w_axi_rdata[j]=0x7fc17fc1;
                if(it!=weights.begin()){
                    --it;
                    if(a-it->first+4<=it->second.size){
                        std::memcpy(&t.w_axi_rdata[j],it->second.p+(a-it->first),4);
                        present++;
                    }
                }
            }
            if(!present){ t.w_axi_rresp=3;std::cerr<<"Burst DECERR "<<read.addr<<"\n"; }
            if(present*4<read.width) gaps++;
        }
#endif
        t.eval();
#ifdef DS_STACK_TEST
        auto local=[](uint64_t a){return a>=0x03ffe000 && a<0x04000000;};
        if((t.m_axi_arvalid && local(t.m_axi_araddr)) ||
           (t.m_axi_awvalid && local(t.m_axi_awaddr)))
            throw std::runtime_error("private stack address on external AXI");
#endif
        lite_ar.sample("Lite AR",t.m_axi_arvalid,t.m_axi_arready,t.m_axi_araddr,t.m_axi_arprot);
        lite_aw.sample("Lite AW",t.m_axi_awvalid,t.m_axi_awready,t.m_axi_awaddr,t.m_axi_awprot);
        lite_w.sample("Lite W",t.m_axi_wvalid,t.m_axi_wready,t.m_axi_wdata,t.m_axi_wstrb);
        token.sample("token",t.token_valid,t.token_ready,t.token_id);
#ifdef DS_BURST
        burst_ar.sample("burst AR",t.w_axi_arvalid,t.w_axi_arready,t.w_axi_araddr,
                        (t.w_axi_arlen<<5)|(t.w_axi_arsize<<2)|t.w_axi_arburst);
        if(t.w_axi_arvalid && first==UINT64_MAX)first=n;
        const bool take_r=t.w_axi_rvalid && t.w_axi_rready;
        if(t.w_axi_arready && t.w_axi_arvalid){
            unsigned len=1u+t.w_axi_arlen;
            auto a=t.w_axi_araddr;
            unsigned width=1u<<t.w_axi_arsize;
            if((width!=32 && width!=8) || t.w_axi_arburst!=1 || (a&(width-1)) ||
               (a&4095)+width*len>4096 || a<ram_end)throw std::runtime_error("AXI burst geometry");
            queue.push_back({a,n+30+((v>>16)%51),len,width});bursts++;
            peak=std::max<uint64_t>(peak,queue.size());
        }
#endif
        bool ar=t.m_axi_arready && t.m_axi_arvalid;
        bool r=t.m_axi_rready && t.m_axi_rvalid;
        bool b=t.m_axi_bready && t.m_axi_bvalid;
        uint64_t ra=t.m_axi_araddr;
        if(ar){
            const unsigned prot=t.m_axi_arprot;
            if((prot&3) || (prot && ra>=ram_end))
                throw std::runtime_error("invalid AXI read protection");
            lite_reads[region(ra,prot==4)]++;
        }
        if(t.m_axi_awvalid && t.m_axi_awready){aw=true;addr=t.m_axi_awaddr;}
        if(t.m_axi_wvalid && t.m_axi_wready){w=true;data=t.m_axi_wdata;mask=t.m_axi_wstrb;}
#ifdef DS_PREFILL_TEST
        if(reduced && !tokens){
            const unsigned layer=t.progress&255;
            if(aw && w && addr>=kv_base && addr<kv_limit){
                unsigned src=(addr-kv_base)>>29;
                unsigned idx=((addr-kv_base)>>9)&0xfffff;
                unsigned off=addr&511;
                if(idx>=256 || off>32 || layer!=2+6*src || (mask!=15 && mask!=240))
                    throw std::runtime_error("bad compressed write geometry or producer layer");
                uint64_t strobes=uint64_t(mask)<<off;
                if(written[src][idx]&strobes)throw std::runtime_error("duplicate compressed byte write");
                written[src][idx]|=strobes;
            }
            if(ar && ra>=kv_base && ra<kv_limit){
                unsigned src=(ra-kv_base)>>29;
                unsigned idx=((ra-kv_base)>>9)&0xfffff;
                if(idx>=256 || (ra&511)>32 || written[src][idx]!=complete_record)
                    throw std::runtime_error("invalid or incomplete compressed record read");
                const unsigned pos=(t.progress>>8)&0xfffff;
                if(trace_queries){
                    // Later positions in this tile can already have fully
                    // written records. Completion alone cannot prove causality.
                    unsigned visible=(pos+1)/(src==3 ? 1 : 2);
                    bool correct_layer=layer==2+6*src ||
                        (src==3 && layer>=24 && layer<=36 && layer%4==0);
                    if((t.progress>>30)!=2 || pos>=prompt_size || !correct_layer || idx>=visible)
                        throw std::runtime_error("compressed read outside current query prefix");
                }
                // These lanes contain index data exclusively. Observe a
                // post-pruning search after position 127 through external AR.
                if(src==3 && (ra&511)>=24 && pos>=128 &&
                   (layer==24 || layer==28 || layer==32 || layer==36))
                    sparse_replay=true;
            }
        }
#endif
        if(t.token_valid && t.token_ready){
            if(layers.enabled)layers.token(t.progress);
            if(columns){
                // Sample committed write-through RAM on the token handshake.
                for(unsigned pos=0;pos<vocab*4;pos+=4096){
                    auto page=pages.find((0x05400000u+pos)>>12);
                    if(page==pages.end())throw std::runtime_error("missing logit page");
                    unsigned left=vocab*4-pos;
                    logits.write(reinterpret_cast<const char*>(page->second.data()),left<4096?left:4096);
                }
                logits.flush();
                if(!logits)throw std::runtime_error("logit export failed");
            }
#ifdef DS_PREFILL_TEST
            // Read only the architecturally committed prefix of the four
            // compressed stores at the first output, never DUT state.
            if(reduced && !tokens){
                const auto plen=prompt_size;
                if(!plen || plen>256)throw std::runtime_error("bad reduced prompt size");
                std::ofstream kv(std::string(argv[1])+"/prefix.bin",std::ios::binary);
                for(unsigned src=0;src<4;src++){
                    uint64_t start=uint64_t(16+2*src)<<28;
                    unsigned count=src==3 ? plen : plen/2;
                    for(unsigned j=0;j<256;j++){
                        if(written[src][j]!=(j<count?complete_record:0))
                            throw std::runtime_error("incomplete or out-of-prefix compressed record");
                        if(j>=count)continue;
                        auto p=start+512*j;
                        if(!pages.count(p>>12))throw std::runtime_error("missing KV page");
                        kv.write(reinterpret_cast<const char*>(at(p)),512);
                    }
                }
                kv.close();
                if(!kv)throw std::runtime_error("KV prefix export failed");
                std::cerr<<"KV_CHECK window_crossed="<<(plen>128)
                         <<" sparse_replay="<<sparse_replay<<"\n";
            }
#endif
            if(profile || columns)
                std::cerr<<"TOKEN_TIMING index="<<tokens<<" cycles="<<(n+1)
                         <<" beats="<<beats<<" bytes="<<burst_bytes<<" reads="<<reads
                         <<" writes="<<writes<<" lite_weights="<<weight_reads<<"\n";
            std::cout<<"TOKEN "<<t.token_id<<std::endl;tokens++;
        }
        t.clk=1;t.eval();t.clk=0;
#ifdef DS_BURST
        if(take_r){
            t.w_axi_rvalid=0;
            last=n;beats++;burst_bytes+=queue.front().width;queue.front().addr+=queue.front().width;
            if(--queue.front().beats==0)queue.pop_front();
        }
#endif
        if(r)t.m_axi_rvalid=0;
        if(b)t.m_axi_bvalid=0;
        if(ar){
            if(ra&7)throw std::runtime_error("unaligned AR");
            t.m_axi_rresp=0;
            if(ra<ram_end)std::memcpy(&t.m_axi_rdata,at(ra),8);
            else{
                auto it=weights.upper_bound(ra);
                bool below=it==weights.begin();
                if(!below)--it;
                if(below || ra-it->first>=it->second.size){
                    std::cerr<<"DECERR address="<<ra<<" weight_reads="<<weight_reads<<"\n";
                    t.m_axi_rresp=3;t.m_axi_rdata=0;
                }else{
                    std::memcpy(&t.m_axi_rdata,it->second.p+(ra-it->first),8);
                    weight_reads++;
                }
            }
            t.m_axi_rvalid=1;reads++;
        }
        if(aw && w){
            if(addr>=ram_end || (addr&7))throw std::runtime_error("invalid AW");
            lite_writes[region(addr,false)]++;
            if(layers.enabled)layers.store(addr,mask);
            auto p=at(addr);
            for(int i=0;i<8;i++)if(mask&(1<<i))p[i]=data>>(i*8);
            t.m_axi_bvalid=1;aw=w=false;writes++;
        }
        t.eval();
    }
    uint64_t nr=0,nw=0;
    std::cerr<<"LITE";
    for(unsigned k=0;k<Categories;k++){
        std::cerr<<" rd_"<<names_lite[k]<<"="<<lite_reads[k]
                 <<" wr_"<<names_lite[k]<<"="<<lite_writes[k];
        nr+=lite_reads[k];nw+=lite_writes[k];
    }
    std::cerr<<"\n";
    if(nr!=reads || nw!=writes)throw std::runtime_error("unaccounted Lite traffic");
    std::cerr<<"AXI cycles="<<n<<" reads="<<reads<<" writes="<<writes<<" tokens="<<tokens
             <<" halted="<<int(t.halted)<<" status="<<t.status<<" trap="<<int(t.trap)<<"\n";
#ifdef DS_BURST
    std::cerr<<"Burst latency=30..80 bursts="<<bursts<<" beats="<<beats
             <<" peak_pending="<<peak<<" partial_fixture_beats="<<gaps<<" bus_window="<<(beats?last-first+1:0)<<"\n";
    if(!t.status && (!queue.empty() || t.w_axi_arvalid))throw std::runtime_error("undrained reads");
#endif
    bool ok=t.halted && !t.status && !t.trap && tokens;
    if(snapshot){
        ok=t.progress==1 && !t.trap && !t.halted && !t.status && !tokens;
        if(ok){
            if(profile){
                // The last boundary is the entry to layer 1. The preceding
                // intervals partition [0,n), even when a phase is revisited.
                static const char *names[]={"boot_embedding","hc_attn","norm","index_compress",
                    "quant8","wq_a","wq_b","wkv","attention_heads","wo_a","wo_b",
                    "expand","hc_ffn","moe_gate","moe_experts","logits"};
                std::array<Boundary,16> sums{};
                std::array<uint64_t,16> windows{};
                for(size_t k=1;k<boundaries.size();k++){
                    auto a=boundaries[k-1],b=boundaries[k];
                    auto &r=sums[a.phase];
                    r.cycles+=b.cycles-a.cycles;
                    r.reads+=b.reads-a.reads;
                    r.writes+=b.writes-a.writes;
                    r.bursts+=b.bursts-a.bursts;
                    r.beats+=b.beats-a.beats;
                    for(unsigned j=0;j<Categories;j++){
                        r.rd[j]+=b.rd[j]-a.rd[j];
                        r.wr[j]+=b.wr[j]-a.wr[j];
                    }
                    if(beats){
                        auto lo=std::max(first,a.cycles),hi=std::min(last+1,b.cycles);
                        if(hi>lo)windows[a.phase]+=hi-lo;
                    }
                }
                std::ofstream csv(std::string(argv[1])+"/phases.csv");
                csv<<"phase,cycles,percent,reads,writes,bursts,beats,bus_window,beat_rate";
                for(unsigned j=0;j<Categories;j++)
                    csv<<",rd_"<<names_lite[j]<<",wr_"<<names_lite[j];
                csv<<'\n';
                for(size_t i=0;i<sums.size();i++){
                    const auto &r=sums[i];
                    if(!r.cycles)continue;
                    csv<<names[i]<<','<<r.cycles<<','<<100.*r.cycles/n<<','<<r.reads<<','
                       <<r.writes<<','<<r.bursts<<','<<r.beats<<','<<windows[i]<<','
                       <<(windows[i]?double(r.beats)/windows[i]:0.);
                    for(unsigned j=0;j<Categories;j++)csv<<','<<r.rd[j]<<','<<r.wr[j];
                    csv<<'\n';
                }
                csv.close();
                if(!csv)throw std::runtime_error("phase CSV write failed");
            }
            std::ofstream out(std::string(argv[1])+"/state.bin",std::ios::binary);
            for(auto &page:pages)if(page.first<(1ULL<<14)){
                out.seekp(page.first<<12);
                out.write(reinterpret_cast<const char*>(page.second.data()),4096);
            }
            out.close();
            if(!out)throw std::runtime_error("cannot write snapshot");
            std::cerr<<"Captured work RAM on entry to layer 1, position 0\n";
        }
    }
    if(ok && layers.enabled)layers.finish(tokens);
    t.final();
    for(auto &w:weights)munmap(const_cast<unsigned char*>(w.second.p),w.second.size);
    return ok?0:1;
}catch(const std::exception& e){std::cerr<<e.what()<<"\n";return 2;}
