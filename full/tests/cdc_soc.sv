// Exercise the two-clock integration top through external pins. Issue a
// real RV32 dense projection, interrupt it with DECERR and hold its tail.
module cdc_soc_test;
    logic core_clk = 0, mem_clk = 0, hard_rst_n = 0;
    logic slow_mem = 0;
    always #5 core_clk = !core_clk;
    // Select between literal, strictly positive delays. The selection
    // changes only during coordinated hard reset.
    always begin
        if (slow_mem) #7 mem_clk = !mem_clk;
        else #3 mem_clk = !mem_clk;
    end
    wire core_rst_n, mem_rst_n;
    logic cfg_valid = 0, cfg_run = 0, fault_clear = 0, token_ready = 0;
    logic [7:0] cfg_data;
    wire cfg_ready, halted, fault_irq, trap, token_valid;
    wire [31:0] status, token_id;
    wire [39:0] pc, addr;
    wire [2:0] prot, size;
    wire [7:0] len;
    wire [1:0] burst;
    wire fetch, consumed, aw, w, arvalid, rready;
    logic response = 0, arready = 0, rvalid = 0, last = 0;
    logic [63:0] instruction;
    logic [255:0] data;
    logic [1:0] resp;
    localparam logic [39:0] Base = 40'h31_0000_0000;

    ds_soc_burst_cdc top (
        .core_clk(core_clk), .mem_clk(mem_clk), .hard_rst_n(hard_rst_n),
        .core_rst_n(core_rst_n), .mem_rst_n(mem_rst_n),
        .cfg_valid(cfg_valid), .cfg_run(cfg_run), .cfg_data(cfg_data),
        .cfg_ready(cfg_ready), .fault_clear(fault_clear),
        .halted(halted), .status(status), .trap(trap), .fault_irq(fault_irq),
        .token_valid(token_valid), .token_ready(token_ready), .token_id(token_id),
        .m_axi_awvalid(aw), .m_axi_awready(1'b1),
        .m_axi_wvalid(w), .m_axi_wready(1'b1), .m_axi_bvalid(1'b0), .m_axi_bresp(2'd0),
        .m_axi_araddr(pc), .m_axi_arvalid(fetch), .m_axi_arprot(prot),
        .m_axi_arready(!response), .m_axi_rready(consumed),
        .m_axi_rvalid(response), .m_axi_rdata(instruction), .m_axi_rresp(2'd0),
        .w_axi_araddr(addr), .w_axi_arvalid(arvalid), .w_axi_arready(arready),
        .w_axi_arlen(len), .w_axi_arsize(size), .w_axi_arburst(burst),
        .w_axi_rdata(data), .w_axi_rlast(last), .w_axi_rresp(resp),
        .w_axi_rvalid(rvalid), .w_axi_rready(rready)
    );

    logic [31:0] code[0:63];
    function automatic [31:0] store(input logic [4:0] rs, input logic [5:0] port);
        return {4'd0,port[5:3],rs,5'd1,3'b010,port[2:0],2'b0,7'h23};
    endfunction
    initial begin
        for (integer i=0; i<64; i=i+1) code[i] = 32'h00000013;
        code[0] = 32'h400000b7; // x1 = MMIO
        code[1] = 32'h10000193; // x3 = slot 1 high half
        code[2] = store(0,16);
        code[3] = store(3,17);
        code[4] = 32'h02000193; // K = 32
        code[5] = store(3,6);
        code[6] = 32'h010001b7; // BF16, one row
        code[7] = 32'h00118193;
        code[8] = store(3,7);
        code[9] = 32'h000042b7; // x5 = BF16 2.0
        for (integer i=10; i<42; i=i+1) code[i] = store(5,4);
        code[42] = store(0,5);
        code[43] = 32'h0200a183; // lw x3,32(x1)
        code[44] = store(3,1);
        code[45] = store(0,2);
        code[46] = 32'h0000006f;
    end

    always @(posedge core_clk) begin
        if (!core_rst_n) response <= 0;
        else begin
            if (trap || aw || w) $fatal(1,"unexpected trap or CPU write");
            if (response && consumed) response <= 0;
            if (fetch && !response) begin
                if (pc[39:8]!=32'h100 || pc[2:0]!=0 || prot!=4)
                    $fatal(1,"unexpected instruction read");
                instruction <= {code[{pc[7:3],1'b1}],code[{pc[7:3],1'b0}]};
                response <= 1;
            end
        end
    end

    task automatic start_row;
        logic [87:0] record;
        begin
            record = {8'd1,Base,40'd64};
            for (integer i=10; i>=0; i=i-1) begin
                @(negedge core_clk);
                if (!cfg_ready || fault_irq || halted) $fatal(1,"config unavailable");
                cfg_valid = 1;
                cfg_data = record[8*i+:8];
            end
            @(negedge core_clk);
            cfg_valid = 0;
            cfg_run = 1;
            @(negedge core_clk);
            cfg_run = 0;
            do @(negedge mem_clk); while (!arvalid);
            repeat (4) begin
                if (!arvalid || {addr,len,size,burst} !== {Base,8'd1,3'd5,2'd1})
                    $fatal(1,"bad or unstable dense AR");
                @(negedge mem_clk);
            end
            arready = 1;
            @(negedge mem_clk);
            arready = 0;
        end
    endtask
    task automatic beat(input logic [15:0] weight,input logic fail,input logic eob);
        begin
            @(negedge mem_clk);
            data = {16{weight}};
            last = eob;
            resp = fail ? 2'b11 : 2'b00;
            rvalid = 1;
            do @(posedge mem_clk); while (!rready);
            @(negedge mem_clk);
            rvalid = 0;
        end
    endtask
    task automatic recover;
        begin
            start_row();
            beat(16'h4000,1,0);
            do @(negedge core_clk); while (!halted);
            fault_clear = 1;
            repeat (12) begin
                @(negedge core_clk);
                if (!halted || !fault_irq || status!=32'h307 || cfg_ready || token_valid)
                    $fatal(1,"early clear or lost fault before RLAST");
            end
            beat(16'h4000,0,1);
            do @(negedge core_clk); while (!cfg_ready);
            fault_clear = 0;
            if (halted || fault_irq || status!=0 || token_valid) $fatal(1,"bad drain");
            start_row();
            beat(16'h3f80,0,0);
            beat(16'h3f80,0,1);
            do @(negedge core_clk); while (!token_valid);
            repeat (5) begin
                if (!token_valid || token_id!=32'h42800000 || halted || fault_irq)
                    $fatal(1,"wrong or unstable result after recovery");
                @(negedge core_clk);
            end
            token_ready = 1;
            @(negedge core_clk);
            token_ready = 0;
            do @(negedge core_clk); while (!halted);
            if (status!=0 || fault_irq || token_valid || arvalid) $fatal(1,"bad clean halt");
        end
    endtask
    initial begin
        #3000000 $fatal(1,"two-clock SoC timeout");
    end
    initial begin
        time previous_edge;
        for (integer i=0; i<2; i=i+1) begin
            hard_rst_n = 0;
            slow_mem = i==1;
            repeat (8) @(negedge core_clk);
            #1 hard_rst_n = 1;
            wait(core_rst_n && mem_rst_n);
            @(posedge mem_clk);
            previous_edge = $time;
            repeat (2) begin
                @(mem_clk);
                if ($time-previous_edge != (i==0 ? 64'd3 : 64'd7))
                    $fatal(1,"unexpected memory clock half-period");
                previous_edge = $time;
            end
            recover();
            $display("PASS CDC recovery core_period=10 mem_period=%0d",i==0 ? 6 : 14);
        end
        $display("PASS two-clock SoC dense DECERR, delayed drain, restart and exact 64.0");
        $finish;
    end
endmodule
