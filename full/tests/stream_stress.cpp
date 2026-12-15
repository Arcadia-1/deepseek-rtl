// Pin-level AXI read slave and local byte scoreboard. No DUT state access.
#include "Vds_axi_stream.h"
#include "verilated.h"
#include <algorithm>
#include <cstdint>
#include <deque>
#include <iostream>
#include <stdexcept>
#include <string>

using u32 = uint32_t;
using u64 = uint64_t;
constexpr u64 Base = 0x812340000ULL;
constexpr unsigned Credits = 16;
enum class Mode { Throughput, Stalls, Stop, LateError, Abort };

struct Read {
    u32 address, width, left, due;
};

struct Slave {
    Vds_axi_stream dut;
    u32 seed, rng;
    unsigned cycle = 0;
    explicit Slave(u32 s) : seed(s), rng(s) {
        dut.clk = dut.rst_n = dut.request = dut.arready = dut.rvalid = 0;
        dut.stop_issue = dut.abort_stream = dut.clear = dut.rlast = dut.rresp = 0;
        dut.mapped = 1;
        dut.address = dut.size = dut.span = 0;
        dut.base = Base;
        dut.length = 0;
        for (unsigned j=0; j<8; ++j) dut.rdata[j] = 0;
        tick();
        tick();
        dut.rst_n = 1;
        tick();
    }
    ~Slave() { dut.final(); }
    void tick() {
        dut.eval();
        dut.clk = 1;
        dut.eval();
        dut.clk = 0;
        dut.eval();
    }
    void check(bool ok, const char *message) const {
        if (!ok) throw std::runtime_error("seed=" + std::to_string(seed) +
            " cycle=" + std::to_string(cycle) + " " + message);
    }
    u32 random_bits() {
        rng ^= rng << 13;
        rng ^= rng >> 17;
        rng ^= rng << 5;
        return rng;
    }
    // Different content after every clear makes stale FIFO data observable.
    static u32 byte_at(u32 addr, u32 salt) {
        u32 x = (addr ^ salt) * 0x9e3779b9u;
        x ^= x >> 16;
        x *= 0x85ebca6bu;
        return (x ^ (x >> 13)) & 255;
    }
    void drive(const Read &r, u32 salt, bool error) {
        dut.rvalid = 1;
        dut.rresp = error ? 3 : 0;
        dut.rlast = r.left == 1;
        for (unsigned j=0; j<8; ++j) {
            u32 word = 0;
            for (unsigned k=0; k<4; ++k) {
                u32 a = (r.address & ~31u) + 4*j + k;
                u32 value = byte_at(a, salt);
                if (a < r.address || a >= r.address + r.width) value ^= 255;
                word |= value << (8*k);
            }
            dut.rdata[j] = word;
        }
    }

    void run(Mode mode, u32 offset, u32 bytes, u32 width) {
        cycle = 0;
        const u32 salt = random_bits();
        const u32 end = offset + bytes;
        const u32 limit = (end + 7) & ~7u;
        const u32 full = limit & ~31u;
        const bool cancel = mode==Mode::Stop || mode==Mode::LateError || mode==Mode::Abort;
        std::deque<Read> queue;
        u32 next = offset & ~31u, consumed = 0, received = 0;
        unsigned high = 0, blocked = 0, first = 0, ar_stalls = 0;
        bool stalled = false, cancelled = false, error = false, injected = false;
        dut.length = limit;
        dut.size = width;
        dut.eval();
        check(dut.idle && !dut.fault && !dut.arvalid && !dut.rready, "dirty start");
        std::cout << "case seed=" << seed << " mode=" << unsigned(mode)
                  << " offset=" << offset << " span=" << bytes << " width=" << width << '\n';
        for (cycle=0; cycle<250000; ++cycle) {
            const u32 bits = random_bits();
            dut.address = (1ULL << 40) + offset + consumed;
            dut.span = bytes - consumed;
            // Force a full FIFO before releasing the consumer in stall and
            // stop cases. Abort while AR number 16 is still unaccepted.
            const bool abort = mode==Mode::Abort && !cancelled &&
                               queue.size()==Credits-1 && dut.arvalid;
            const bool stop = cancel && mode!=Mode::Abort && !cancelled && blocked>=4;
            dut.abort_stream = abort;
            dut.stop_issue = stop;
            dut.clear = abort || stop || cancelled || (mode==Mode::Stalls && cycle==10);
            dut.request = !cycle || mode==Mode::Throughput ||
                          (mode==Mode::Stalls && blocked>=4 && (bits & 3));
            // Stall the first AR, then fill all 16 credits before the
            // minimum return delay. Randomize subsequent AR backpressure.
            dut.arready = !abort && first && (high<Credits || ((bits >> 2) & 7));
            // Keep a presented R beat stable until taken, including on stop.
            if (!dut.rvalid && !queue.empty() && cycle>=queue.front().due && (bits & 0x3e0)) {
                bool late = mode==Mode::LateError && cancelled && !injected;
                drive(queue.front(), salt, late);
                injected |= late;
            }
            dut.eval();
            check(bool(dut.fault)==error, "fault priority or early clear");
            if (cycle) check(!dut.idle, "premature idle");
            if (cancelled || abort || stop) check(!dut.ready, "delivery after cancellation");
            if (cancelled) {
                check(bool(dut.arvalid)==stalled, "new or dropped AR during drain");
                check(bool(dut.rready)==!queue.empty(), "drain lost response credit");
            }
            if (stalled) check(dut.arvalid, "AR withdrawn");
            if (dut.arvalid) {
                if (!first) first = cycle;
                check(queue.size()<Credits && next<limit, "credit or shard overrun");
                // Independently walk the physical shard, splitting on 512
                // bytes and serving only live lanes in a final narrow burst.
                const u32 step = next<full ? 32 : 8;
                const u32 stop_at = next<full ? std::min(full, (next | 511u)+1) : limit;
                const u32 beats = (stop_at-next)/step;
                check(dut.araddr==Base+next && dut.arburst==1 && dut.arlen+1u==beats &&
                      (1u << dut.arsize)==step, "AR geometry or stability");
                if (dut.arready) {
                    queue.push_back({next,step,beats,cycle+30+random_bits()%51});
                    next = stop_at;
                    high = std::max(high, unsigned(queue.size()));
                } else ++ar_stalls;
            }
            stalled = dut.arvalid && !dut.arready;
            const bool take = dut.rvalid && dut.rready;
            if (dut.rvalid && !dut.rready) ++blocked;
            if (take) {
                check(!queue.empty(), "unowned response");
                Read &r = queue.front();
                r.address += r.width;
                if (!--r.left) queue.pop_front();
                ++received;
                if (dut.rresp) error = true;
            }
            if (dut.request && dut.ready) {
                check(consumed+width<=bytes, "excess local transfer");
                for (u32 k=0; k<width; ++k)
                    check(((dut.data[k/4] >> (8*(k%4))) & 255)==byte_at(offset+consumed+k, salt),
                          "local byte mismatch");
                consumed += width;
            }
            if (abort) error = true;
            cancelled |= abort || stop;
            tick();
            if (take) dut.rvalid = 0;
            if (!dut.idle) continue;
            check(!stalled && queue.empty() && !dut.arvalid && !dut.rvalid && !dut.rready,
                  "idle with a transaction outstanding");
            check(bool(dut.fault)==error, "lost terminal error");
            check(high==Credits && ar_stalls && received>=Credits, "missing load coverage");
            if (cancel) {
                check(cancelled && consumed==0 && next<limit, "cancellation not exercised");
                check(error==(mode!=Mode::Stop) && injected==(mode==Mode::LateError),
                      "wrong drain outcome");
            } else {
                check(!error && next==limit && consumed==bytes, "incomplete stream");
                if (mode==Mode::Stalls) check(blocked>=4, "missing FIFO backpressure");
                if (mode==Mode::Throughput) {
                    const u32 clocks = cycle-first+1;
                    std::cout << "aligned seed=" << seed << " bytes=" << bytes
                              << " cycles=" << clocks << " peak_reads=" << high << '\n';
                    check(5ULL*bytes>=4ULL*32*clocks, "aligned payload below 80 percent");
                }
            }
            // Keep clear asserted through the first truly quiescent edge.
            dut.request = dut.stop_issue = dut.abort_stream = 0;
            dut.clear = cancel;
            tick();
            dut.clear = 0;
            check(dut.idle && !dut.fault && !dut.arvalid && !dut.rready, "recovery failed");
            return;
        }
        check(false,"timeout");
    }
};

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    try {
        for (u32 seed : {1214u,0x5eed1234u,0xace01234u}) {
            Slave host(seed);
            host.run(Mode::Throughput,0,128*1024,32);
            for (Mode mode : {Mode::Abort,Mode::Stop,Mode::LateError}) {
                host.run(mode,4093,32768,32);
                host.run(Mode::Stalls,4093,32768,32);
            }
            // Byte offsets include all three partial final shard lengths.
            for (u32 width : {8u,32u})
                for (u32 start : {1u,7u,9u,15u,17u,23u,25u,31u})
                    host.run(Mode::Stalls,4096+start,12288,width);
        }
        std::cout << "PASS ordered 16-credit stream, FIFO stalls, tails, cancellation and recovery\n";
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
