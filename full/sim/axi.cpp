// AXI4-Lite memory slave for the physical integration top. No DUT internals.
#include "Vds_soc_axi.h"
#include <array>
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

using Page=std::array<unsigned char,4096>;
static std::unordered_map<uint64_t,Page> pages;
static constexpr uint64_t ram_end=1ULL<<35;
struct Region {const unsigned char *p; uint64_t size;};
static std::map<uint64_t,Region> weights;
static unsigned char *at(uint64_t p){
    return &pages[p>>12][p&4095];
}
static void load(const std::string &dir){
    std::ifstream in(dir+"/axi.txt");
    if(!in)throw std::runtime_error("missing axi.txt");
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
            if(n<=0 || (n&7) || (p&7) || p<ram_end)throw std::runtime_error("bad AXI region");
            auto bytes=mmap(nullptr,n,PROT_READ,MAP_PRIVATE,fd,0);
            close(fd);
            if(bytes==MAP_FAILED)throw std::runtime_error("mmap failed");
            if(!weights.emplace(p,Region{static_cast<const unsigned char*>(bytes),uint64_t(n)}).second)
                throw std::runtime_error("duplicate weight region");
            continue;
        }
        if(kind!='R' || p>=ram_end)throw std::runtime_error("bad RAM address");
        std::ifstream f(dir+"/"+file,std::ios::binary);
        if(!f)throw std::runtime_error("missing "+file);
        while(f.peek()!=EOF){
            size_t pos=p&4095;
            f.read(reinterpret_cast<char*>(pages[p>>12].data()+pos),4096-pos);
            if(f.gcount()==0)throw std::runtime_error("read error "+file);
            p+=f.gcount();
        }
    }
}
static unsigned rnd(){
    static uint32_t x=1214;
    x^=x<<13;x^=x>>17;return x^=x<<5;
}
int main(int argc,char **argv)try{
    // Optional test-only stop at the next layer boundary. The write-through
    // RAM contains the architectural data, with no access to DUT internals.
    bool snapshot=argc==3 && std::string(argv[2])=="--capture-layer0";
    if(argc!=2 && !snapshot)return 2;
    load(argv[1]);
    Vds_soc_axi t;
    t.clk=0;t.resetn=0;t.m_axi_rvalid=0;t.m_axi_bvalid=0;
    t.m_axi_rresp=0;t.m_axi_bresp=0;
    t.m_axi_arready=0;t.m_axi_awready=0;t.m_axi_wready=0;t.token_ready=0;t.eval();
    bool aw=false,w=false;
    uint64_t addr=0,data=0,reads=0,writes=0,tokens=0,n=0;
    unsigned mask=0;
    uint64_t weight_reads=0;
    uint64_t limit=std::getenv("DS_LIMIT")?strtoull(std::getenv("DS_LIMIT"),nullptr,10):UINT64_MAX;
    for(;n<limit && !t.halted && !t.trap;n++){
        if(snapshot && t.progress==1)break;
        unsigned v=rnd();
        t.resetn=n>=6;
        t.token_ready=(v&1)!=0;
        t.m_axi_arready=!t.m_axi_rvalid && (v&6);
        t.m_axi_awready=!aw && !t.m_axi_bvalid && (v&8);
        t.m_axi_wready=!w && !t.m_axi_bvalid && (v&16);
        t.eval();
        bool ar=t.m_axi_arready && t.m_axi_arvalid;
        bool r=t.m_axi_rready && t.m_axi_rvalid;
        bool b=t.m_axi_bready && t.m_axi_bvalid;
        uint64_t ra=t.m_axi_araddr;
        if(t.m_axi_awvalid && t.m_axi_awready){aw=true;addr=t.m_axi_awaddr;}
        if(t.m_axi_wvalid && t.m_axi_wready){w=true;data=t.m_axi_wdata;mask=t.m_axi_wstrb;}
        if(t.token_valid && t.token_ready){std::cout<<"TOKEN "<<t.token_id<<std::endl;tokens++;}
        t.clk=1;t.eval();t.clk=0;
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
            auto p=at(addr);
            for(int i=0;i<8;i++)if(mask&(1<<i))p[i]=data>>(i*8);
            t.m_axi_bvalid=1;aw=w=false;writes++;
        }
        t.eval();
    }
    std::cerr<<"AXI cycles="<<n<<" reads="<<reads<<" writes="<<writes<<" tokens="<<tokens
             <<" halted="<<int(t.halted)<<" status="<<t.status<<" trap="<<int(t.trap)<<"\n";
    bool ok=t.halted && !t.status && !t.trap && tokens;
    if(snapshot){
        ok=t.progress==1 && !t.trap && !t.halted && !t.status && !tokens;
        if(ok){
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
    t.final();
    for(auto &w:weights)munmap(const_cast<unsigned char*>(w.second.p),w.second.size);
    return ok?0:1;
}catch(const std::exception& e){std::cerr<<e.what()<<"\n";return 2;}
