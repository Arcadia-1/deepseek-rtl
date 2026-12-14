// Exercise the AXI master with pins only. One shard, a partial final word,
// both transfer widths, a 4 KiB split, malformed responses and recovery.
`timescale 1ns/1ps
module stream_test;
    localparam logic [39:0] Base = 40'h0800000000;
    logic clk=0, rst_n=0, clear=0, abort_stream=0, stop_issue=0, request=0, mapped=1;
    logic [47:0] address;
    logic [34:0] span;
    logic [5:0] size;
    logic [39:0] base=Base, length;
    wire [39:0] araddr;
    wire [7:0] arlen;
    wire [2:0] arsize;
    wire [1:0] arburst;
    wire [255:0] data;
    wire ready, fault, idle, arvalid, rready;
    logic arready=0, rvalid=0, rlast=0;
    logic [255:0] rdata;
    logic [1:0] rresp=0;
    always #5 clk=~clk;
    ds_axi_stream #(.Outstanding(2)) dut(.*);

    task tick;
        @(negedge clk);
    endtask
    task start_read(input integer offset, bytes, width);
        address={8'd1,40'd0}+offset;
        span=bytes; size=width; request=1;
        tick(); tick(); tick();
    endtask
    task accept(input integer offset, beats, width_log2);
        if(!arvalid) tick();
        repeat(3) begin
            if(!arvalid || araddr!==Base+offset || arlen!==beats-1 ||
               arsize!==width_log2 || arburst!==1) $fatal(1,"unexpected or unstable AR");
            tick();
        end
        arready=1; tick(); arready=0;
    endtask
    task respond(input [255:0] payload, input bit last, input [1:0] resp);
        if(!rready) $fatal(1,"expected response credit");
        rdata=payload; rvalid=1; rlast=last; rresp=resp; tick();
        rvalid=0; rlast=0; rresp=0;
    endtask
    task recover;
        request=0;
        if(!fault || ready || !idle) $fatal(1,"fault or drain missing");
        clear=1; tick(); clear=0;
        if(fault || !idle || arvalid || rready) $fatal(1,"failed soft recovery");
    endtask
    integer i, j;
    logic [255:0] payload, expected;
    initial begin
        tick(); tick(); rst_n=1; tick();
        for(i=1;i<=3;i=i+1) begin
            length=4096+i*8;
            start_read(4096-32+i*8,32,32);
            accept(4064,1,5);
            accept(4096,i,3);
            respond({64'd4,64'd3,64'd2,64'd1},1,0);
            for(j=0;j<i;j=j+1) begin
                if(ready) $fatal(1,"premature delivery");
                payload='x;
                payload[64*j+:64]=5+j;
                respond(payload,j==i-1,0);
            end
            expected={64'd4,64'd3,64'd2,64'd1};
            for(j=0;j<i;j=j+1) expected={64'(5+j),expected[255:64]};
            if(!ready || data!==expected || fault) $fatal(1,"tail assembly %0d",i);
            tick(); request=0;
            if(!idle) $fatal(1,"tail not retired");
        end
        length=4096;
        base=Base+8;
        start_read(32,32,32); recover(); base=Base;
        start_read(4080,32,32); recover();
        // The sum of two 40-bit operands and span needs an extra carry.
        // Do not let a wrapped physical end bypass the bounds check.
        base=40'hffffffffe0; length=32;
        address={8'd1,40'hffffffffe0}; span=64; size=32; request=1;
        tick(); tick(); tick(); recover();
        base=Base; length=4096;
        start_read(0,64,32); accept(0,2,5);
        respond(0,1,0); recover(); // early RLAST
        start_read(0,32,32); accept(0,1,5);
        respond(0,0,0); // missing RLAST. A clear must wait for drain.
        clear=1; tick(); clear=0;
        if(!fault || idle || !rready) $fatal(1,"undrained response cleared");
        respond(0,1,0); recover();
        stop_issue=1; tick(); stop_issue=0;
        if(!idle || fault) $fatal(1,"stop during idle");
        start_read(0,64,32); accept(0,2,5);
        respond(0,0,2);
        if(!fault || idle || ready) $fatal(1,"missing response fault");
        respond(0,1,0); recover();
        start_read(0,32,32); tick(); abort_stream=1; tick(); abort_stream=0;
        if(!fault || idle) $fatal(1,"abort lost pending AR");
        accept(0,1,5); respond(0,1,0); recover();
        // Errors outrank a stop, including errors in discarded payloads.
        start_read(0,32,32); accept(0,1,5);
        stop_issue=1; request=0; respond(0,1,2); stop_issue=0; recover();
        start_read(0,64,32); accept(0,2,5);
        stop_issue=1; request=0; respond(0,0,0); stop_issue=0;
        respond(0,1,3); recover();
        start_read(0,64,32); accept(0,2,5);
        stop_issue=1; request=0; tick(); stop_issue=0;
        respond(0,1,0); recover(); // early RLAST while draining
        start_read(0,32,32); accept(0,1,5);
        stop_issue=1; request=0; tick(); stop_issue=0;
        respond(0,0,0);
        if (!fault || idle) $fatal(1,"missing drain RLAST");
        respond(0,1,0); recover();
        start_read(0,32,32); accept(0,1,5);
        stop_issue=1; address=address+32; tick(); stop_issue=0; request=0;
        if (!fault || idle) $fatal(1,"stop masked command mismatch");
        respond(0,1,0); recover();
        // Stall all local consumption and fill the FIFO. Check every lane.
        start_read(0,1056,8); tick();
        arready=1;
        if(!arvalid || araddr!=Base || arlen!=15) $fatal(1,"first AR");
        tick();
        if(!arvalid || araddr!=Base+512 || arlen!=15) $fatal(1,"consecutive AR");
        tick(); arready=0;
        if(arvalid) $fatal(1,"credit exceeded");
        request=0;
        for(j=0;j<32;j=j+1) respond({4{64'(10+j)}},j%16==15,0);
        accept(1024,1,5);
        if(rready) $fatal(1,"FIFO accepted a response while full");
        request=1;
        for(j=0;j<132;j=j+1) begin
            #1;
            if(!ready || data[63:0]!==10+j/4 || fault) $fatal(1,"FIFO order %0d",j);
            if(j==4) respond({4{64'd42}},1,0);
            else tick();
            address=address+8; span=span-8;
        end
        request=0;
        if(!idle || fault) $fatal(1,"final drain");
        // Fill the queue, then run simultaneous 256-bit pops and pushes
        // through two pointer wraps, pausing between response bursts.
        start_read(0,3072,32); request=0;
        accept(0,16,5); accept(512,16,5);
        for(j=0;j<32;j=j+1) respond({4{64'(100+j)}},j%16==15,0);
        for(i=2;i<6;i=i+1) begin
            accept(i*512,16,5);
            request=1;
            if(i==2) begin
                #1;
                if(rready || !ready || data!=={4{64'd100}}) $fatal(1,"full FIFO head");
                tick(); address=address+32; span=span-32;
            end
            for(j=0;j<16;j=j+1) begin
                #1;
                if(!ready || fault || data!=={4{64'(100+i*16+j-31)}})
                    $fatal(1,"FIFO simultaneous transfer %0d",i*16+j);
                respond({4{64'(100+i*16+j)}},j==15,0);
                address=address+32; span=span-32;
            end
            request=0;
        end
        request=1;
        for(j=65;j<96;j=j+1) begin
            #1;
            if(!ready || fault || data!=={4{64'(100+j)}}) $fatal(1,"FIFO wrap drain %0d",j);
            tick(); address=address+32; span=span-32;
        end
        request=0;
        if(!idle || fault || arvalid || rready) $fatal(1,"FIFO wrap completion");
        // A core stop preserves a stalled AR but forbids its successor.
        start_read(0,1024,32); tick(); stop_issue=1; request=0; tick();
        accept(0,16,5);
        for(j=0;j<16;j=j+1) begin
            if(arvalid || ready || fault) $fatal(1,"stop issued another request");
            respond(0,j==15,0);
        end
        if(!idle || fault) $fatal(1,"stop drain");
        clear=1; tick(); clear=0; stop_issue=0;
        $display("PASS burst: 4 KiB split, 8/16/24-byte tails, bounds, AR stalls, FIFO full and wrap, RRESP, RLAST, abort and soft recovery");
        $finish;
    end
    initial #10000 $fatal(1,"timeout");
endmodule
