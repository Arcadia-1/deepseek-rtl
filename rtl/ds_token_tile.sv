// Outer product over Tokens activation rows and one common weight row.
// take consumes ONE weight packet for all rows. Row boundaries are shared.
// Callers group tokens by matrix / expert before issuing the first packet.
module ds_token_tile #(
    parameter integer Tokens = 1
) (
    input logic clk, rst_n, take, shared, paired, row_end,
    input logic [Tokens*512-1:0] x,
    input logic [Tokens*16-1:0] sx,
    input logic [255:0] w,
    input logic [15:0] sw,
    output logic invalid, range_err, valid,
    output logic [Tokens*64-1:0] projection
);
    wire [Tokens-1:0] bad, overflow, complete;
    assign invalid = |bad;
    assign range_err = |overflow;
    assign valid = &complete;
    for (genvar t = 0; t < Tokens; t = t + 1) begin : token
        wire v0, v1, e0, unused_e1, bad0, bad1, range0, range1;
        wire signed [63:0] low, high;
        ds_dot32 first (
            .clk(clk), .rst_n(rst_n), .take(take), .shared(shared),
            .row_end(row_end), .x(x[512*t+:256]), .w(w),
            .sx(sx[16*t+:8]), .sw(sw[7:0]), .invalid(bad0), .range_err(range0),
            .valid(v0), .last(e0), .value(low)
        );
        ds_dot32 second (
            .clk(clk), .rst_n(rst_n), .take(take && paired), .shared(1'b0),
            .row_end(row_end), .x(x[512*t+256+:256]), .w({128'd0, w[255:128]}),
            .sx(sx[16*t+8+:8]), .sw(sw[15:8]), .invalid(bad1), .range_err(range1),
            .valid(v1), .last(unused_e1), .value(high)
        );
        assign bad[t] = bad0 || (paired && bad1);
        assign overflow[t] = range0 || (paired && range1);
        logic pair_valid, pair_last;
        logic signed [63:0] pair_value, acc;
        wire signed [63:0] sum = acc + pair_value;
        always_ff @(posedge clk) begin
            pair_valid <= rst_n && v0;
            pair_last <= e0;
            if (v0) pair_value <= low + (v1 ? high : 64'sd0);
            if (!rst_n) acc <= 0;
            else if (pair_valid) acc <= pair_last ? 64'sd0 : sum;
        end
        assign projection[64*t+:64] = sum;
        assign complete[t] = pair_valid && pair_last;
    end
endmodule
