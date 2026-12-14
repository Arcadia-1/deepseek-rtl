module store_test;
    logic clk=0, rst_n=0, active=0, valid=0, ram_ready=0;
    logic [34:0] addr;
    logic [31:0] wdata;
    logic [3:0] strb;
    wire ready, empty, ram_valid;
    wire [34:0] ram_addr;
    wire [31:0] ram_wdata;
    wire [3:0] ram_strb;
    ds_store_queue dut(.*);
    always #5 clk=~clk;
    task automatic tick;
        @(negedge clk);
    endtask
    task automatic present(input integer i);
        begin
            addr=35'h400000000+4*i;
            wdata=32'habcdef00+i;
            strb=i==8 ? 4'b0100 : 4'b1111;
            valid=1;
        end
    endtask
    task automatic expect_head(input integer i);
        begin
            #1;
            if(empty || !ram_valid || ram_addr!==35'h400000000+4*i ||
               ram_wdata!==32'habcdef00+i || ram_strb!==(i==8 ? 4'b0100 : 4'b1111))
                $fatal(1,"lost or reordered write %0d",i);
        end
    endtask
    initial begin
        tick(); rst_n=1; active=1;
        for(integer i=0;i<8;i=i+1) begin
            present(i); #1;
            if(!ready) $fatal(1,"prematurely full");
            tick();
        end
        present(8);
        repeat (64) begin
            expect_head(0);
            if(ready) $fatal(1,"overflow");
            tick();
        end
        ram_ready=1; expect_head(0);
        if(!ready) $fatal(1,"could not replace retiring head");
        tick();
        // Cache miss to the youngest partially updated word.
        strb=0;
        for(integer i=1;i<=8;i=i+1) begin
            expect_head(i);
            if(ready) $fatal(1,"a write completion acknowledged a read");
            tick();
        end
        ram_ready=0; #1;
        if(!empty || !ram_valid || ram_strb || ram_addr!==addr || ready)
            $fatal(1,"read did not wait for actual data");
        ram_ready=1; #1; if(!ready) $fatal(1,"read acknowledgement missing");
        tick();
        ram_ready=0; present(0); tick();
        active=0; #1;
        if(ram_valid || ready) $fatal(1,"issued after stop");
        rst_n=0; tick(); rst_n=1; active=1; valid=0; #1;
        if(!empty || ram_valid) $fatal(1,"replay after reset");
        $display("PASS posted stores, full replacement, RAW fence, backpressure and restart");
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
