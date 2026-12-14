// Eight exact products/cycle. The two operand decoders use units of 2^-9.
// Four accepted beats share scales, so rounding occurs only once per 32 MACs.
module ds_dot8 (
    input logic clk,
    input logic rst_n,
    input logic take,
    input logic shared,
    input logic block_end,
    input logic row_end,
    input logic [63:0] x,
    input logic [63:0] w,
    input logic [7:0] sx,
    input logic [7:0] sw,
    output logic invalid,
    output logic range_err,
    output logic valid,
    output logic last,
    output logic signed [63:0] value
);
    function automatic [3:0] e2m1_x2(input [2:0] mag);
        case (mag)
            0: e2m1_x2 = 0;
            1: e2m1_x2 = 1;
            2: e2m1_x2 = 2;
            3: e2m1_x2 = 3;
            4: e2m1_x2 = 4;
            5: e2m1_x2 = 6;
            6: e2m1_x2 = 8;
            default: e2m1_x2 = 12;
        endcase
    endfunction

    wire [8:0] sum_scale = {1'b0, sx} + {1'b0, sw};
    wire [7:0] nan;
    logic signed [39:0] products[0:7];
    assign invalid   = |nan || sx == 255 || sw == 255;
    assign range_err = sum_scale > 259;
    for (genvar i = 0; i < 8; i = i + 1) begin : lane
        wire [7:0] a = x[i*8+:8];
        wire [7:0] b = w[i*8+:8];
        wire [3:0] c = w[i*4+:4];
        wire [3:0] ma = {|a[6:3], a[2:0]};
        wire [3:0] mb = shared ? {|b[6:3], b[2:0]} : e2m1_x2(c[2:0]);
        wire [3:0] ea = a[6:3] == 0 ? 0 : a[6:3] - 1'b1;
        wire [3:0] eb = shared ? (b[6:3] == 0 ? 4'd0 : b[6:3] - 1'b1) : 4'd8;
        wire [4:0] shift = {1'b0, ea} + {1'b0, eb};
        wire [7:0] prod = ma * mb;
        wire signed [39:0] magnitude = $signed({32'd0, prod} << shift);
        assign nan[i] = (&a[6:0]) || (shared && (&b[6:0]));
        always_ff @(posedge clk)
            if (take)
                products[i] <= (a[7] ^ (shared ? b[7] : c[3])) ? -magnitude : magnitude;
    end
    logic signed [39:0] pair_sum[0:3], beat_sum;
    logic [8:0] scale_p, scale_b;
    logic vp, bp, lp, vb, bb, lb;
    logic signed [41:0] partial, block_sum;
    logic [8:0] scale1, scale2;
    logic v1, b1, l1, v2, l2;
    wire signed [41:0] added = partial + {{2{beat_sum[39]}}, beat_sum};
    // Q24 result = integer * 2^(sx+sw-254-18+24). Round ties away from zero.
    wire [63:0] magnitude_sum = block_sum[41] ? {22'd0, -block_sum} : {22'd0, block_sum};
    wire [8:0] rshift = 9'd248 - scale2;
    wire [3:0] lshift = scale2[3:0] - 4'd8;
    wire [63:0] round_pair = magnitude_sum >> (rshift[5:0] - 1'b1);
    wire [63:0] rounded = (round_pair >> 1) + {63'd0, round_pair[0]};
    wire [63:0] aligned = scale2 >= 248 ? magnitude_sum << lshift : rshift > 42 ? 64'b0 : rounded;
    logic [63:0] shifted;
    logic sign_q, scaled_valid, scaled_last;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            partial <= 0;
            v1 <= 0;
            vp <= 0;
            vb <= 0;
            v2 <= 0;
            scaled_valid <= 0;
            valid <= 0;
            last <= 0;
        end else begin
            v1 <= take;
            b1 <= block_end;
            l1 <= row_end;
            scale1 <= sum_scale;
            vp <= v1;
            bp <= b1;
            lp <= l1;
            scale_p <= scale1;
            if (v1)
                for (integer j = 0; j < 4; j = j + 1)
                pair_sum[j] <= products[2*j] + products[2*j+1];
            vb <= vp;
            bb <= bp;
            lb <= lp;
            scale_b <= scale_p;
            if (vp) beat_sum <= (pair_sum[0] + pair_sum[1]) + (pair_sum[2] + pair_sum[3]);
            v2 <= vb && bb;
            if (vb) begin
                partial <= bb ? 42'sd0 : added;
                block_sum <= added;
                scale2 <= scale_b;
                l2 <= lb;
            end
            scaled_valid <= v2;
            scaled_last <= l2;
            shifted <= aligned;
            sign_q <= block_sum[41];
            valid <= scaled_valid;
            last <= scaled_last;
            value <= sign_q ? -$signed(shifted) : $signed(shifted);
        end
    end
endmodule
