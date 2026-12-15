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
    struct Case { uint32_t instruction, status; };
    const Case cases[] = {
#ifdef DS_STACK_TEST
        {0x03ffe1b7,0},     // write a nonzero private word and stop
        {0x03ffe1b7,0},     // check the same address after soft clear
#endif
#ifdef DS_PREFILL_TEST
        {0x000301b7,0x303}, // DECERR on the final value line, no partial output
        {0x000301b7,0x123}, // poisoned value after restart, no writeback
        {0x000201b7,0x303}, // DECERR on the last dot line
        {0x000201b7,0x123}, // dirty final high word after soft clear
        {0x000201b7,0},     // same program, clean restart and exact result
        {0x0a00aa23,0x123}, // sw x0,180(x1)  zero-size ordered dot
        {0x0a008a23,0x123}, // sb x0,180(x1)  partial dot command
        {0x0a00a823,0x123}, // sw x0,176(x1)  zero-size residual transform
        {0x0a008223,0x123}, // sb x0,164(x1)  partial coefficient
        {0x0a00a023,0x121}, // sw x0,160(x1)  projection without descriptors
        {0x0a008023,0x121}, // sb x0,160(x1)  partial doorbell
#endif
        {0x00002183,0x303}, // lw x3,0(x0)   return DECERR after progress
        {0x0040a183,0},     // lw x3,4(x1)   read token port, stop with x3
        {0x0000aa23,0x120}, // sw x0,20(x1)  zero-size dense
        {0x0200a223,0x101}, // sw x0,36(x1)  zero-size MoE
        {0x0200a423,0x101}, // sw x0,40(x1)  push before command
        {0x0200a623,0x101}, // sw x0,44(x1)  gate DMA before command
        {0x0200aa23,0x101}, // sw x0,52(x1)  expert DMA before command
        {0x0000a423,0},     // sw x0,8(x1)   clean stop
        {0x0000aa23,0x120}
    };
    for(const auto &test : cases){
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
            test.instruction,
            test.instruction==0x0040a183 ? 0x0030a423u : 0x00202023u,0x0020a223,0x0000006f,0x00000013,0x00000013
        };
        const bool dot=test.instruction==0x000201b7;
        const bool values=test.instruction==0x000301b7;
        const uint32_t weighted[]={
            code[0],code[1],code[2],code[3],
            0x000301b7,0x0a30a423,   // list at 0x30000
            0x000401b7,0x0a30a623,   // destination at 0x40000
            0x000601b7,0x02018193,   // x3 = (1 << 18) | (1 << 17) | 32
            0x0a30a823,              // sw x3,176(x1)
            0x00202023,0x0020a223,0x0000006f
        };
        const uint32_t square[]={
            code[0],code[1],code[2],code[3],
            0x000201b7,              // lui x3,0x20
            0x0a30a423,0x0a30a623,   // sw x3,168(x1) and 172(x1)
            0x02000193,0x0a30aa23,   // li x3,32 and sw x3,180(x1)
            0x0b40a183,              // lw x3,180(x1)
            0x42a00237,0x0041c1b3,   // xor with bits(16 * (1^2 + 2^2))
            0x0030a423,              // stop with x3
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
        const auto *program=stack?restart:dot?square:values?weighted:code;
        unsigned extent=stack?sizeof restart:dot?sizeof square:values?sizeof weighted:sizeof code;
        bool descriptor=false;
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
            bool operand=(dot || values) && address>=0x20000 && address<0x20080;
            bool list=values && address==0x30000;
            if(read && t.m_axi_arprot!=((operand || list || address==0) ? 0 : 4))
                throw std::runtime_error("instruction or data read hint");
            tick();
            if(consumed)t.m_axi_rvalid=t.m_axi_rresp=0;
            if(read && list){
                if(descriptor || lines)throw std::runtime_error("repeated value descriptor");
                descriptor=true;
                t.m_axi_rdata=0x3f80000000020000ULL;
                t.m_axi_rvalid=1;
            }else if(read && operand){
                if(address!=0x20000+8*lines || lines>=16 || (values && !descriptor))
                    throw std::runtime_error("unexpected operand line");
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
        if((dot || values) && lines!=16)throw std::runtime_error("incomplete operand traffic");
        if(quiet!=256 || t.m_axi_rvalid)throw std::runtime_error("halt or drain timeout");
        t.fault_clear=1;tick();t.fault_clear=0;tick();
        if(t.halted || t.fault_irq || t.status || !t.cfg_ready || t.progress)
            throw std::runtime_error("soft clear failed");
    }
    t.final();
    std::cout<<"PASS halt: dense and MoE rejection, idle push/DMA, stop(0), restart, 256 quiet cycles each\n";
    return 0;
}
