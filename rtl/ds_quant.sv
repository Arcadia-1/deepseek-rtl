// Collect 32 signed Q10.24 values, round through BF16, emit four E4M3FN
// words with a common UE8M0 scale. The consumer always accepts these words.
module ds_quant(
    input wire clk, rst_n, push,
    input wire [4:0] pos,
    input wire signed [33:0] sample,
    output wire emit, finished,
    output wire [71:0] word
);
    function automatic [5:0] leading_bit(input [32:0] a);
        integer n;
        begin
            leading_bit=0;
            for (n=0;n<33;n=n+1) if (a[n]) leading_bit=n[5:0];
        end
    endfunction
    function automatic [32:0] rne(input [32:0] a, input [5:0] s);
        reg [32:0] trunc, half, rem;
        begin
            trunc=a>>s;
            half=33'b1<<(s-1'b1);
            rem=a-(trunc<<s);
            rne=trunc+{32'b0,(s!=0 && (rem>half || (rem==half && trunc[0])))};
        end
    endfunction
    function automatic [32:0] as_bf16(input [32:0] a);
        reg [5:0] p, cut;
        begin
            p=leading_bit(a);
            cut=(p>7) ? p-6'd7 : 0;
            as_bf16=rne(a,cut)<<cut;
        end
    endfunction
    // t = 24 + ceil(log2(max(amax,1e-4)/448)). Minimum t=2.
    function automatic [5:0] step(input [32:0] a);
        integer n;
        begin
            step=2;
            for (n=2;n<24;n=n+1) if (a>(33'd448<<n)) step=n[5:0]+1'b1;
        end
    endfunction
    function automatic [6:0] as_fp8(input [32:0] a, input [5:0] t);
        reg [5:0] p, s;
        reg [32:0] m;
        reg [32:0] code;
        begin
            p=leading_bit(a);
            // Subnormals and exponent field 1 have the same spacing.
            s=(p+6'd6>t) ? p+6'd6 : t;
            m=(s<9) ? a<<(6'd9-s) : rne(a,s-6'd9);
            code=({27'b0,(s-t)}<<3)+m;
            // Zero has no leading bit. For very small scales, a fabricated
            // lead of 0 would otherwise introduce a nonzero exponent.
            as_fp8=(a==0) ? 7'd0 : (code>126) ? 7'd126 : code[6:0];
        end
    endfunction
    reg [33:0] buf32[0:31];
    reg [32:0] peak;
    reg [5:0] t;
    reg [4:0] rd;
    reg busy;
    reg [55:0] packed_low;
    wire [32:0] mag=sample[33] ? -sample[32:0] : sample[32:0];
    wire [32:0] bf=as_bf16(mag);
    wire [32:0] next_peak=(pos==0 || bf>peak) ? bf : peak;
    wire [33:0] elem=buf32[rd];
    wire [7:0] byte_val={elem[33],as_fp8(elem[32:0],t)};
    assign emit=busy && (&rd[2:0]);
    assign finished=busy && (&rd);
    assign word={8'd103+{2'b0,t},byte_val,packed_low};
    always @(posedge clk) begin
        if (!rst_n) begin
            busy<=0; rd<=0; peak<=0;
        end else if (push) begin
            buf32[pos]<={sample[33],bf};
            peak<=next_peak;
            if (&pos) begin
                t<=step(next_peak); rd<=0; busy<=1;
            end
        end else if (busy) begin
            packed_low<={byte_val,packed_low[55:8]};
            rd<=rd+1'b1;
            if (&rd) busy<=0;
        end
    end
endmodule
