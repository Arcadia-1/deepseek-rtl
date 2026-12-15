// Private, same-executable snapshots for the reduced AXI regression.
// Only explicit values cross the process boundary. Never copy pointers,
// file handles, container headers or the read-only weight mmap.
#pragma once
#include "verilated_save.h"
#include <type_traits>

template<class Stream>
class SliceIO {
    Stream stream;
public:
    static constexpr bool loading = std::is_same_v<Stream, VerilatedRestore>;
    explicit SliceIO(const char *key) {
        const char *path=std::getenv(key);
        if(!path || !*path)throw std::runtime_error("missing slice path");
        stream.open(path);
        if(!stream.isOpen())throw std::runtime_error("cannot open slice");
    }
    template<class... T> void operator()(T &...v){
        if constexpr(loading) ((stream >> v),...);
        else ((stream << v),...);
    }
    void bytes(void *p, size_t n){
        if constexpr(loading)stream.read(p,n);
        else stream.write(p,n);
    }
    void close(){stream.close();}

    void channel(HeldTransfer &h){(*this)(h.held,h.payload,h.sideband);}
    void ram(){
        uint64_t count=pages.size();
        (*this)(count);
        if(count>ram_end/4096)throw std::runtime_error("bad RAM page count");
        if constexpr(loading){
            pages.clear();
            for(uint64_t i=0;i<count;++i){
                uint64_t key=0;
                (*this)(key);
                if(key>=ram_end/4096 || pages.count(key))
                    throw std::runtime_error("invalid saved RAM page");
                auto &page=pages[key];
                bytes(page.data(),page.size());
            }
        }else{
            for(auto &entry:pages){
                uint64_t key=entry.first;
                (*this)(key);
                bytes(entry.second.data(),entry.second.size());
            }
        }
    }
};
