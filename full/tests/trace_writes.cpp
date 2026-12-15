// Fast monitor tests for the shared worker. Real RV32 traffic is covered
// separately by smoke and the serial, tiled and resumed AXI comparisons.
#include "../sim/trace_writes.hpp"
#include <cstring>
#include <iostream>

static void require(bool value){
    if(!value)throw std::runtime_error("trace observer test failed");
}
template<class F> static void rejects(const std::string &reason,F test){
    try{test();}
    catch(const std::runtime_error &error){
        if(std::string(error.what()).find(reason)!=std::string::npos)return;
        throw;
    }
    throw std::runtime_error("missed "+reason);
}

// Exercise precisely the fields handed to SliceIO without a Verilated model.
struct Snapshot {
    std::vector<uint8_t> saved;
    bool loading=false;
    size_t offset=0;
    void bytes(void *ptr,size_t n){
        auto p=static_cast<uint8_t*>(ptr);
        if(loading){
            require(offset+n<=saved.size());
            std::memcpy(p,saved.data()+offset,n);
            offset+=n;
        }else saved.insert(saved.end(),p,p+n);
    }
    template<class... T> void operator()(T &...v){(bytes(&v,sizeof(v)),...);}
};
static void logits(unsigned vocab){
    constexpr uint64_t base=0x05400000;
    LogitWrites row(vocab);
    rejects("before final layer",[&]{row.store(base,255,false);});
    for(unsigned i=0;i<vocab;i+=2){
        row.store(base+i*4,15);
        row.store(base+i*4,240);
    }
    row.token();
    rejects("word 0",[&]{row.token();}); // a previous row cannot be reused
    row.store(base-4,15);
    row.store(base+vocab*4,15);
    for(unsigned i=0;i<vocab-1;++i)row.store(base+i*4,15);
    const uint64_t last=base+4*(vocab-1);
    row.store(last,7);
    row.store(last,7);
    Snapshot io;
    row.checkpoint(io);
    LogitWrites resumed(vocab);
    io.loading=true;
    resumed.checkpoint(io);
    require(io.offset==io.saved.size());
    rejects("word "+std::to_string(vocab-1),[&]{resumed.token();});
    resumed.store(last,8);
    resumed.token();
}
static uint64_t slot(unsigned src,unsigned idx){
    return (uint64_t(16+2*src)<<28)+512ULL*idx;
}
static void write_word(CompressedWrites &kv,uint64_t p,unsigned j,uint32_t progress,unsigned token){
    kv.store(p+8*(j/2),j%2 ? 240 : 15,progress,token);
}
static void record(CompressedWrites &kv,unsigned src,unsigned idx,unsigned pos,
                   unsigned prediction,unsigned words){
    // Out-of-order words within a single appended record are legal.
    for(unsigned j=words;j>0;--j)
        write_word(kv,slot(src,idx),j-1,(pos<<8)|(2+src*6),prediction);
}
static void decode(bool reduced){
    const unsigned words=reduced ? 10 : 89;
    CompressedWrites kv(3,reduced,true);
    for(unsigned src=0;src<4;++src)record(kv,src,0,0,0,words);
    record(kv,3,1,0,0,words);
    record(kv,3,2,0,0,words);
    std::vector<uint64_t> emitted;
    auto emit=[&](uint64_t address){emitted.push_back(address);};
    require(kv.token(0,emit)==3);
    require(emitted==std::vector<uint64_t>{slot(0,0),slot(1,0),slot(2,0),
                                           slot(3,0),slot(3,1),slot(3,2)});
    emitted.clear();
    const unsigned q=(3<<8)|2;
    const auto p=slot(0,1);
    rejects("incomplete compressed",[&]{kv.token(1,emit);});
    rejects("geometry",[&]{kv.store(p,3,q,1);});
    rejects("geometry",[&]{kv.store(p,15,q+6,1);});
    rejects("geometry",[&]{write_word(kv,p,words,q,1);});
    rejects("geometry",[&]{kv.store(slot(0,0),15,q,1);});
    rejects("geometry",[&]{kv.store(slot(0,2),15,q,1);});
    kv.store(p,240,q,1);
    rejects("duplicate",[&]{kv.store(p,240,q,1);});
    rejects("query prefix",[&]{kv.read(p,q,1);});
    Snapshot io;
    kv.checkpoint(io);
    CompressedWrites resumed(3,reduced,true);
    io.loading=true;
    resumed.checkpoint(io);
    require(io.offset==io.saved.size());
    rejects("duplicate",[&]{resumed.store(p,240,q,1);});
    for(unsigned j=0;j<words;++j)if(j!=1)write_word(resumed,p,j,q,1);
    resumed.read(p+8*((words-1)/2),q,1);
    rejects("query prefix",[&]{resumed.read(p+8*((words+1)/2),q,1);});
    for(unsigned src=1;src<4;++src)record(resumed,src,src==3 ? 3 : 1,3,1,words);
    require(resumed.token(1,emit)==4);
    require(emitted==std::vector<uint64_t>{slot(0,1),slot(1,1),slot(2,1),slot(3,3)});
}
static void tagged_queries(){
    CompressedWrites kv(130,true,true);
    for(unsigned i=0;i<130;++i)record(kv,3,i,i&~3u,0,10);
    const uint32_t query=0x80000000u|(128u<<8)|24;
    // The next slot is already complete in the same tile, but still in the future.
    rejects("query prefix",[&]{kv.read(slot(3,129),query,0);});
    rejects("outside index query",[&]{kv.read(slot(3,128),query&0x0fffffff,0);});
    kv.read(slot(3,128)+24,query,0);
    require(kv.sparse_replay());
    record(kv,3,130,130,1,10);
    kv.read(slot(3,130)+24,query+512,1);
    rejects("position",[&]{kv.read(slot(3,129),query+256,1);});
    rejects("query prefix",[&]{kv.read(slot(3,130),query+513,1);});
}
int main(){
    logits(64);
    logits(129280);
    decode(true);
    decode(false);
    tagged_queries();
    std::cout<<"PASS fresh logits, compressed decode, query bounds and restored coverage\n";
}
