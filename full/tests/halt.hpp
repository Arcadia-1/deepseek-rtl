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
#ifdef DS_PREFILL_TEST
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
            if(read && t.m_axi_arprot!=(address==0 ? 0 : 4))
                throw std::runtime_error("instruction or data read hint");
            tick();
            if(consumed)t.m_axi_rvalid=t.m_axi_rresp=0;
            if(read && test.status==0x303 && address==0){
                t.m_axi_rresp=3;t.m_axi_rvalid=1;
            }else if(read){
                if(address<0x10000 || address>=0x10000+sizeof code || (address&7))
                    throw std::runtime_error("unexpected fetch");
                unsigned k=(address-0x10000)/4;
                t.m_axi_rdata=code[k] | (uint64_t(code[k+1])<<32);
                t.m_axi_rvalid=1;
            }
        }
        if(quiet!=256 || t.m_axi_rvalid)throw std::runtime_error("halt or drain timeout");
        t.fault_clear=1;tick();t.fault_clear=0;tick();
        if(t.halted || t.fault_irq || t.status || !t.cfg_ready || t.progress)
            throw std::runtime_error("soft clear failed");
    }
    t.final();
    std::cout<<"PASS halt: dense and MoE rejection, idle push/DMA, stop(0), restart, 256 quiet cycles each\n";
    return 0;
}
