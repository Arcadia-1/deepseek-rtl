// Check the public fixed-point and BF16 representations for every |x|<2^61.
module bf_contract(input wire clk, input wire rst_n, input wire negative, input wire [60:0] magnitude);
    wire signed [63:0] x=negative ? -$signed({3'b0,magnitude}) : $signed({3'b0,magnitude});
    wire signed [63:0] rounded;
    wire [15:0] b;
    wire valid;
    ds_bf_round dut(.clk(clk),.rst_n(rst_n),.take(1'b1),.valid(valid),.number(x),.rounded(rounded),.bf16(b));
    wire [63:0] y=rounded[63] ? -rounded : rounded;
    reg [60:0] delayed[0:4];
    reg [4:0] sign_pipe;
    always @(posedge clk) begin
        delayed[0]<=magnitude;
        for(integer i=1;i<5;i=i+1) delayed[i]<=delayed[i-1];
        sign_pipe<={sign_pipe[3:0],negative};
    end
    wire [63:0] m={3'b0,delayed[4]};
    wire [63:0] distance=(y>m) ? y-m : m-y;
    wire [63:0] significand={56'd0,1'b1,b[6:0]};
    wire [63:0] reconstructed=(b[14:7]<110) ?
        significand>>(110-b[14:7]) : significand<<(b[14:7]-110);
    always @* if(valid) begin
        assert(distance <= (m>>8));
        if (!m) begin
            assert(b==0 && rounded==0);
        end else begin
            assert(b[15]==sign_pipe[4] && rounded[63]==sign_pipe[4]);
            assert(b[14:7]>=103 && b[14:7]<=164);
            assert(y==reconstructed);
        end
    end
endmodule
