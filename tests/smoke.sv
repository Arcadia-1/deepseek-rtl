`timescale 1ns/1ps
module smoke;
    reg host_gate=0;
    reg clk=0, rst_n=0, cmd_valid=0, in_valid=0, req_ready=0, out_ready=0;
    reg [7:0] hidden_blocks=1, ffn_blocks=1, in_scale=127;
    reg [63:0] in_data=0;
    wire cmd_ready, in_ready, req_valid, out_valid, done;
    wire [8:0] req_id;
    wire [15:0] req_alpha, out_bf16;
    wire signed [63:0] out_data;
    wire [4:0] error;
    ds_chip dut (.*);
    always #5 clk=~clk;
    integer i, e, r, b, received=0, cycles=0;
    always @(posedge clk) begin
        cycles<=cycles+1;
        if (cycles>40000) $fatal(1,"timeout");
        if (out_valid && out_ready) begin
            if (out_data !== 64'sd31457280 || out_bf16 !== 16'h3ff0) $fatal(1,"row %d got %d",received,out_data);
            received<=received+1;
        end
    end
    always @(negedge clk) out_ready <= cycles % 5 == 0;
    task push(input [63:0] word);
        begin
            in_valid=1;
            in_data=word;
            @(posedge clk); while (!in_ready) @(posedge clk);
            @(negedge clk); in_valid=0;
        end
    endtask
    task identity_row(input integer row, input integer shared);
        integer k;
        begin
            for (k=0; k<4; k=k+1)
                push(k!=row/8 ? 64'd0 : shared!=0 ?
                    (64'h38 << (8*(row%8))) : (64'h2 << (4*(row%8))));
        end
    endtask
    initial begin
        repeat (3) @(negedge clk); rst_n=1; cmd_valid=1;
        @(negedge clk); cmd_valid=0;
        for (i=0;i<32;i=i+1) push(64'h3f80);
        for (i=0;i<384;i=i+1)
            for (b=0;b<32;b=b+1)
                push({(i==383 && b==31) ? 32'd131072 : 32'd0,32'd0});
        for (e=0;e<7;e=e+1) begin
            while (!req_valid) @(negedge clk);
            repeat (2) @(negedge clk);
            if (req_id !== (e==6 ? 384 : e==0 ? 383 : e-1) ||
                req_alpha !== (e==6 ? 32768 : 8192)) $fatal(1,"dispatch %d id %d alpha %d",e,req_id,req_alpha);
            req_ready=1; @(negedge clk); req_ready=0;
            for (r=0;r<32;r=r+1) begin
                identity_row(r,e==6);
                identity_row(r,e==6);
            end
            for (r=0;r<32;r=r+1) identity_row(r,e==6);
        end
        while (!done) @(negedge clk);
        // 6 * round_fp8(SiLU(1)/4) + round_fp8(SiLU(1)) = 1.875
        if (received!==32 || error!==0) $fatal(1,"outputs=%d error=%x",received,error);
        $display("PASS identity: 384->6+1, 32 rows = 1.875, %0d cycles",cycles);

        // Exercise the synthesized handshake too. The previous shared
        // coefficient was nonzero. Only row 383 hits 32 * 1.25 = 40.
        cmd_valid=1; @(negedge clk); cmd_valid=0;
        for (i=0;i<32;i=i+1) push(64'h3f80);
        for (i=0;i<384;i=i+1)
            for (b=0;b<32;b=b+1) push(i==383 ? 64'h3fa0 : 64'd0);
        while (req_valid!==1'b1) @(negedge clk);
        repeat (17) begin
            if ({req_valid,req_id,req_alpha,error} !== {1'b1,9'd511,16'd0,5'd16} ||
                {done,cmd_ready,in_ready,out_valid} !== 4'd0)
                $fatal(1,"invalid held retry");
            @(negedge clk);
        end
        req_ready=1; @(negedge clk); req_ready=0;
        if ({done,cmd_ready,req_valid,out_valid,error} !== {4'b1100,5'd16} ||
            received!==32) $fatal(1,"retry retirement");
        host_gate=1; cmd_valid=1; @(negedge clk); cmd_valid=0;
        if ({done,cmd_ready,in_ready,req_valid,out_valid,error} !== {5'b00100,5'd0})
            $fatal(1,"cannot start bypass after retry");
        $display("PASS gate retry after row 383, stalled response and immediate bypass start");
        $finish;
    end
endmodule
