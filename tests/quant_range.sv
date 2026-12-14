// Check all 32 lanes and the scale, including the negative Q10.24 endpoint.
module quant_range;
    logic clk=0, rst_n=0, push=0;
    logic [4:0] pos;
    logic signed [33:0] sample;
    wire emit, finished;
    wire [71:0] word;
    ds_quant dut(.*);
    always #5 clk=~clk;
    integer words=0;
    initial begin
        @(negedge clk); rst_n=1;
        for (integer j=0; j<32; j=j+1) begin
            pos=j; push=1;
            case(j%4)
                0: sample=34'h200000000; // -512
                1: sample=34'h1ffffffff; // rounds to +512
                2: sample=34'h1fe000000; // +510
                default: sample=-34'sh1ff000000; // -511, rounds to -512
            endcase
            @(negedge clk);
        end
        push=0;
        while (!finished) begin
            @(negedge clk);
            if (emit) begin
                // UE8M0=128 gives scale 2. Magnitude 256 is E4M3 0x78.
                if (word!==72'h80_f87878f8_f87878f8) $fatal(1,"range wrap %h",word);
                words=words+1;
            end
        end
        if (words!=4) $fatal(1,"missing words");
        $display("PASS quantizer signed endpoints, BF16 carry and scale");
        $finish;
    end
    initial #2000 $fatal(1,"timeout");
endmodule
