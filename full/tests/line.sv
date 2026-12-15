// An upper-word miss must fill the lower word as well, and vice versa.
module line_test;
    logic clk=0, rst_n=0, look_read=0, look_store=0, cpu_valid=0, ram_ready=0;
    logic [11:0] look_index=0;
    logic [34:2] physical_word=0;
    logic [3:0] strb=0;
    logic [31:0] wdata=0;
    logic [63:0] ram_rdata;
    wire cpu_ready, ram_valid;
    wire [31:0] cpu_data;
    logic invalidate=0;
    logic [11:0] invalidate_index=0;
    logic skip_probe=0, wrong_row=0, invalidate_probe=0;
    ds_cpu_cache #(.Line64(1'b1)) dut(.*);
    always #5 clk=~clk;
    task automatic tick;
        @(negedge clk);
    endtask
    task automatic visit(input [34:0] addr, input [3:0] wr, input [63:0] line, input hit);
        logic [31:0] want;
        begin
            want = addr[2] ? line[63:32] : line[31:0];
            look_read = !wr;
            look_store = |wr && !skip_probe;
            look_index = addr[13:2] ^ (wrong_row ? 12'd2 : 12'd0);
            invalidate = invalidate_probe;
            invalidate_index = addr[13:2];
            tick();
            look_read = 0;
            look_store = 0;
            invalidate = 0;
            cpu_valid = 1;
            physical_word = addr[34:2];
            ram_rdata = line;
            wdata = want;
            strb = wr;
            #1;
            if (ram_valid!==!hit || cpu_ready!==hit) $fatal(1,"hit/miss %h",addr);
            if (!hit) begin
                // A different speculative lookup must not displace the
                // store's synchronous result while the queue is full.
                look_read = |wr;
                look_index = addr[13:2]^12'd2;
                repeat (3) begin
                    tick();
                    if (!ram_valid || cpu_ready) $fatal(1,"lost stalled request");
                end
                look_read = 0;
                ram_ready = 1; tick(); ram_ready = 0;
                ram_rdata = ~line;
            end
            #1;
            if (!cpu_ready || ram_valid || (!wr && cpu_data!==want))
                $fatal(1,"wrong returned word %h",addr);
            tick();
            cpu_valid = 0;
        end
    endtask
    initial begin
        tick(); rst_n=1;
        repeat (2048) tick();
        visit('h10004,0,64'h1020304050607080,0);
        visit('h10000,0,64'h1020304050607080,1);
        visit('h10008,0,64'habcde12376543210,0);
        visit('h1000c,0,64'habcde12376543210,1);
        invalidate=1; invalidate_index=1; tick(); invalidate=0;
        visit('h10000,0,64'h1020304050607080,0);
        visit('h10004,15,64'hdeadc0de00000000,0);
        visit('h10004,0,64'hdeadc0de00000000,1);
        visit('h10000,0,64'hdeadc0de50607080,1);
        visit('h10000,1,64'h0000000000000011,0);
        visit('h10004,0,64'hdeadc0de50607011,1);
        visit('h10000,0,64'hdeadc0de50607011,1);
        visit('h10004,12,64'hbeef000000000000,0);
        visit('h10004,0,64'hbeefc0de50607011,1);
        visit('h10000,0,64'hbeefc0de50607011,1);
        // Two cold stores to different halves must both remain visible.
        visit('h10100,15,64'h00000000cafef00d,0);
        visit('h10104,15,64'h583a6fc600000000,0);
        visit('h10100,0,64'h583a6fc6cafef00d,1);
        visit('h10104,0,64'h583a6fc6cafef00d,1);
        // A high-bank alias cannot donate either a peer or partial bytes.
        visit('h400010100,15,64'h00000000beef4080,0);
        visit('h400010104,2,64'h0000730000000000,0);
        visit('h400010100,0,64'h12347378beef4080,1);
        visit('h400010104,0,64'h12347378beef4080,0);
        visit('h10100,0,64'h583a6fc6cafef00d,0);
        wrong_row=1;
        visit('h10104,15,64'h1122334400000000,0);
        wrong_row=0;
        visit('h10100,0,64'h11223344cafef00d,0);
        skip_probe=1;
        visit('h10100,1,64'h0000000000000022,0);
        skip_probe=0;
        visit('h10104,0,64'h11223344cafef022,0);
        // A DMA invalidation concurrent with look-ahead wins. The next
        // partial CPU store must miss and refill the DMA-modified bytes.
        invalidate_probe=1;
        visit('h10100,1,64'h0000000000000007,0);
        invalidate_probe=0;
        visit('h10100,0,64'hd15ca4d000ffee07,0);
        visit('h10104,0,64'hd15ca4d000ffee07,1);
        visit('h400010000,0,64'h1,0);
        visit('h10000,0,64'hbeefc0de50607011,0);
        rst_n=0; tick(); rst_n=1; repeat (2048) tick();
        visit('h10000,0,64'h1122334455667788,0);
        $display("PASS aligned 8-byte fills, both offsets, aliases, stalled store merge, partial bytes, invalidation and restart");
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
