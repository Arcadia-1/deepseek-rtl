// Bus-only test bench. No model operations, instruction emulation or token lookup.
#include "Vds_soc.h"
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <fstream>
#include <stdexcept>
#include <iostream>
#include <sstream>
#include <vector>
#include <cstring>
#include <cstdlib>
#include "trace_writes.hpp"
struct Mapping {
    const unsigned char *p=nullptr;
    uint64_t size=0;
    void open_file(const std::string &path) {
        int fd=open(path.c_str(),O_RDONLY);
        if(fd<0)throw std::runtime_error("cannot open "+path);
        off_t end=lseek(fd,0,SEEK_END);
        if(end<=0)throw std::runtime_error("empty file "+path);
        size=end;
        void *v=mmap(nullptr,size,PROT_READ,MAP_PRIVATE,fd,0);
        close(fd);
        if(v==MAP_FAILED)throw std::runtime_error("cannot map "+path);
        p=(const unsigned char*)v;
    }
    ~Mapping(){if(p)munmap((void*)p,size);}
};
static Mapping maps[256];
static uint32_t random_state=1214;
static unsigned draw(){
    random_state^=random_state<<13;random_state^=random_state>>17;
    return random_state^=random_state<<5;
}
int main(int argc,char **argv)try{
    if(argc!=2)throw std::runtime_error("provide image directory");
    Verilated::commandArgs(argc,argv);
    const std::string dir=std::string(argv[1])+"/";
    // Anonymous mappings reserve address space only. Physical pages are touched on use.
    constexpr uint64_t ramSize=1ULL<<30;
    auto allocate=[](size_t n){
        void *v=mmap(nullptr,n,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
        if(v==MAP_FAILED)throw std::runtime_error("cannot allocate virtual DRAM");
        return (unsigned char*)v;
    };
    unsigned char *ram=allocate(ramSize),*banks[24]={};
    std::ifstream f(dir+"memory.txt");
    if(!f)throw std::runtime_error("missing memory.txt");
    std::string line;
    while(std::getline(f,line)){
        std::istringstream in(line);char kind;int addr;
        if(!(in>>kind>>addr))throw std::runtime_error("bad manifest line");
        std::string file;std::getline(in>>std::ws,file);
        if(kind=='W' && addr>0 && addr<256) maps[addr].open_file(file);
        else if(kind=='R'){
            std::ifstream blob(dir+file,std::ios::binary|std::ios::ate);
            auto bytes=blob.tellg();
            if(!blob || bytes<0 || addr<0 || size_t(addr)+size_t(bytes)>ramSize)throw std::runtime_error("bad RAM image");
            blob.seekg(0);blob.read((char*)ram+addr,bytes);
            if(!blob)throw std::runtime_error("short read");
        }else throw std::runtime_error("bad memory kind");
    }
    // Passive debug capture only. The firmware writes its output projection to RAM.
    std::ofstream trace;
    const char *count=std::getenv("DS_LOGITS");
    uint32_t hidden;
    std::memcpy(&hidden,ram+0x05800008,4);
    const unsigned columns=count ? (hidden==32 ? 64u : 129280u) : 0;
    LogitWrites coverage(columns);
    if(columns){
        if((hidden!=32 && hidden!=5120) || std::string(count)!=std::to_string(columns))
            throw std::runtime_error("invalid logit count");
        trace.exceptions(std::ios::failbit|std::ios::badbit);
        trace.open(dir+"logits.f32",std::ios::binary);
    }
    Verilated::randReset(2);
    Vds_soc t;
    const bool stalls=std::getenv("DS_STALL");
    uint64_t max_cycles=std::getenv("DS_LIMIT")?strtoull(std::getenv("DS_LIMIT"),nullptr,10):UINT64_MAX;
    uint64_t reads=0,tokens=0,cycles=0,steps=0;
    uint32_t previous=~0u;
    t.clk=0;t.rst_n=0;t.ram_ready=0;t.weight_ready=0;t.token_ready=0;t.eval();
    for(int i=0;i<6;i++){t.clk=1;t.eval();t.clk=0;t.eval();}
    while(!t.halted && !t.trap && cycles<max_cycles){
        t.rst_n=cycles>=6;
        unsigned r=stalls?draw():~0u;
        t.ram_ready=(r&7)!=0;t.weight_ready=(r&56)!=0;t.token_ready=(r&64)!=0;
        t.eval();
        uint64_t addr=t.ram_addr;
        unsigned char *cell=nullptr;
        if(t.ram_valid){
            if(addr%4)throw std::runtime_error("unaligned RAM");
            if(addr<ramSize)cell=ram+addr;
            else {
                unsigned bank=addr>>28;
                if(bank<16 || bank>=24)throw std::runtime_error("bank outside model layout");
                if(!banks[bank])banks[bank]=allocate(1u<<28);
                cell=banks[bank]+(addr&0xfffffff);
            }
            memcpy(&t.ram_rdata,cell,4);
        }
        if(t.weight_valid){
            unsigned slot=(t.weight_addr>>40)&255;
            uint64_t off=t.weight_addr&((1ULL<<40)-1);
            auto &m=maps[slot];
            if(!m.p || off>=m.size)throw std::runtime_error("bad weight read, slot="+std::to_string(slot)+" offset="+std::to_string(off));
            t.weight_data=0;memcpy(&t.weight_data,m.p+off,std::min<uint64_t>(t.weight_bytes,m.size-off));
        }
        t.eval();
        if(t.rst_n && t.ram_valid && t.ram_ready && t.ram_strb){
            if(columns)coverage.store(addr,t.ram_strb);
            for(int i=0;i<4;i++)if(t.ram_strb&(1<<i))cell[i]=t.ram_wdata>>(8*i);
        }
        if(t.rst_n && t.weight_valid && t.weight_ready)reads++;
        if(t.rst_n && t.token_valid && t.token_ready){
            if(columns){
                coverage.token();
                trace.write(reinterpret_cast<char*>(ram+0x05400000),columns*4);
                trace.flush();
            }
            std::cout<<"TOKEN "<<t.token_id<<std::endl;tokens++;
        }
        if(t.rst_n && previous!=t.progress){
            previous=t.progress;steps++;
            if((previous&255)==0 || (previous&255)==39 || getenv("DS_VERBOSE"))
                std::cerr<<"pos="<<(previous>>8)<<" layer="<<(previous&255)<<" cycles="<<cycles<<" reads="<<reads<<std::endl;
        }
        t.clk=1;t.eval(); t.clk=0;t.eval();cycles++;
    }
    std::cerr<<"cycles="<<cycles<<" reads="<<reads<<" layers="<<steps<<" tokens="<<tokens
             <<" halt="<<int(t.halted)<<" status="<<t.status<<" trap="<<int(t.trap)<<std::endl;
    bool pass=t.halted && !t.status && !t.trap && tokens;
    t.final();return pass?0:1;
}catch(const std::exception& e){std::cerr<<"ERROR "<<e.what()<<std::endl;return 2;}
