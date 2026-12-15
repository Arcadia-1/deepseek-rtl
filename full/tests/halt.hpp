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
    enum DelayedRead { Immediate, DotLine, ValueLine, InputLine, GainLow, GainHigh };
    struct Case {
        uint32_t instruction, status;
        bool report=false;
        uint32_t setup=0x13, setup2=0x13;
        DelayedRead stall=Immediate;
    };
    std::vector<Case> cases = {
#ifdef DS_STACK_TEST
        {0x03ffe1b7,0},     // write a nonzero private word and stop
        {0x03ffe1b7,0},     // check the same address after soft clear
#endif
#ifdef DS_PREFILL_TEST
        {0x810001b7,0x123}, // no RMS factor, no operand traffic
        {0x810001b7,0x301,false,0x3f8001b7,store(41,3)}, // final group crosses map limit
        {0x810001b7,0x303,false,0x3f8001b7,store(41,3)}, // DECERR on last split gain
        {0x810001b7,0x123,false,0x3f8001b7,store(41,3)}, // nonfinite final gain
        {0x100601b7,0x123}, // normalized value command without a denominator
        {0x100601b7,0x123,false,0x3f0011b7,store(41,3)}, // denominator below one
        {0x100a01b7,0x123,false,0x3f8001b7,store(41,3)}, // last BF16 rounding overflows
        {0x000601b7,0x303}, // DECERR on the final value line, no partial output
        {0x000601b7,0x123}, // poisoned value after restart, no writeback
        {0x000201b7,0x303}, // DECERR on the last dot line
        {0x000201b7,0x123}, // dirty final high word after soft clear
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
#ifdef DS_PREFILL_TEST
    // In each pair the same failing column retires while the next read
    // waits for data. Only the eventual response code changes.
    for(auto status:{0x123u,0x303u}){
        cases.push_back({0x000201b7,status,false,0x13,0x13,DotLine});
        cases.push_back({0x000a01b7,status,false,0x13,0x13,ValueLine});
        cases.push_back({0x810001b7,status,false,0x400001b7,store(41,3),InputLine});
        for(auto half:{GainLow,GainHigh})
            cases.push_back({0x810001b7,status,false,0x3f8001b7,store(41,3),half});
    }
    cases.push_back({0x000201b7,0}); // clean restart and exact square after soft clear
#endif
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
        const bool rms=test.instruction==0x810001b7;
        const bool missing_factor=rms && test.setup==0x13;
        const uint8_t limit=rms?(test.status==0x301?64:72):32;
        const uint8_t map[]={1,8,0,0,0,0,0,0,0,0,limit};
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
        const bool stalled_gain=test.stall==GainLow || test.stall==GainHigh;
        const bool bad_norm=test.instruction==0x100601b7;
        const bool late_overflow=test.instruction==0x100a01b7;
        const bool values=test.instruction==0x000601b7 || bad_norm || late_overflow ||
                          test.stall==ValueLine;
        const uint32_t scale[]={
            code[0],code[1],code[2],code[3],
            test.setup,test.setup2,
            0x00200193,store(42,3), // gain offset 2, all 8 groups split
            0x000201b7,store(43,3), // in place at 0x20000
            test.instruction,0x10018193, // 32 columns, slot 1
            store(44,3),
            0x00202023,0x0020a223,0x0000006f
        };
        const uint32_t weighted[]={
            code[0],code[1],code[2],code[3],
            test.setup,test.setup2,
            0x000301b7,store(42,3),  // list at 0x30000
            0x000401b7,store(43,3),  // destination at 0x40000
            test.instruction,0x02018193, // value command, 32 columns
            store(44,3),
            0x00202023,0x0020a223,0x0000006f
        };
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
        const auto *program=rms?scale:stack?restart:dot?square:values?weighted:code;
        unsigned extent=rms?sizeof scale:stack?sizeof restart:dot?sizeof square:values?sizeof weighted:sizeof code;
        const unsigned slots=(late_overflow || test.stall==ValueLine)?2:1;
        unsigned lines=0,descriptors=0,gain_lines=0,delay=0;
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
            bool operand=(dot || values || rms) && address>=0x20000 && address<0x20000+128*slots;
            bool list=values && address>=0x30000 && address<0x30000+8*slots;
            bool gain=rms && address>=(1ULL<<35);
            if(read && t.m_axi_arprot!=((operand || list || gain || address==0) ? 0 : 4))
                throw std::runtime_error("instruction or data read hint");
            if(delay && (read || t.m_axi_rvalid || !t.m_axi_rready || t.halted || t.fault_irq))
                throw std::runtime_error("abandoned outstanding DMA read");
            if(test.stall!=Immediate && t.m_axi_rvalid && (t.halted || t.fault_irq))
                throw std::runtime_error("halted before accepting the delayed response");
            tick();
            if(consumed)t.m_axi_rvalid=t.m_axi_rresp=0;
            if(delay && --delay==0){
                t.m_axi_rresp=test.status==0x303 ? 3 : 0;
                t.m_axi_rvalid=1;
            }
            if(read && gain){
                if(lines!=16 || address!=(1ULL<<35)+8*((gain_lines+1)/2))
                    throw std::runtime_error("bad split gain read");
                gain_lines++;
                t.m_axi_rdata=0x3f803f803f803f80ULL;
                if(stalled_gain){
                    // Offset 2 places the second gain at byte 4. Multiply
                    // the maximal finite input by two, then stall group 2.
                    if(gain_lines==1)t.m_axi_rdata=0x3f8040003f803f80ULL;
                    if(gain_lines==(test.stall==GainLow?3u:4u))delay=32;
                }else if(gain_lines==16){
                    if(test.status==0x303)t.m_axi_rresp=3;
                    else t.m_axi_rdata=0x3f803f803f807fc0ULL;
                }
                t.m_axi_rvalid=delay==0;
            }else if(read && list){
                if(bad_norm)throw std::runtime_error("read list with invalid denominator");
                if(address!=0x30000+8*descriptors || lines!=16*descriptors)
                    throw std::runtime_error("unexpected value descriptor");
                t.m_axi_rdata=0x3f80000000020000ULL+128*descriptors;
                descriptors++;
                t.m_axi_rvalid=1;
            }else if(read && operand){
                if(address!=0x20000+8*lines || lines>=16*slots || (values && lines>=16*descriptors))
                    throw std::runtime_error("unexpected operand line");
                lines++;
                t.m_axi_rdata=0x400000003f800000ULL;
                if(test.stall==DotLine || test.stall==InputLine){
                    if(lines==1)t.m_axi_rdata=0x7f7f00003f800000ULL;
                    else if(lines==2)delay=32;
                    else throw std::runtime_error("extra line after multiply overflow");
                }else if(test.stall==ValueLine){
                    if(lines==1 || lines==17)t.m_axi_rdata=0x7f7f00003f800000ULL;
                    if(lines==18)delay=32;
                }else if(stalled_gain){
                    if(lines==1)t.m_axi_rdata=0x7f7f00003f800000ULL;
                }else if(!rms && lines==16 && test.status==0x303){
                    t.m_axi_rresp=3;
                }else if(late_overflow){
                    if(lines==16)t.m_axi_rdata=0x7b0000003f800000ULL;
                    if(lines==32)t.m_axi_rdata=0x7f7f00003f800000ULL;
                }else if(!rms && lines==16 && test.status==0x123)t.m_axi_rdata|=1ULL<<32;
                t.m_axi_rvalid=delay==0;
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
        const unsigned expected_gains=missing_factor || test.stall==InputLine ? 0 :
            stalled_gain ? (test.stall==GainLow && test.status==0x303 ? 3 : 4) :
            test.status==0x301 ? 14 : 16;
        if(rms && (lines!=(missing_factor?0u:test.stall==InputLine?2u:16u) ||
                   gain_lines!=expected_gains))
            throw std::runtime_error("RMS traffic before halt");
        if((dot || (values && !bad_norm)) &&
           lines!=(test.stall==DotLine?2u:test.stall==ValueLine?18u:16*slots))
            throw std::runtime_error("incomplete operand traffic");
        if(quiet!=256 || delay || t.m_axi_rvalid)throw std::runtime_error("halt or drain timeout");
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
                  <<", progress 0x"<<t.progress<<", delayed read "<<test.stall<<")";
            throw std::runtime_error(detail.str());
        }
    }
    t.final();
    std::cout<<"PASS halt: "<<cases.size()<<" cases, MMIO access, dense and MoE rejection, "
             <<"stop(0), restart, 256 quiet cycles each\n";
    return 0;
}
