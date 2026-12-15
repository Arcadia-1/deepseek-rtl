// Passive trace of the last prompt position and each subsequent decode input.
// The firmware fences posted stores before progress changes and token handshakes.
// Read only the AXI slave's committed pages. No CPU or accelerator state taps.
class LayerTrace {
    std::ofstream file;
    uint32_t base=0, stride=0, width=0, prompt=0, layer=0;
    uint32_t steps=0;
    uint32_t first() const {
        // Progress identifies the first position of a tile. Only its last
        // active slot can predict the first token. Decode always uses slot 0.
        if(steps)return prompt+steps-1;
        return stride ? ((prompt-1)&~3u) : prompt-1;
    }
    std::vector<uint8_t> written;
    uint64_t buffer() const {
        const uint32_t slot=steps ? 0 : prompt-1-first();
        return base+uint64_t(slot)*stride;
    }
    void capture(){
        for(auto mask:written)
            if(mask!=15)throw std::runtime_error("incomplete residual writes");
        std::fill(written.begin(),written.end(),0);
        uint64_t address=buffer();
        for(uint32_t left=4*width*sizeof(float);left;){
            const auto it=pages.find(address>>12);
            if(it==pages.end())throw std::runtime_error("unmapped residual page");
            unsigned offset=address&4095;
            unsigned bytes=std::min(left,4096u-offset);
            file.write(reinterpret_cast<const char*>(it->second.data()+offset),bytes);
            address+=bytes;
            left-=bytes;
        }
        ++layer;
    }
public:
    bool enabled=false;
    bool tiled() const {return stride!=0;}
    bool at_head(uint32_t value) const {return value==((first()<<8)|39u) && layer==39;}
    void open(const std::string &dir,const char *layout,unsigned vocab,bool resume=false){
        std::istringstream args(layout);
        std::string extra;
        std::memcpy(&prompt,at(0x05800000),4);
        std::memcpy(&width,at(0x05800008),4);
        const uint64_t bytes=16ULL*width;
        if(!(args>>base>>stride) || (args>>extra) || !prompt || prompt>(1u<<20) ||
           width!=(vocab==64 ? 32u : 5120u) || (base&3) || (stride&3) ||
           (stride && stride<bytes) || base<65536 || base+3ULL*stride+bytes>0x03e00000)
            throw std::runtime_error("invalid residual trace layout");
        written.resize(4*width);
        file.exceptions(std::ios::badbit|std::ios::failbit);
        file.open(dir+"/residuals.f32",std::ios::binary|(resume?std::ios::app:std::ios::trunc));
        enabled=true;
    }
#ifdef DS_SLICED
    template<class State> void checkpoint(State &io){
        file.flush();
        io(layer,steps);
        if(layer>=40 || steps>2)throw std::runtime_error("invalid saved trace position");
        io.bytes(written.data(),written.size());
    }
#endif
    void store(uint64_t address,unsigned mask){
        // AXI-Lite writes can update either half of an aligned beat. Count
        // every byte separately so stale pages cannot satisfy a new layer.
        const uint64_t target=buffer();
        if(address+8<=target || address>=target+4*written.size())return;
        for(unsigned j=0;j<2;j++){
            const uint64_t word=address+4*j;
            if(word>=target && (word-target)/4<written.size())
                written[(word-target)/4]|=(mask>>(4*j))&15;
        }
    }
    void progress(uint32_t value){
        // Ignore query entry/exit markers in the reduced long-window image.
        if(value>>28)return;
        if((value>>8)<first())return;
        if((value>>8)!=first() || (value&255)>39)
            throw std::runtime_error("unexpected residual position");
        if(!(value&255)){
            std::fill(written.begin(),written.end(),0);
            return;
        }
        if((value&255)!=layer+1)throw std::runtime_error("missing residual boundary");
        capture();
    }
    void token(uint32_t value){
        if(!at_head(value))
            throw std::runtime_error("token without 40 residual layers");
        capture();
        ++steps;
        layer=0;
    }
    void finish(uint64_t tokens){
        file.close();
        if(!tokens || steps!=tokens || layer)throw std::runtime_error("incomplete residual trace");
    }
};
