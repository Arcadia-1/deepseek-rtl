// Pin-level scoreboard for the expert stream. The read producer and
// consumer stall independently. The reference computes addresses from
// matrix dimensions, independently of the RTL's incremental pointers.
`timescale 1ns/1ps
module dma_test;
    logic clk=0, rst_n=0, gate_start=0, expert_start=0, shared=0;
    logic [15:0] h, f;
    logic [31:0] bias=0;
    logic [47:0] w1=48'h100000, w3=48'h200000, w2=48'h300000;
    logic [47:0] s1=48'h400000, s3=48'h500000, s2=48'h600000;
    logic ready=0, sink_ready=0;
    wire busy,request,send;
    wire [47:0] address;
    wire [3:0] read_bytes;
    wire [34:0] stream_bytes;
    wire [63:0] word;
    wire [7:0] scale;
    logic [63:0] data;
    ds_stream_dma dut(.*);
    always #5 clk=~clk;

    function automatic [63:0] read_data(input [47:0] a);
        integer i;
        for(i=0;i<8;i=i+1)
            read_data[8*i+:8]=(a+i) ^ (a>>8) ^ (a>>16);
    endfunction
    task automatic run_gate(input integer width, stalled);
        integer cycle, fetched, sent;
        logic [31:0] seed, expected_bias;
        logic [63:0] expected, held_word;
        logic holding, waiting;
        begin
            h=width; f=32; shared=0;
            seed=1214; expected_bias=32'hb00c0000+width;
            bias=expected_bias;
            fetched=0; sent=0; holding=0; waiting=0;
            gate_start=1; @(negedge clk); gate_start=0; bias=0;
            for(cycle=0;busy && cycle<10*width;cycle=cycle+1) begin
                seed=1664525*seed+1013904223;
                ready=!stalled || |seed[6:5];
                sink_ready=!stalled || |seed[17:16];
                data=read_data(address);
                #1;
                if(waiting && !request) $fatal(1,"dropped gate request");
                waiting=request && !ready;
                if(request) begin
                    if(fetched>=width || address!==w1+2*fetched || read_bytes!==8 ||
                       stream_bytes!==2*(width-fetched)) $fatal(1,"gate span or address");
                    if(ready) fetched=fetched+4;
                end
                if(holding && (!send || word!==held_word)) $fatal(1,"unstable gate value");
                holding=send && !sink_ready;
                held_word=word;
                if(!stalled && cycle>0 && !send) $fatal(1,"gate delivery bubble");
                if(send) begin
                    expected=read_data(w1+8*(sent/4));
                    if(sent>=width || word!=={expected_bias,16'd0,expected[16*(sent%4)+:16]} ||
                       scale!==0) $fatal(1,"gate element %0d",sent);
                    if(sink_ready) sent=sent+1;
                end
                @(negedge clk);
            end
            if(busy || send || request || sent!=width || fetched!=width)
                $fatal(1,"gate drain");
            $display("PASS gate h=%0d stalls=%0d cycles=%0d",width,stalled,cycle);
        end
    endtask
    task automatic run(input integer width, height, fp8, stalled);
        integer tick, total, accepted, delivered, lanes, m, row, col, k, j, offset;
        integer burst_len, longest, scale_index, start_out;
        logic [47:0] wp, sp;
        logic [63:0] expected_word[0:32767];
        logic [7:0] expected_scale[0:32767];
        logic [71:0] held;
        logic holding;
        logic [31:0] seed;
        begin
            h=width; f=height; shared=fp8;
            lanes=fp8 ? 8 : 16;
            total=3*width*height/lanes;
            accepted=0; delivered=0; burst_len=0; longest=0; holding=0; seed=1214;
            // Build the required order using logical rows and byte offsets.
            j=0;
            for(start_out=0;start_out<2*height+width;start_out=start_out+1) begin
                m=start_out<2*height ? start_out%2 : 2;
                row=m==2 ? start_out-2*height : start_out/2;
                wp=m==0 ? w1 : m==1 ? w3 : w2;
                sp=m==0 ? s1 : m==1 ? s3 : s2;
                k=m==2 ? height : width;
                for(col=0;col<k;col=col+lanes) begin
                    offset=(row*k+col)*8/lanes;
                    scale_index=((fp8 ? row/32 : row)*k+col)/32;
                    expected_word[j]=read_data(wp+offset);
                    expected_scale[j]=read_data(sp+scale_index);
                    j=j+1;
                end
            end
            if(j!=total) $fatal(1,"bad test geometry");
            expert_start=1; @(negedge clk); expert_start=0;
            for(tick=0;busy && tick<200000;tick=tick+1) begin
                seed=1664525*seed+1013904223;
                ready=!stalled || |seed[6:5];
                sink_ready=!stalled || |seed[17:16];
                data=read_data(address);
                #1;
                if(holding && (!send || {scale,word}!==held)) $fatal(1,"unstable sink");
                holding=send && !sink_ready;
                held={scale,word};
                if(request && ready && stream_bytes!=0) begin
                    if(read_bytes!=8 || data!==expected_word[accepted]) $fatal(1,"weight order");
                    if(accepted>=2*width*height/lanes && stream_bytes!=(total-accepted)*8)
                        $fatal(1,"W2 span");
                    accepted=accepted+1;
                end
                if(send && sink_ready) begin
                    if(delivered>=total || word!==expected_word[delivered] ||
                       scale!==expected_scale[delivered]) $fatal(1,"wrong word/scale %0d",delivered);
                    delivered=delivered+1;
                    burst_len=burst_len+1;
                    if(burst_len>longest) longest=burst_len;
                end else burst_len=0;
                @(negedge clk);
            end
            if(busy || delivered!=total || accepted!=total || send) $fatal(1,"drain");
            if(!stalled && width==256 && longest<256/lanes) $fatal(1,"half-rate DMA");
            $display("PASS DMA h=%0d f=%0d shared=%0d stalls=%0d words=%0d run=%0d",
                     h,f,shared,stalled,delivered,longest);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        run_gate(32,0);
        run_gate(5120,0);
        run_gate(5120,1);
        run(32,64,0,1);
        run(96,32,1,1);
        run(256,256,0,0);
        run(256,256,1,0);
        run(256,256,0,1);
        run(256,256,1,1);
        run_gate(96,1);
        $finish;
    end
endmodule
