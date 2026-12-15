// Exercise real 32-lane arithmetic on every slot. There is one external
// scale/weight responder regardless of the number of active slots.
module projection_test;
    logic clk=0, rst_n=0, active=1, configure=0, launch=0;
    logic [2:0] slot;
    logic [31:0] arg;
    logic [15:0] width_k;
    logic [17:0] nrows;
    logic [1:0] fmt=2;
    wire [47:0] weights=48'h100000, scales=48'h800000;
    wire busy, fault, ram_valid, push, start, consume;
    wire [34:0] ram_addr, stream_bytes;
    wire [31:0] ram_wdata, master_result;
    wire [3:0] ram_strb;
    wire [15:0] x;
    wire master_busy, master_valid, master_fault, master_request;
    wire [5:0] read_bytes;
    wire [47:0] address;
    logic [255:0] data;
    logic [63:0] ram_rdata;
    integer cycle=0, count, written, reads, payload, scale_reads;
    integer inject=0;
    // Stall the output path for longer than a short dot product.
    wire ram_ready = ram_valid && (ram_strb==0 ? cycle%5!=1 : cycle%19==0);
    wire ready = master_request && cycle%7>=2;
    ds_projection_dma dut(.*);
    ds_dense #(.Lanes(32)) leader(
        .clk(clk),.rst_n(rst_n),.push(push),.start(start),.x(x),.fmt(fmt),
        .weights(weights),.scales(scales),.nrows(nrows),.width_k(width_k),
        .busy(master_busy),.request(master_request),.address(address),
        .read_bytes(read_bytes),.stream_bytes(stream_bytes),.ready(ready),.data(data),
        .valid(master_valid),.consume(consume),.result(master_result),.fault(master_fault)
    );
    always #5 clk=~clk;
    function automatic [31:0] source(input integer t);
        source = 'h10000 + t*65536 + (t%2)*4;
    endfunction
    function automatic [31:0] dest(input integer t);
        dest = 'h90000 + t*4096 + (t%2)*4;
    endfunction
    function automatic [31:0] sample(input [34:0] a);
        integer t, j;
        begin
            t = a[19:16]-1;
            j = (a-source(t))/4;
            // Poison the unused word of an unaligned first or last pair.
            if (j<0 || j>=width_k) sample=32'h7fc0ffff;
            else if (inject==1 && t==1 && j==0) sample=32'h7fc00000;
            else if (inject==2 && t==1 && j==31) sample=32'h40000001;
            else if (j==0 && width_k==32)
                sample=(t%2==0 ? 32'h3f900000 : 32'h3fb00000)+(t<<23);
            // Exactly halfway between two E4M3 values, even rounds down.
            else if (j==1) sample=32'h3f880000+(t<<23);
            else sample=32'h3f800000+(t<<23);
        end
    endfunction
    function automatic [31:0] expected(input integer t, input integer row_id);
        integer lead, exponent;
        reg [31:0] eighths, magnitude;
        begin
            // Sum in eighths after the FP8 ties at sample 1 round to one.
            // At K=32 sample 0 adds 1/8 or 3/8, exercising both BF16 ties.
            // Normalize the actual sum, including all non-power-of-two K.
            eighths = 8*width_k;
            if (width_k==32) eighths = eighths + (t%2==0 ? 1 : 3);
            lead = $clog2(eighths+1)-1;
            exponent = 127 + lead-3 + t + (row_id>=32);
            magnitude = (exponent<<23) | ((eighths<<(23-lead)) & 32'h007fffff);
            expected = ((row_id%2)<<31) |
                       ((magnitude + 32'h7fff + magnitude[16]) & 32'hffff0000);
        end
    endfunction
    // Return a full, aligned line, even when the command starts at +4.
    always @* begin
        ram_rdata = {sample({ram_addr[34:3],3'b100}),sample({ram_addr[34:3],3'b000})};
        if (address>=scales)
            data = address>=scales+(width_k>>5) ? {32{8'd128}} : {32{8'd127}};
        else data = (payload/(width_k>>5))%2 ? {32{8'hb8}} : {32{8'h38}};
    end
    logic held=0;
    logic [34:0] held_addr;
    logic [31:0] held_data;
    logic [3:0] held_mask;
    always @(posedge clk) begin
        cycle<=cycle+1;
        // The responder and address scoreboard are relative to one
        // command. Keep the DUT live across changes in K and slot count.
        if (!rst_n || launch) begin
            written=0; reads=0; payload<=0; scale_reads=0; held=0;
        end else begin
            if (held && (!ram_valid || ram_addr!==held_addr || ram_strb!==held_mask ||
                         (|ram_strb && ram_wdata!==held_data))) $fatal(1,"RAM stall");
            held=ram_valid && !ram_ready;
            held_addr=ram_addr; held_mask=ram_strb; held_data=ram_wdata;
            if (ram_ready) begin
                if (!ram_strb) reads=reads+1;
                else begin
                    if (ram_strb!=15 || ram_addr!==dest(written%count)+4*(written/count) ||
                        ram_wdata!==expected(written%count,written/count))
                        $fatal(1,"write %d K=%d addr=%h data=%h",written,width_k,ram_addr,ram_wdata);
                    written=written+1;
                end
            end
            if (ready) begin
                if (address>=scales) begin
                    if (read_bytes!==(width_k[7:0]==0 ? 6'd8 : 6'd1) ||
                        address!==scales+scale_reads*read_bytes || stream_bytes!==0)
                        $fatal(1,"scale sequence");
                    scale_reads=scale_reads+1;
                end else begin
                    if (read_bytes!==32 || address!==weights+32*payload ||
                        stream_bytes!==nrows*width_k-32*payload) $fatal(1,"weight sequence");
                    payload<=payload+1;
                end
            end
        end
    end
    task automatic reset;
        begin
            rst_n=0; repeat(2) @(negedge clk); rst_n=1;
        end
    endtask
    task automatic issue(input integer n, input integer k, input integer rows, input integer bad);
        begin
            count=n; width_k=k; nrows=rows;
            for (integer i=0;i<n;i=i+1) begin
                configure=1; slot=i; arg=source(i);
                if (bad==1) arg=arg+1;
                if (bad==2) arg='h3fffffc;
                if (bad==10) arg='h3dfff84; // K=32, crosses stack by one word
                @(negedge clk);
                slot=i+4; arg=dest(bad==3 ? 0 : i);
                if (bad==4 && i==n-1) configure=0;
                // One-word overlap between the last two active outputs.
                if (bad==8 && i==3) arg=dest(2)+4;
                if (bad==9 && i==3) arg=dest(2)-4;
                if (bad==11) arg='h3dffffc; // two rows, final word in stack
                if (bad==12) arg='h3ffe000; // private stack window
                @(negedge clk);
            end
            configure=0; launch=1; arg=bad==5 ? 4 : n-1;
            @(negedge clk); launch=0;
            if (!busy) $fatal(1,"doorbell lost");
        end
    endtask
    task automatic run_case(input integer n, input integer k, input integer rows);
        begin
            issue(n,k,rows,0);
            while (busy && !fault) @(negedge clk);
            if (fault || master_busy || ram_valid || written!=n*rows ||
                reads!=n*k/2+n/2 || payload!=rows*k/32 ||
                scale_reads!=((rows+31)/32)*(k%256==0 ? k/256 : k/32))
                $fatal(1,"counts or fault n=%d K=%d",n,k);
        end
    endtask
    initial begin
        width_k=32; nrows=1;
        reset();
        // Independent anchors for 1280, negative scale rollover and BF16 ties.
        width_k=1280;
        if (expected(0,0)!==32'h44a00000 || expected(1,33)!==32'hc5a00000)
            $fatal(1,"projection reference for K=1280");
        width_k=32;
        if (expected(0,0)!==32'h42000000 || expected(1,0)!==32'h42820000)
            $fatal(1,"projection reference for BF16 midpoints");
        run_case(4,32,33);
        run_case(4,96,33);
        run_case(1,256,33);
        run_case(3,8192,2);
        run_case(2,1280,33);
        run_case(2,5120,2);
        run_case(1,6144,2);
        run_case(1,8160,2);
        for (integer bad=1;bad<=12;bad=bad+1) begin
            reset();
            issue(bad>=8 ? 4 : 2,bad==6 ? 8224 : 32,bad==7 ? 0 : bad>=8 ? 2 : 1,bad);
            repeat(8) @(negedge clk);
            if (!fault || reads || written || payload || scale_reads || ram_valid || master_request)
                $fatal(1,"invalid descriptor %d",bad);
        end
        reset(); issue(4,256,3,0); repeat(60) @(negedge clk);
        for (integer kind=1;kind<=2;kind=kind+1) begin
            reset(); inject=kind; issue(2,32,1,0);
            while (!fault) @(negedge clk);
            if (written || payload || scale_reads || ram_valid || master_request || start)
                $fatal(1,"accepted poisoned companion input %d",kind);
        end
        inject=0; reset(); run_case(4,256,2);
        $display("PASS projection DMA, 1..4 slots, K up to 8192, scale rollover, stalls, rounding, faults and reset");
        $finish;
    end
    initial #5000000 $fatal(1,"projection timeout");
endmodule
