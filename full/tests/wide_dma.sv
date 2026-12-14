// Independent request and sink scoreboards. The reference uses coordinates
// in the unpadded tensor, including a routed beat straddling two odd-K rows.
module wide_dma_test;
    logic clk=0, rst_n=0, gate_start=0, expert_start=0, shared=0;
    logic bias_push=0, clear_bias=0;
    logic [15:0] h, f;
    logic [31:0] bias;
    logic [47:0] w1=48'h102013, w3=48'h211005, w2=48'h310000;
    logic [47:0] s1=48'h40fffc, s3=48'h50a003, s2=48'h61000f;
    logic ready=0, sink_ready=0;
    wire busy,request,send;
    wire [47:0] address;
    wire [5:0] read_bytes;
    wire [34:0] stream_bytes;
    wire [255:0] word;
    wire [15:0] scale;
    function automatic [7:0] sample(input [47:0] a);
        sample = a ^ (a>>8) ^ (a>>16) ^ (a>>5);
    endfunction
    function automatic [255:0] bus(input [47:0] a);
        for(integer i=0;i<32;i=i+1) bus[8*i+:8]=sample(a+i);
    endfunction
    wire [255:0] data = bus(address);
    ds_wide_dma dut(.*);
    always #5 clk=~clk;
    logic [31:0] seed=1214;
    always @(negedge clk) begin
        seed=1664525*seed+1013904223;
        ready=|seed[10:9];
        sink_ready=|seed[21:20];
    end

    task automatic read_span(input [47:0] base, input integer length);
        integer n, size;
        begin
            n=0;
            while(n<length) begin
                size=length-n>=32 ? 32 : 1;
                @(posedge clk);
                if(request) begin
                    if(address!==base+n || read_bytes!==size || stream_bytes!==((length-n)/32)*32)
                        $fatal(1,"request %h size=%d span=%d, expected %h + %0d of %0d",
                               address,read_bytes,stream_bytes,base,n,length);
                    if(ready) n=n+size;
                end
            end
        end
    endtask
    task automatic consume(input [255:0] value,input [15:0] sc);
        logic taken;
        begin
            taken=0;
            while(!taken) begin
                @(posedge clk);
                if(send) begin
                    if(word!==value || scale!==sc)
                        $fatal(1,"packet %h / %h, expected %h / %h",word,scale,value,sc);
                    taken=sink_ready;
                end
            end
        end
    endtask
    logic waiting_req=0, waiting_out=0;
    logic [88:0] held_req;
    logic [271:0] held_out;
    always @(posedge clk) begin
        if(waiting_req && (!request || held_req!=={address,read_bytes,stream_bytes}))
            $fatal(1,"changed stalled request");
        if(waiting_out && (!send || held_out!=={word,scale})) $fatal(1,"changed stalled payload");
        waiting_req<=request && !ready;
        waiting_out<=send && !sink_ready;
        held_req<={address,read_bytes,stream_bytes};
        held_out<={word,scale};
    end

    task automatic tile(input integer m, r, check_data);
        integer k, groups, bytes, step, index;
        logic [47:0] wp, sp;
        logic [255:0] val;
        logic [15:0] sc;
        begin
            k=m==2 ? f : h;
            groups=shared ? k/32 : k;
            bytes=shared ? 32*k : 16*k;
            wp=(m==0 ? w1 : m==1 ? w3 : w2)+r/32*bytes;
            sp=(m==0 ? s1 : m==1 ? s3 : s2)+r/32*groups;
            step=shared || k%64 ? 32 : 64;
            if(!check_data) begin
                read_span(sp,groups);
                read_span(wp,bytes);
            end else begin
                for(integer j=0;j<32*k;j=j+step) begin
                    index=shared ? (j%k)/32 : j/32;
                    sc={8'd0,sample(sp+index)};
                    if(step==64) sc[15:8]=sample(sp+index+1);
                    val=bus(wp+(shared ? j : j/2));
                    if(!shared && step==32) val[255:128]=0;
                    consume(val,sc);
                end
            end
        end
    endtask
    task automatic matrices(input integer check_data);
        for(integer i=0;i<f;i=i+32) begin
            tile(0,i,check_data);
            tile(1,i,check_data);
        end
        for(integer i=0;i<h;i=i+32) tile(2,i,check_data);
    endtask
    task automatic finish_run;
        @(negedge clk);
        if(request || send || busy) $fatal(1,"missing drain or excess traffic");
    endtask
    task automatic expert(input integer width, height, fp8);
        begin
            h=width; f=height; shared=fp8;
            expert_start=1; @(negedge clk); expert_start=0;
            fork
                matrices(0);
                matrices(1);
            join
            finish_run();
            $display("PASS tiled MoE DMA H=%0d F=%0d shared=%0d",h,f,shared);
        end
    endtask
    task automatic gates(input integer rows);
        logic [255:0] beat;
        begin
            h=96; f=32;
            clear_bias=1; @(negedge clk); clear_bias=0;
            if(rows==384) begin
                bias_push=1;
                for(integer i=0;i<384;i=i+1) begin
                    bias=32'hc0000000+i;
                    @(negedge clk);
                end
                bias_push=0;
            end
            bias=rows==384 ? 0 : 32'hc0000000;
            gate_start=1; @(negedge clk); gate_start=0; bias=0;
            fork
                read_span(w1,2*h*rows);
                begin
                    for(integer j=0;j<h*rows;j=j+4) begin
                        beat=bus(w1+2*j);
                        consume({160'd0,32'(32'hc0000000+j/h),beat[63:0]},0);
                    end
                end
            join
            finish_run();
            $display("PASS streamed gate rows=%0d",rows);
        end
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1;
        gates(384); gates(1);
        for(integer t=0;t<2;t=t+1) begin
            expert(32,32,t); expert(96,64,t); expert(256,96,t);
            expert(5120,32,t); expert(32,2304,t);
        end
        $finish;
    end
    initial #10000000 $fatal(1,"timeout");
endmodule
