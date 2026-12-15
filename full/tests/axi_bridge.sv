// Directed AXI handshakes, including independent AW/W stalls and split reads.
`timescale 1ns/1ps
module axi_bridge_test;
    localparam [39:0] BASE=40'h0800000000, END48=40'h7ed00f6df0;
    reg clk=0, rst_n=0, ram_valid=0, ram_instr=0, weight_valid=0;
    always #5 clk=~clk;
    reg [34:0] ram_addr;
    reg [31:0] ram_wdata;
    reg [3:0] ram_strb;
    reg [47:0] weight_addr;
    reg [3:0] weight_bytes=8;
    wire ram_ready, weight_ready;
    wire [63:0] ram_rdata;
    wire [63:0] weight_data;
    wire [2:0] fault;
    wire [39:0] m_axi_awaddr,m_axi_araddr;
    wire [2:0] m_axi_awprot,m_axi_arprot;
    wire m_axi_awvalid,m_axi_wvalid,m_axi_bready,m_axi_arvalid,m_axi_rready;
    wire [63:0] m_axi_wdata;
    wire [7:0] m_axi_wstrb;
    reg m_axi_awready=0,m_axi_wready=0,m_axi_bvalid=0,m_axi_arready=0,m_axi_rvalid=0;
    reg [1:0] m_axi_bresp=0,m_axi_rresp=0;
    reg [63:0] m_axi_rdata;
    logic clear=0, cfg_valid=0, cfg_run=0, stop_issue=0;
    logic [7:0] cfg_data=0;
    wire quiescent, mapped, running, cfg_error, cfg_ready;
    wire [39:0] base, length;
    logic [7:0] stream_slot=0;
    wire stream_mapped;
    wire [39:0] stream_base, stream_length;
    ds_weight_map table_dut(.slot(weight_addr[47:40]),.*);
    ds_axi_bridge dut(.*);
    task program_entry(input [87:0] entry);
        integer j;
        begin
            for(j=10;j>=0;j=j-1) begin
                if(cfg_ready!==1 || running!==0 || cfg_error!==0)$fatal(1,"early config rejection");
                cfg_valid=1; cfg_data=entry[8*j+:8]; tick();
            end
            cfg_valid=0;
        end
    endtask
    task clear_table;
        begin
            clear=1; tick(); clear=0;
            if(!cfg_ready || cfg_error || running || mapped || stream_mapped)
                $fatal(1,"map clear failed");
        end
    endtask
    task reject_pair(input [39:0] lo, input [39:0] bytes, input [39:0] next_base);
        begin
            program_entry({8'd63,lo,bytes});
            program_entry({8'd1,next_base,40'd32});
            repeat(4) begin
                if(cfg_error!==1 || cfg_ready!==0 || running!==0 || mapped || stream_mapped)
                    $fatal(1,"accepted invalid interval %h + %h then %h",lo,bytes,next_base);
                cfg_run=1; tick(); cfg_run=0;
            end
            clear_table();
        end
    endtask
    task tick;
        @(negedge clk);
    endtask
    task reset_bus;
        begin
            ram_valid=0; weight_valid=0; rst_n=0; tick(); tick();
            rst_n=1; tick();
            program_entry({8'd1,BASE,40'd8192});
            program_entry({8'd48,END48-40'd101537926640,40'd101537926640});
            cfg_run=1;tick();cfg_run=0;
            if(!running || cfg_error || cfg_ready)$fatal(1,"cfg");
            if(fault!==0 || m_axi_arvalid || m_axi_awvalid || m_axi_wvalid)$fatal(1,"reset");
        end
    endtask
    task read_beat(input [39:0] addr,input [63:0] data,input [1:0] resp);
        begin
            if(!m_axi_arvalid) tick();
            repeat(3) begin
                if(!m_axi_arvalid || m_axi_araddr!==addr || m_axi_arprot!==0)$fatal(1,"AR %h expected %h",m_axi_araddr,addr);
                tick();
            end
            m_axi_arready=1; tick(); m_axi_arready=0;
            repeat(2) begin
                if(!m_axi_rready || m_axi_arvalid)$fatal(1,"RX");
                tick();
            end
            m_axi_rdata=data; m_axi_rresp=resp; m_axi_rvalid=1;
            tick(); m_axi_rvalid=0;
        end
    endtask
    task store(input [34:0] addr,input [3:0] mask,input integer data_first,input [1:0] resp);
        begin
            ram_valid=1; ram_addr=addr; ram_strb=mask; ram_wdata=32'h12345678; tick();
            if(!m_axi_awvalid || !m_axi_wvalid || m_axi_awprot!==0)$fatal(1,"AW/W");
            m_axi_awready=!data_first; m_axi_wready=data_first[0]; tick();
            repeat(3) begin
                if(m_axi_awvalid!==data_first[0] || m_axi_wvalid!==!data_first ||
                   m_axi_wdata!==64'h1234567812345678 || m_axi_wstrb!==(addr[2]?{mask,4'b0}:{4'b0,mask}) ||
                   m_axi_awaddr!=={5'b0,addr[34:3],3'b0} || ram_ready)$fatal(1,"stall");
                tick();
            end
            m_axi_awready=1; m_axi_wready=1; tick();
            m_axi_awready=0; m_axi_wready=0;
            if(!m_axi_bready || ram_ready)$fatal(1,"premature completion");
            m_axi_bresp=resp; m_axi_bvalid=1; tick(); m_axi_bvalid=0;
            if(resp==0 && !ram_ready)$fatal(1,"B");
            if(resp!=0 && (ram_ready || fault!==4))$fatal(1,"BRESP");
            ram_valid=0; tick();
        end
    endtask
    integer i;
    initial begin
        reset_bus();
        weight_addr={8'd1,40'd0}; stream_slot=48; tick();
        if(!mapped || base!==BASE || length!==8192 || !stream_mapped ||
           stream_base!==END48-40'd101537926640 || stream_length!==40'd101537926640)
            $fatal(1,"concurrent shard lookups");
        weight_addr={8'd48,40'd0}; stream_slot=1; tick();
        if(!mapped || base!==END48-40'd101537926640 || length!==40'd101537926640 ||
           !stream_mapped || stream_base!==BASE || stream_length!==8192)
            $fatal(1,"swapped shard lookups");
        weight_addr={8'd65,40'd0}; stream_slot=1; tick();
        if(mapped || !stream_mapped || stream_base!==BASE)$fatal(1,"invalid Lite slot");
        weight_addr={8'd1,40'd0}; stream_slot=65; tick();
        if(!mapped || stream_mapped || base!==BASE)$fatal(1,"invalid burst slot");
        $display("PASS concurrent independent shard lookups");
        // The instruction hint belongs to the sampled request. Changing
        // the current CPU hint cannot change an offered address.
        ram_valid=1; ram_addr='h10004; ram_instr=1; ram_strb=0; tick();
        ram_instr=0;
        repeat(4) begin
            if(!m_axi_arvalid || m_axi_arprot!==4 || m_axi_araddr!=='h10000)
                $fatal(1,"instruction AR protection changed");
            tick();
        end
        m_axi_arready=1; tick(); m_axi_arready=0;
        m_axi_rvalid=1; m_axi_rdata=64'hfeed1234; tick(); m_axi_rvalid=0;
        if(!ram_ready || ram_rdata!==64'hfeed1234)$fatal(1,"instruction refill");
        ram_valid=0; tick();
        // Stop before or on the first response of a split read. Keep
        // the already offered AR stable and never acknowledge half a word.
        for(i=0;i<2;i=i+1)begin
            weight_valid=1; weight_addr={8'd1,40'hffd}; tick(); tick();
            if(!m_axi_arvalid || m_axi_araddr!==BASE+'hff8)$fatal(1,"split AR");
            stop_issue=i==0; tick(); stop_issue=0;
            if(!m_axi_arvalid || m_axi_araddr!==BASE+'hff8)$fatal(1,"lost stalled AR");
            m_axi_arready=1; tick(); m_axi_arready=0;
            if(!m_axi_rready)$fatal(1,"missing drain");
            stop_issue=i==1; m_axi_rresp=0; m_axi_rvalid=1; tick();
            weight_valid=0; stop_issue=0; m_axi_rvalid=0;
            if(!quiescent || weight_ready || ram_ready || fault || m_axi_arvalid)
                $fatal(1,"truncated ACK or unwanted second AR");
            tick();
        end
        ram_valid=1; ram_addr=0; ram_strb=4'hf; ram_wdata=32'd71; tick();
        m_axi_awready=1; tick(); m_axi_awready=0;
        stop_issue=1; tick(); stop_issue=0;
        if(!m_axi_wvalid || m_axi_awvalid)$fatal(1,"write drain lost pending W");
        m_axi_wready=1; tick(); m_axi_wready=0;
        if(!m_axi_bready)$fatal(1,"missing B drain");
        m_axi_bvalid=1; tick(); m_axi_bvalid=0; ram_valid=0;
        if(!quiescent || ram_ready || weight_ready || fault)$fatal(1,"cancelled write ACK");
        $display("PASS stopped split reads and independently stalled write drain");
        reset_bus();
        for(i=0;i<8;i=i+1)begin
            ram_instr=1; weight_valid=1; weight_addr={8'd1,40'hff8}+i; tick(); ram_instr=0;
            read_beat(BASE+'hff8,64'h0706050403020100,0);
            if(i!=0)read_beat(BASE+'h1000,64'h0f0e0d0c0b0a0908,0);
            if(!weight_ready || weight_data!==64'(128'h0f0e0d0c0b0a09080706050403020100>>(8*i)))$fatal(1,"shift");
            weight_valid=0; tick();
        end
        // A scalar or narrow read at the end of a page needs no second transaction.
        weight_bytes=4; weight_valid=1; weight_addr={8'd1,40'hffc}; tick();
        read_beat(BASE+'hff8,64'h0807060504030201,0);
        if(!weight_ready || weight_data[31:0]!==32'h08070605)$fatal(1,"narrow read");
        weight_valid=0; weight_bytes=8; tick();
        // Both clients contending. RAM must win after a weight read.
        weight_bytes=1; weight_valid=1; weight_addr={8'd48,40'd101537926639};
        ram_valid=1; ram_addr=35'h400000004; ram_strb=0; tick();
        read_beat(40'h0400000000,64'hdecafbad12345678,0);
        if(!ram_ready || weight_ready || ram_rdata!==64'hdecafbad12345678)$fatal(1,"RAM arbitration");
        tick(); tick();
        read_beat(END48-8,64'hfa00000000000000,0);
        if(!weight_ready || ram_ready || weight_data!==64'hfa)$fatal(1,"EOF arbitration");
        weight_valid=0; ram_valid=0; tick();
        for(i=1;i<16;i=i+1)begin
            store(35'h1f08,i[3:0],i%2,0);
            store(35'h1f0c,i[3:0],1-i%2,0);
        end
        store(35'h1234,15,1,2);
        reset_bus(); ram_valid=1; ram_strb=0; ram_addr=0; tick();
        read_beat(0,0,3);
        if(fault!==3 || ram_ready)$fatal(1,"RRESP");
        reset_bus(); weight_valid=1; weight_addr={8'd48,40'd101537926640}; tick(); tick();
        if(fault!==1 || m_axi_arvalid)$fatal(1,"range");
        reset_bus(); weight_valid=1; weight_addr={8'd49,40'd0}; tick(); tick();
        if(fault!==1 || m_axi_arvalid)$fatal(1,"bad shard");
        reset_bus(); ram_valid=1; ram_addr=1; tick();
        if(fault!==2 || m_axi_arvalid)$fatal(1,"alignment");
        ram_valid=0; clear=1; tick(); clear=0;
        if(fault || !cfg_ready || !quiescent)$fatal(1,"soft clear");
        program_entry({8'd1,40'h2300000000,40'd16});
        cfg_run=1; tick(); cfg_run=0;
        weight_addr={8'd1,40'd8}; weight_bytes=8; weight_valid=1; tick();
        read_beat(40'h2300000008,64'd314,0);
        if(!weight_ready || weight_data!==314)$fatal(1,"relocation");
        weight_valid=0; tick();
        weight_addr={8'd1,40'd9}; weight_valid=1; tick(); tick();
        if(fault!==1 || m_axi_arvalid)$fatal(1,"partial overrun");
        weight_valid=0; clear=1; tick(); clear=0;
        program_entry({8'd1,40'hffffffffe0,40'd40});
        if(!cfg_error || running)$fatal(1,"overflow");
        clear=1; tick(); clear=0;
        program_entry({8'd1,BASE+40'd8,40'd16});
        if(!cfg_error || running)$fatal(1,"not burst aligned");
        clear=1; tick(); clear=0;
        program_entry({8'd1,40'd0,40'd16});
        if(!cfg_error || running)$fatal(1,"RAM alias");
        clear=1; tick(); clear=0;
        program_entry({8'd1,BASE,40'd16});
        program_entry({8'd1,BASE+40'd32,40'd16});
        if(!cfg_error || cfg_ready || running)$fatal(1,"duplicate slot");
        clear_table();
        reject_pair(BASE,40'd32,BASE);
        reject_pair(BASE,40'd40,BASE+40'd32);
        reject_pair(BASE,40'd128,BASE+40'd64);
        reject_pair(BASE+40'd64,40'd32,BASE);
        reject_pair(40'hffffffffe0,40'd32,BASE);
        // All slot numbers in reverse order. Back-to-back physical
        // ranges end exactly where the next one starts.
        for(i=0;i<63;i=i+1)
            program_entry({8'(63-i),BASE+40'(32*i),40'd32});
        cfg_run=1; tick(); cfg_run=0;
        if(cfg_error || !running || cfg_ready)$fatal(1,"63-slot map");
        for(i=0;i<63;i=i+1)begin
            weight_addr={8'(63-i),40'd0}; stream_slot=8'(i+1); tick();
            if(!mapped || !stream_mapped || base!==BASE+40'(32*i) ||
               stream_base!==BASE+40'(32*(62-i)) || length!==32 || stream_length!==32)
                $fatal(1,"slot moved with physical order");
        end
        clear_table();
        program_entry({8'd63,40'hffffffffc0,40'd32});
        program_entry({8'd1,40'hffffffffe0,40'd32});
        cfg_run=1; tick(); cfg_run=0;
        weight_addr={8'd1,40'd0}; stream_slot=63; tick();
        if(!running || !mapped || !stream_mapped || base!==40'hffffffffe0 ||
           stream_base!==40'hffffffffc0)$fatal(1,"exact top boundary");
        clear_table();
        $display("PASS ordered shard map, overlaps, reverse slots, both lookup ports and exclusive 2^40");
        program_entry({8'd1,BASE+40'd32,40'd16});
        cfg_run=1; tick(); cfg_run=0;
        if(cfg_error || !running)$fatal(1,"slot reuse after clear");
        weight_addr={8'd1,40'd0}; weight_valid=1; tick();
        read_beat(BASE+40'd32,64'd315,0);
        if(!weight_ready || weight_data!==315)$fatal(1,"stale mapping");
        $display("PASS mapping reload, duplicate slot, soft recovery, partial overrun, 40-bit overflow, RAM alias");
        $display("PASS AXI4-Lite offsets=8 page split EOF arbitration writes=30 AW/W stalls RRESP BRESP address faults reset");
        $finish;
    end
    initial #50000 $fatal(1,"timeout");
endmodule
