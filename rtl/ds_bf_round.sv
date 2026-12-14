// Q40.24 -> eight significant bits, round-to-nearest-even. The input
// bounds in docs/design.md keep every nonzero value normal in BF16.
module ds_bf_round(
    input wire signed [63:0] number,
    output wire signed [63:0] rounded,
    output wire [15:0] bf16
);
    wire [63:0] mag = number[63] ? -number : number;
    reg [5:0] p;
    always @* begin
        p=0;
        for (integer n=0;n<64;n=n+1) if (mag[n]) p=n[5:0];
    end
    wire [5:0] cut = p>7 ? p-6'd7 : 0;
    wire [63:0] half = 64'b1 << (cut-1'b1);
    wire [63:0] low = mag & ((64'b1<<cut)-1'b1);
    wire [7:0] top8 = 8'(mag>>cut);
    wire inc = cut!=0 && (low>half || (low==half && top8[0]));
    wire [8:0] mant = {1'b0,top8}+{8'b0,inc};
    wire [63:0] restored = {55'b0,mant}<<cut;
    wire [7:0] exponent = 8'd103+{2'b0,p}+{7'b0,mant[8]};
    wire [6:0] fraction = p<7 ? 7'(mant << (6'd7-p)) : mant[6:0];
    assign rounded = number[63] ? -$signed(restored) : $signed(restored);
    assign bf16 = mag==0 ? 16'd0 : {number[63],exponent,fraction};
endmodule
