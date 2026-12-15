// One complete 32-element scale group per clock. Register the small signed
// product before the variable shift and each level of the reduction tree.
module ds_dot32 (
    input logic clk,
    input logic rst_n,
    input logic take,
    input logic shared,
    input logic row_end,
    input logic [255:0] x,
    input logic [255:0] w,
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
    wire [31:0] nan;
    logic signed [41:0] products[0:31];
    assign invalid   = |nan || sx == 255 || sw == 255;
    assign range_err = sum_scale > 259;
    for (genvar i = 0; i < 32; i = i + 1) begin : lane
        wire [7:0] a = x[i*8+:8];
        wire [7:0] b = w[i*8+:8];
        wire [3:0] c = w[i*4+:4];
        wire [3:0] ma = {|a[6:3], a[2:0]};
        wire [3:0] mb = shared ? {|b[6:3], b[2:0]} : e2m1_x2(c[2:0]);
        wire [3:0] ea = a[6:3] == 0 ? 0 : a[6:3] - 1'b1;
        wire [3:0] eb = shared ? (b[6:3] == 0 ? 4'd0 : b[6:3] - 1'b1) : 4'd8;
        wire [4:0] shift = {1'b0, ea} + {1'b0, eb};
        wire [7:0] prod = ma * mb;
        logic signed [8:0] small_product;
        logic [4:0] shift_q;
        assign nan[i] = (&a[6:0]) || (shared && (&b[6:0]));
        always_ff @(posedge clk) begin
            if (take) begin
                small_product <= (a[7] ^ (shared ? b[7] : c[3])) ?
                    -$signed({1'b0, prod}) : $signed({1'b0, prod});
                shift_q <= shift;
            end
            products[i] <= $signed({{33{small_product[8]}}, small_product}) <<< shift_q;
        end
    end
    logic signed [41:0] s16[0:15], s8[0:7], s4[0:3], s2[0:1], block_sum;
    logic [8:0] scales[0:7];
    logic [9:0] v, e;
    logic [41:0] absolute;
    logic negative, sign_q, sign_r;
    logic [63:0] shifted, aligned;
    logic increment;
    wire [8:0] rshift = 9'd248 - scales[7];
    wire [3:0] lshift = scales[7][3:0] - 4'd8;
    wire [41:0] half_units = absolute >> (rshift[5:0] - 1'b1);
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            v <= 0;
            e <= 0;
            valid <= 0;
            last <= 0;
        end else begin
            v <= {v[8:0], take};
            e <= {e[8:0], row_end};
            scales[0] <= sum_scale;
            for (integer i = 1; i < 8; i = i + 1) scales[i] <= scales[i-1];
            if (v[1])
                for (integer i = 0; i < 16; i = i + 1) s16[i] <= products[2*i] + products[2*i+1];
            if (v[2])
                for (integer i = 0; i < 8; i = i + 1) s8[i] <= s16[2*i] + s16[2*i+1];
            if (v[3])
                for (integer i = 0; i < 4; i = i + 1) s4[i] <= s8[2*i] + s8[2*i+1];
            if (v[4])
                for (integer i = 0; i < 2; i = i + 1) s2[i] <= s4[2*i] + s4[2*i+1];
            if (v[5]) block_sum <= s2[0] + s2[1];
            absolute <= block_sum[41] ? -block_sum : block_sum;
            negative <= block_sum[41];
            // Q24, ties away from zero. Each group rounds before the pair add.
            shifted <= scales[7] >= 248 ? {22'd0, absolute} << lshift :
                       rshift > 42 ? 64'd0 : {23'd0, half_units[41:1]};
            increment <= scales[7] < 248 && rshift <= 42 && half_units[0];
            sign_q <= negative;
            aligned <= shifted + {63'd0, increment};
            sign_r <= sign_q;
            valid <= v[9];
            last <= e[9];
            value <= sign_r ? ds_pkg::negate64(aligned) : aligned;
        end
    end
endmodule
