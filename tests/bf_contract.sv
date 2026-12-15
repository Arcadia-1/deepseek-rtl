// Check the full signed range including the asymmetric negative endpoint.
module bf_contract(input wire clk, input wire rst_n, input wire signed [63:0] x);
    wire negative=x[63];
    wire [63:0] magnitude=negative ? -x : x;
    wire signed [63:0] rounded;
    wire [15:0] b;
    wire valid;
    ds_bf_round dut(.clk(clk),.rst_n(rst_n),.take(1'b1),.valid(valid),.number(x),.rounded(rounded),.bf16(b));
    wire [63:0] y=rounded[63] ? -rounded : rounded;
    reg [63:0] delayed[0:4];
    reg [4:0] sign_pipe;
    always @(posedge clk) begin
        delayed[0]<=magnitude;
        for(integer i=1;i<5;i=i+1) delayed[i]<=delayed[i-1];
        sign_pipe<={sign_pipe[3:0],negative};
    end
    wire [63:0] m=delayed[4];
    wire [63:0] distance=(y>m) ? y-m : m-y;
    wire [63:0] significand={56'd0,1'b1,b[6:0]};
    wire [63:0] reconstructed=(b[14:7]<110) ?
        significand>>(110-b[14:7]) : significand<<(b[14:7]-110);
    always @* if(valid) begin
        if (!sign_pipe[4] && m>=64'h7fc0000000000000) begin
            assert(rounded==64'h7f80000000000000 && b==16'h52ff);
        end else assert(distance <= (m>>8));
        if (!m) begin
            assert(b==0 && rounded==0);
        end else begin
            assert(b[15]==sign_pipe[4] && rounded[63]==sign_pipe[4]);
            assert(b[14:7]>=103 && b[14:7]<=166);
            assert(y==reconstructed);
        end
    end
endmodule
