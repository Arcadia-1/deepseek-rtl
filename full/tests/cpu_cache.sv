// Verify a real synchronous lookup, aliases including high bank bits, stalled
// write-through stores, partial-store invalidation, and reset after a hot line.
module cpu_cache_test;
    reg clk=0,rst_n=0,look_read=0,look_store=0,cpu_valid=0,ram_ready=0;
    reg [11:0] look_index=0;
    reg [34:2] physical_word=0;
    reg [3:0] strb=0;
    reg [31:0] wdata=0,ram_rdata=0;
    wire cpu_ready,ram_valid;
    wire [31:0] cpu_data;
    logic invalidate=0;
    logic [11:0] invalidate_index=0;
    ds_cpu_cache dut(.*);
    always #5 clk=~clk;
    task tick;
        @(negedge clk);
    endtask
    task cold;
        begin
            rst_n=0; tick(); rst_n=1; cpu_valid=1;
            repeat(4096) begin
                #1; if(cpu_ready || ram_valid)$fatal(1,"invalidating");
                tick();
            end
            if(!ram_valid || cpu_ready)$fatal(1,"startup miss");
            ram_ready=1; tick(); ram_ready=0; tick(); cpu_valid=0;
        end
    endtask
    task access_word(input [34:0] addr,input [3:0] mask,input [31:0] data,
                     input hit,input [11:0] index);
        begin
            look_read=!mask; look_index=index; tick(); look_read=0;
            cpu_valid=1; physical_word=addr[34:2]; strb=mask; wdata=data;
            ram_rdata=~data; #1;
            if(hit) begin
                if(cpu_ready!==1 || ram_valid!==0 || cpu_data!==data)$fatal(1,"cache hit");
            end else begin
                repeat(3) begin
                    if(ram_valid!==1 || cpu_ready!==0)$fatal(1,"miss stalled");
                    tick();
                end
                ram_ready=1; ram_rdata=data; #1;
                if(cpu_ready)$fatal(1,"combinational ack");
                tick(); ram_ready=0; ram_rdata=~data; #1;
                if(ram_valid || !cpu_ready || cpu_data!==data)$fatal(1,"response");
            end
            tick(); cpu_valid=0; ram_ready=0; strb=0;
        end
    endtask
    initial begin
        cold();
        access_word('h10004,0,32'h11223344,0,1);
        access_word('h10004,0,32'h11223344,1,1);
        access_word('h10004,15,32'hdeadbeef,0,1);
        access_word('h10004,0,32'hdeadbeef,1,1);
        access_word('h10004,4,32'h000c0000,0,1);
        access_word('h10004,0,32'hde0cbeef,0,1);
        access_word('h10004,0,32'hde0cbeef,1,1);
        access_word('h400010004,0,5,0,1);
        access_word('h400010004,0,5,1,1);
        access_word('h10004,0,32'hde0cbeef,0,1);
        access_word('h10008,0,24,0,1);
        access_word('h10004,0,32'hde0cbeef,0,2);
        physical_word=0; cold();
        access_word('h10004,0,32'h22,0,1);
        $display("PASS CPU cache hits, cold/warm reset, 35-bit aliases, wrong look-ahead, write-through, partial stores");
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
