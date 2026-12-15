// Drive the real CPU through external pins only. A store and a token write
// after the stop instruction make unintended continued execution observable.
static int halt_test(){
    Verilated::randReset(2);
    Model t;
    t.clk=0; t.rst_n=0; t.cfg_valid=t.cfg_run=t.fault_clear=0;
    t.m_axi_rvalid=t.m_axi_bvalid=t.m_axi_rresp=t.m_axi_bresp=0;
    t.m_axi_arready=t.m_axi_awready=t.m_axi_wready=t.token_ready=1;
#ifdef DS_BURST
    t.w_axi_arready=1; t.w_axi_rvalid=t.w_axi_rlast=t.w_axi_rresp=0;
#endif
    auto tick=[&](){t.eval();t.clk=1;t.eval();t.clk=0;t.eval();};
    for(int i=0;i<6;i++)tick();
    t.rst_n=1;tick();
    // Bypass the deployment encoder. The silicon boundary must reject a
    // damaged map before any CPU fetch, even if the host tries to run it.
    const auto quiet_map=[&](){
        if(t.m_axi_arvalid || t.m_axi_awvalid || t.m_axi_wvalid ||
           t.token_valid || t.trap || t.progress)
            throw std::runtime_error("activity during map rejection");
#ifdef DS_BURST
        if(t.w_axi_arvalid)throw std::runtime_error("weight burst during map rejection");
#endif
    };
    const auto entry=[&](unsigned slot,uint64_t base,uint64_t bytes){
        uint8_t record[11]={uint8_t(slot)};
        for(unsigned j=0;j<5;++j){
            record[5-j]=uint8_t(base>>(8*j));
            record[10-j]=uint8_t(bytes>>(8*j));
        }
        for(auto byte:record){
            t.cfg_valid=0;
            t.cfg_data=uint8_t(~byte);
            tick(); // a gap with unrelated data before every accepted byte
            quiet_map();
            if(!t.cfg_ready || t.fault_irq || t.halted || t.status)
                throw std::runtime_error("premature mapping fault");
            t.cfg_valid=1;
            t.cfg_data=byte;
            tick();
            quiet_map();
        }
        t.cfg_valid=0;
    };
    constexpr uint64_t first=1ULL<<35, limit=1ULL<<40;
    for(unsigned i=0;i<3;++i){
        entry(63,i==2 ? limit-32 : first,i==2 ? 32 : 40);
        entry(1,i==0 ? first : i==1 ? first+32 : first+64,32);
        t.cfg_run=1;
        for(unsigned wait=0;wait<256;++wait){
            quiet_map();
            if(t.cfg_ready || !t.halted || !t.fault_irq || t.status!=0x306)
                throw std::runtime_error("mapping rejection not sticky");
            tick();
        }
        t.cfg_run=0;
        t.fault_clear=1;tick();t.fault_clear=0;tick();
        quiet_map();
        if(t.halted || t.fault_irq || t.status || !t.cfg_ready)
            throw std::runtime_error("mapping restart failed");
    }
    // Reconfigure and boot after each soft clear, including a return to fault.
    // x1 is the control base. Encode the RV32 I/S immediates directly
    // from word indices. A successful capability probe stops with x3.
    const auto load=[](unsigned port){ return (port<<22) | 0x0000a183u; };
    const auto store=[](unsigned port,unsigned src=0,unsigned width=2){
        const unsigned offset=port*4;
        return ((offset>>5)<<25) | (src<<20) | (1u<<15) | (width<<12) |
               ((offset&31u)<<7) | 0x23u;
    };
    constexpr uint32_t access_fault=0x126;
#ifdef DS_BURST
    constexpr bool wide=true;
#else
    constexpr bool wide=false;
#endif
#ifdef DS_PREFILL_TEST
    constexpr bool tile=true;
#else
    constexpr bool tile=false;
#endif
    struct Case {
        uint32_t instruction, status;
        bool report=false;
        uint32_t setup=0x13, setup2=0x13;
    };
    std::vector<Case> cases = {
#ifdef DS_STACK_TEST
        {0x03ffe1b7,0},     // write a nonzero private word and stop
        {0x03ffe1b7,0},     // check the same address after soft clear
#endif
#ifdef DS_PREFILL_TEST
        {0x000201b7,0x303}, // DECERR on the last dot line
        {0x000201b7,0x123}, // dirty final high word after soft clear
        {0x000201b7,0},     // same program, clean restart and exact result
        {store(45),0x123},  // zero-size ordered dot
        {store(44),0x123},  // zero-size residual transform
        {store(40),0x121},  // projection without descriptors
        {load(45),0,true},  // dot result clears on restart
#endif
        {0x00002183,0x303}, // lw x3,0(x0)   return DECERR after progress
        {store(5),0x120},   // zero-size dense
        {store(9),0x101},   // zero-size MoE
        {store(10),0x101},  // push before command
        {store(11),0x101},  // gate DMA before command
        {store(13),0x101},  // expert DMA before command
        {load(8),access_fault}, {load(12),access_fault}, {load(14),access_fault},
        {store(65,2),access_fault},  // former token alias at +0x104
        {store(66),access_fault},    // former stop alias at +0x108
        {load(79),access_fault},     // former status alias at +0x13c
        {store(1,2),access_fault,false,0x600000b7}, // high bit of alias range
        {store(0,2),access_fault,false,0x800000b7}, // scalar weight store
        {0x00408067,access_fault},   // jalr x0,4(x1) fetch from readable MMIO
        // Start H=F=32, then try to start again before providing X.
        {store(9,3),access_fault,false,0x10100193,store(9,3)}
    };
    // Exercise every illegal direction and both partial store widths.
    // This pin-level oracle is independent of the RTL package decoder.
    for(unsigned p=0;p<64;p++){
        bool readable=p==1 || p==8 || p==12 || p==14 || p==15 || p==31 ||
                      p==40 || p==41 || (tile && p==45) || p==46;
        bool writable=(p<=30 && p!=8 && p!=12 && p!=14 && p!=15) ||
                      (wide && p==31) || (tile && p>=32 && p<=45);
        if(!readable)cases.push_back({load(p),access_fault});
        if(!writable || p==31)cases.push_back({store(p,2),access_fault});
        uint32_t partial=tile && p>=32 && p<=45 ? (p<=40 ? 0x121u : 0x123u) : access_fault;
        cases.push_back({store(p,2,0),partial});
        cases.push_back({store(p,2,1),partial});
    }
    cases.push_back({load(1),0,true});
    cases.push_back({load(15),0,true});
    cases.push_back({load(31),wide?1u:0u,true});
    cases.push_back({load(40),tile?4u:0u,true});
    cases.push_back({load(41),tile?20u:0u,true});
    cases.push_back({load(46),tile?20480u:0u,true});
    // Start a valid native operation, then issue an impossible transfer
    // while the only producer of its inputs is the blocked CPU.
    for(auto op : {load(12), load(14), store(11), store(13), store(28),
                   store(29), store(31), store(1,2), store(2)}){
        cases.push_back({op,access_fault,false,0x10100193,store(9,3)});
    }
    // An explicit software error still has to reach the host.
    cases.push_back({store(2,2),42,false,0x10100193,store(9,3)});
    cases.push_back({store(2),0});
    cases.push_back({store(5),0x120});
    const auto exercise=[&](const Case &test){
        const uint8_t map[]={1,8,0,0,0,0,0,0,0,0,32};
        for(auto byte:map){
            if(!t.cfg_ready)throw std::runtime_error("configuration unavailable");
            t.cfg_valid=1;t.cfg_data=byte;tick();
        }
        t.cfg_valid=0;t.cfg_run=1;tick();t.cfg_run=0;
        const uint32_t code[]={
            // Two C.NOPs bracket three unaligned RV32 instructions.
            // ADDI crosses the 8-byte line boundary at PC = 0x10006.
            0x00b70001,0x01134000,0xa62302a0,0x00010020,
            test.setup,test.setup2,test.instruction,
            test.report ? store(2,3) : 0x00202023u,store(1,2),0x0000006f,0x00000013,0x00000013
        };
        const bool dot=test.instruction==0x000201b7;
        const uint32_t square[]={
            code[0],code[1],code[2],code[3],
            0x000201b7,              // lui x3,0x20
            store(42,3),store(43,3),
            0x02000193,store(45,3),  // li x3,32 and launch
            load(45),
            0x42a00237,0x0041c1b3,   // xor with bits(16 * (1^2 + 2^2))
            store(2,3),
            0x00202023,0x0020a223,0x0000006f,0x00000013,0x00000013
        };
        const bool stack=test.instruction==0x03ffe1b7;
        const uint32_t restart[]={
            code[0],code[1],code[2],code[3],
            0x03ffe1b7,              // lui x3,0x03ffe
            0x0001a203,0x0021a023,   // lw x4,0(x3) then sw x2,0(x3)
            0x0001a283,0x0022c2b3,   // lw x5,0(x3) then xor x5,x5,x2
            0x00526233,0x0040a423,   // stop with old word OR new mismatch
            0x00202023,0x0020a223,0x0000006f,0x00000013
        };
        const auto *program=stack?restart:dot?square:code;
        unsigned extent=stack?sizeof restart:dot?sizeof square:sizeof code;
        unsigned lines=0;
        int quiet=0;
        for(int i=0;i<20000 && quiet<256;i++){
            t.eval();
            if(t.trap || t.token_valid || t.m_axi_awvalid || t.m_axi_wvalid)
                throw std::runtime_error("unexpected trap, token or RAM store");
#ifdef DS_BURST
            if(t.w_axi_arvalid)throw std::runtime_error("unexpected weight burst");
#endif
            if(t.halted){
                if(t.m_axi_arvalid || t.progress!=42 || t.cfg_ready ||
                   t.status!=test.status || bool(t.fault_irq)!=(test.status!=0))
                    throw std::runtime_error("halt status or traffic violation");
                quiet++;
            }else if(quiet)throw std::runtime_error("spontaneous restart");
            bool read=t.m_axi_arvalid && t.m_axi_arready;
            bool consumed=t.m_axi_rvalid && t.m_axi_rready;
            auto address=t.m_axi_araddr;
            bool operand=dot && address>=0x20000 && address<0x20080;
            if(read && t.m_axi_arprot!=((operand || address==0) ? 0 : 4))
                throw std::runtime_error("instruction or data read hint");
            tick();
            if(consumed)t.m_axi_rvalid=t.m_axi_rresp=0;
            if(read && operand){
                if(address!=0x20000+8*lines || lines>=16)
                    throw std::runtime_error("unexpected dot line");
                lines++;
                t.m_axi_rdata=0x400000003f800000ULL;
                if(lines==16 && test.status==0x303)t.m_axi_rresp=3;
                if(lines==16 && test.status==0x123)t.m_axi_rdata|=1ULL<<32;
                t.m_axi_rvalid=1;
            }else if(read && !dot && test.status==0x303 && address==0){
                t.m_axi_rresp=3;t.m_axi_rvalid=1;
            }else if(read){
                if(address<0x10000 || address>=0x10000+extent || (address&7))
                    throw std::runtime_error("unexpected fetch");
                unsigned k=(address-0x10000)/4;
                t.m_axi_rdata=program[k] | (uint64_t(program[k+1])<<32);
                t.m_axi_rvalid=1;
            }
        }
        if(dot && lines!=16)throw std::runtime_error("incomplete dot traffic");
        if(quiet!=256 || t.m_axi_rvalid)throw std::runtime_error("halt or drain timeout");
        t.fault_clear=1;tick();t.fault_clear=0;tick();
        if(t.halted || t.fault_irq || t.status || !t.cfg_ready || t.progress)
            throw std::runtime_error("soft clear failed");
    };
    for(const auto &test : cases){
        try {
            exercise(test);
        } catch(const std::exception &e){
            std::ostringstream detail;
            detail<<e.what()<<std::hex<<" (instruction 0x"<<test.instruction
                  <<", expected 0x"<<test.status<<", status 0x"<<t.status
                  <<", progress 0x"<<t.progress<<")";
            throw std::runtime_error(detail.str());
        }
    }
    t.final();
    std::cout<<"PASS shard overlap and end wrap: 0x306, no traffic, clear and RV32 reboot\n";
    std::cout<<"PASS halt: "<<cases.size()<<" cases, MMIO access, dense and MoE rejection, "
             <<"stop(0), restart, 256 quiet cycles each\n";
    return 0;
}
