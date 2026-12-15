// Passive observers for writes accepted by the simulated memory. Neither
// initial RAM data nor a previous prediction supplies credit for a new row.
#pragma once
#include <algorithm>
#include <array>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>

class LogitWrites {
    static constexpr uint64_t Base=0x05400000;
    std::vector<uint8_t> mask;
public:
    explicit LogitWrites(unsigned vocab){
        if(vocab && vocab!=64 && vocab!=129280)
            throw std::runtime_error("invalid logit count");
        mask.resize(vocab/2);
    }
    // Both buses use a little-endian mask relative to the supplied address.
    // Logical RAM writes have four strobes, AXI-Lite writes have eight.
    void store(uint64_t address,unsigned strobe,bool permitted=true){
        if(address<Base || address>=Base+8*mask.size())return;
        if(!permitted)throw std::runtime_error("logit write before final layer");
        if((address&3) || strobe>(address&4 ? 15u : 255u))
            throw std::runtime_error("invalid logit strobe");
        mask[(address-Base)/8] |= uint8_t(strobe<<(address&4));
    }
    void token(){
        for(size_t i=0;i<mask.size();++i){
            if(mask[i]!=255){
                const size_t word=2*i+((mask[i]&15)==15);
                throw std::runtime_error("incomplete logit writes at word "+std::to_string(word));
            }
        }
        std::fill(mask.begin(),mask.end(),0);
    }
    template<class State> void checkpoint(State &io){
        io.bytes(mask.data(),mask.size());
    }
};

// The four producers append records in position order. Track only the
// next record for each source, independent of the million-position limit.
// Scales and data can arrive in any order within that record.
class CompressedWrites {
    static constexpr uint64_t Base=16ULL<<28;
    static constexpr uint64_t Limit=24ULL<<28;
    const unsigned prompt, words, capacity;
    const bool tiled, tagged;
    std::array<uint32_t,4> complete{}, received{};
    std::array<std::array<uint8_t,89>,4> seen{};
    bool sparse=false;

    static unsigned count(unsigned src,unsigned positions){
        return src==3 ? positions : positions/2;
    }
    unsigned positions(uint64_t prediction) const {
        if(!prompt || prompt>capacity || prediction>capacity-prompt)
            throw std::runtime_error("compressed context exceeds limit");
        return prompt+unsigned(prediction);
    }
    unsigned visible(uint32_t progress,uint64_t prediction,bool query) const {
        const unsigned end=positions(prediction);
        const unsigned pos=(progress>>8)&0xfffff;
        if(pos>=end || (prediction && pos+1!=end))
            throw std::runtime_error("unexpected compressed position");
        if(query && tagged){
            if((progress>>30)!=2)throw std::runtime_error("read outside index query");
            return pos+1;
        }
        if(progress>>28)throw std::runtime_error("unexpected compressed marker");
        return std::min(end,pos+(tiled && !prediction ? 4u : 1u));
    }
public:
    CompressedWrites(unsigned length,bool reduced,bool tile):
        prompt(length),words(reduced ? 10 : 89),capacity(reduced ? 256 : 1048576),
        tiled(tile),tagged(reduced && length>64){}

    void store(uint64_t address,unsigned mask,uint32_t progress,uint64_t prediction){
        if(address<Base || address>=Limit)return;
        const unsigned src=(address-Base)>>29;
        const unsigned idx=(address>>9)&0xfffff;
        const unsigned word=((address&511)>>2)+(mask==240);
        const unsigned end=visible(progress,prediction,false);
        const unsigned start=(progress>>8)&0xfffff;
        if((address&7) || (mask!=15 && mask!=240) || word>=words ||
           (progress&255)!=2+6*src || idx!=complete[src] ||
           idx<count(src,start) || idx>=count(src,end))
            throw std::runtime_error("bad compressed write geometry, order or layer");
        if(seen[src][word])throw std::runtime_error("duplicate compressed word");
        seen[src][word]=1;
        if(++received[src]==words){
            ++complete[src];
            received[src]=0;
            seen[src].fill(0);
        }
    }
    void read(uint64_t address,uint32_t progress,uint64_t prediction){
        if(address<Base || address>=Limit)return;
        const unsigned src=(address-Base)>>29;
        const unsigned idx=(address>>9)&0xfffff;
        const unsigned layer=progress&255;
        const unsigned end=visible(progress,prediction,true);
        const bool owner=layer==2+6*src;
        const bool reuse=src==3 && layer>=24 && layer<=36 && layer%4==0;
        if((address&7) || (address&511)>=4*words || (!owner && !reuse) ||
           idx>=complete[src] || idx>=count(src,end))
            throw std::runtime_error("compressed read outside completed query prefix");
        if(tagged && reuse && (address&511)>=24 && end>128)sparse=true;
    }
    bool sparse_replay() const {return sparse;}

    // Export the prompt once, then only new slots, in source order at
    // each token. Validate all four sources before publishing any bytes.
    template<class Emit> unsigned token(uint64_t prediction,Emit emit) const {
        const unsigned end=positions(prediction);
        for(unsigned src=0;src<4;++src){
            if(complete[src]!=count(src,end) || received[src])
                throw std::runtime_error("incomplete compressed prefix at token");
        }
        for(unsigned src=0;src<4;++src){
            const unsigned start=prediction ? count(src,end-1) : 0;
            for(unsigned j=start;j<complete[src];++j)
                emit(Base+(uint64_t(src)<<29)+512ULL*j);
        }
        return end;
    }
    template<class State> void checkpoint(State &io){
        io(sparse);
        for(unsigned src=0;src<4;++src){
            io(complete[src],received[src]);
            io.bytes(seen[src].data(),seen[src].size());
            if(complete[src]>count(src,capacity) || received[src]>=words ||
               unsigned(std::count(seen[src].begin(),seen[src].end(),1))!=received[src])
                throw std::runtime_error("invalid saved compressed record");
        }
    }
};
