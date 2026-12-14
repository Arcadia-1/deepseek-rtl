// Check the public fixed-point and BF16 representations for every |x|<2^61.
module bf_contract(input wire negative, input wire [60:0] magnitude);
    wire signed [63:0] x=negative ? -$signed({3'b0,magnitude}) : $signed({3'b0,magnitude});
    wire signed [63:0] rounded;
    wire [15:0] b;
    ds_bf_round dut(.number(x),.rounded(rounded),.bf16(b));
    wire [63:0] y=rounded[63] ? -rounded : rounded;
    wire [63:0] m={3'b0,magnitude};
    wire [63:0] distance=(y>m) ? y-m : m-y;
    wire [63:0] significand={56'd0,1'b1,b[6:0]};
    wire [63:0] reconstructed=(b[14:7]<110) ?
        significand>>(110-b[14:7]) : significand<<(b[14:7]-110);
    always @* begin
        assert(distance <= (m>>8));
        if (!m) begin
            assert(b==0 && rounded==0);
        end else begin
            assert(b[15]==negative && rounded[63]==negative);
            assert(b[14:7]>=103 && b[14:7]<=164);
            assert(y==reconstructed);
        end
    end
endmodule
