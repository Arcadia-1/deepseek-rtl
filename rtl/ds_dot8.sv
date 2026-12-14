// Eight exact products/cycle. The two operand decoders use units of 2^-9.
// Four accepted beats share scales, so rounding occurs only once per 32 MACs.
module ds_dot8 (
    input wire clk, rst_n, take, shared, block_end, row_end,
    input wire [63:0] x, w,
    input wire [7:0] sx, sw,
    output wire invalid, range_err,
    output reg valid, last,
    output reg signed [63:0] value
);
    function automatic [3:0] e2m1_x2(input [2:0] mag);
        case(mag)
            0: e2m1_x2=0;  1: e2m1_x2=1;
            2: e2m1_x2=2;  3: e2m1_x2=3;
            4: e2m1_x2=4;  5: e2m1_x2=6;
            6: e2m1_x2=8;  7: e2m1_x2=12;
        endcase
    endfunction

    wire [8:0] sum_scale = {1'b0,sx} + {1'b0,sw};
    wire [7:0] nan;
    reg signed [39:0] products [0:7];
    assign invalid = |nan || sx==255 || sw==255;
    assign range_err = sum_scale > 259;
    for (genvar i=0;i<8;i=i+1) begin: lane
        wire [7:0] a = x[i*8+:8];
        wire [7:0] b = w[i*8+:8];
        wire [3:0] c = w[i*4+:4];
        wire [3:0] ma = {|a[6:3],a[2:0]};
        wire [3:0] mb = shared ? {|b[6:3],b[2:0]} : e2m1_x2(c[2:0]);
        wire [3:0] ea = a[6:3]==0 ? 0 : a[6:3]-1'b1;
        wire [3:0] eb = shared ? (b[6:3]==0 ? 4'd0 : b[6:3]-1'b1) : 4'd8;
        wire [4:0] shift = {1'b0,ea} + {1'b0,eb};
        wire [7:0] prod = ma*mb;
        wire signed [39:0] magnitude = $signed({32'd0,prod} << shift);
        assign nan[i] = (&a[6:0]) || (shared && (&b[6:0]));
        always @(posedge clk) if (take)
            products[i] <= (a[7] ^ (shared ? b[7] : c[3])) ? -magnitude : magnitude;
    end
    wire signed [39:0] beat_sum = (products[0]+products[1])+(products[2]+products[3])
                                + (products[4]+products[5])+(products[6]+products[7]);
    reg signed [41:0] partial, block_sum;
    reg [8:0] scale1, scale2;
    reg v1, b1, l1, v2, l2;
    wire signed [41:0] added = partial + {{2{beat_sum[39]}},beat_sum};
    // Q24 result = integer * 2^(sx+sw-254-18+24). Round ties away from zero.
    wire [63:0] magnitude_sum = block_sum[41] ? {22'd0,-block_sum} : {22'd0,block_sum};
    wire [8:0] rshift = 9'd248 - scale2;
    wire [3:0] lshift = scale2[3:0] - 4'd8;
    wire [63:0] round_pair = magnitude_sum >> (rshift[5:0]-1'b1);
    wire [63:0] rounded = (round_pair >> 1) + {63'd0,round_pair[0]};
    wire [63:0] aligned = scale2>=248 ? magnitude_sum << lshift :
                          rshift>42 ? 64'b0 : rounded;
    always @(posedge clk) begin
        if (!rst_n) begin
            partial<=0;
            v1<=0; v2<=0; valid<=0;
        end else begin
            v1<=take;
            b1<=block_end;
            l1<=row_end;
            scale1<=sum_scale;
            v2<=v1 && b1;
            if (v1) begin
                partial<=b1 ? 42'sd0 : added;
                block_sum<=added;
                scale2<=scale1;
                l2<=l1;
            end
            valid<=v2;
            last<=l2;
            value<=block_sum[41] ? -$signed(aligned) : $signed(aligned);
        end
    end
endmodule
