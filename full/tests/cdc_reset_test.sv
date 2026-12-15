// The reset signal is shared with both AXI endpoints. A hard reset
// discards their transactions together. Soft recovery must instead drain.
module cdc_reset_test #(parameter integer AddrBits = 3);
    localparam integer Depth = 1 << AddrBits;
    logic core_clk = 0, mem_clk = 0, run_mem = 1, hard_rst_n = 1;
    wire core_rst_n, mem_rst_n;
    always #5 core_clk = !core_clk;
    always #3 if (run_mem) mem_clk = !mem_clk;

    logic ar_valid = 0, ar_ready = 0, r_valid = 0, r_ready = 0;
    logic [39:0] address;
    logic [7:0] length;
    logic [255:0] data;
    logic last;
    wire core_ready, core_valid, mem_ready, mem_valid;
    wire [39:0] mem_address;
    wire [7:0] mem_length;
    wire [2:0] size;
    wire [1:0] burst, resp;
    wire [255:0] core_data;
    wire core_last;
    ds_axi_cdc #(.AddrBits(AddrBits)) dut (
        .hard_rst_n(hard_rst_n), .core_clk(core_clk), .mem_clk(mem_clk),
        .core_rst_n(core_rst_n), .mem_rst_n(mem_rst_n),
        .s_axi_arvalid(ar_valid), .s_axi_arready(core_ready),
        .s_axi_araddr(address), .s_axi_arlen(length),
        .s_axi_arsize(3'd5), .s_axi_arburst(2'd1),
        .s_axi_rvalid(core_valid), .s_axi_rready(r_ready),
        .s_axi_rdata(core_data), .s_axi_rlast(core_last), .s_axi_rresp(resp),
        .m_axi_arvalid(mem_valid), .m_axi_arready(ar_ready),
        .m_axi_araddr(mem_address), .m_axi_arlen(mem_length),
        .m_axi_arsize(size), .m_axi_arburst(burst),
        .m_axi_rvalid(r_valid), .m_axi_rready(mem_ready),
        .m_axi_rdata(data), .m_axi_rlast(last), .m_axi_rresp(2'b00)
    );

    task automatic quiet;
        begin
            if ({core_rst_n,mem_rst_n,core_ready,core_valid,mem_ready,mem_valid} !== 6'd0)
                $fatal(1,"link live under hard reset");
        end
    endtask
    task automatic request(input logic [39:0] addr, input logic [7:0] len);
        begin
            @(negedge core_clk);
            ar_valid = 1;
            address = addr;
            length = len;
            do @(posedge core_clk); while (core_ready !== 1);
            @(negedge core_clk);
            ar_valid = 0;
        end
    endtask
    task automatic receive(input logic [39:0] addr, input logic [7:0] len);
        begin
            @(negedge mem_clk);
            ar_ready = 1;
            do @(posedge mem_clk); while (mem_valid !== 1);
            if ({mem_address,mem_length,size,burst} !== {addr,len,3'd5,2'd1})
                $fatal(1,"lost or replayed request");
            @(negedge mem_clk);
            ar_ready = 0;
        end
    endtask
    task automatic respond(input logic [255:0] payload, input logic eob);
        begin
            @(negedge mem_clk);
            r_valid = 1;
            data = payload;
            last = eob;
            do @(posedge mem_clk); while (mem_ready !== 1);
            @(negedge mem_clk);
            r_valid = 0;
        end
    endtask

    initial begin
        #30000 $fatal(1,"CDC reset timeout");
    end
    initial begin
        #1 hard_rst_n = 0;
        #2 quiet();
        repeat (4) @(negedge core_clk);
        #1 hard_rst_n = 1;
        wait(core_rst_n && mem_rst_n);
        request(40'h12_0000_0000,Depth-1);
        receive(40'h12_0000_0000,Depth-1);
        for (integer i=0; i<Depth; i=i+1) respond({8{i[31:0]}},i==Depth-1);
        for (integer i=0; i<Depth; i=i+1) request(40'h34_0000_0000+i*32,0);
        repeat (8) @(negedge mem_clk);
        if ({core_ready,mem_ready,core_valid,mem_valid} !== 4'b0011)
            $fatal(1,"both FIFOs must be full with stalled outputs");

        // No memory clock edges occur between assertion and local release
        // on the core side. The stalled offers must disappear immediately.
        run_mem = 0;
        #1 hard_rst_n = 0;
        #1 quiet();
        repeat (3) @(negedge core_clk);
        #1 hard_rst_n = 1;
        @(posedge core_clk); #1 quiet();
        @(posedge core_clk); #1;
        if ({core_rst_n,mem_rst_n,core_ready,core_valid,mem_ready,mem_valid} !== 6'b100000)
            $fatal(1,"wrong reset release order");
        request(40'hfa_9876_5000,0);
        if (mem_ready || mem_valid || core_valid) $fatal(1,"stopped peer produced traffic");
        run_mem = 1;
        @(posedge mem_clk); #1;
        if (mem_rst_n || mem_ready || mem_valid) $fatal(1,"early memory release");
        receive(40'hfa_9876_5000,0);
        respond({8{32'h55aa_1214}},1);
        @(negedge core_clk);
        r_ready = 1;
        do @(posedge core_clk); while (core_valid !== 1);
        if ({core_data,resp,core_last} !== {{8{32'h55aa_1214}},2'b00,1'b1})
            $fatal(1,"stale return data after hard reset");
        repeat (16) begin
            @(posedge core_clk);
            if (core_valid || mem_valid) $fatal(1,"extra post-reset traffic");
        end
        $display("PASS coordinated CDC reset, full queues, stopped memory clock, depth=%0d",Depth);
        $finish;
    end
endmodule
