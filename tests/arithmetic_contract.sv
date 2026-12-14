// Compare against the original full-width arithmetic for all input bits,
// including both half ties, minimum negative values and slice boundaries.
module arithmetic_contract (
    input logic [95:0] value,
    input logic signed [66:0] weighted
);
    wire [66:0] magnitude = weighted[66] ? -weighted : weighted;
    wire [33:0] rounded = 34'((magnitude + 67'd1073741824) >> 31);
    wire [33:0] reference = weighted[66] ? -rounded : rounded;
    wire [34:0] split = ds_pkg::split_q24(weighted);
    always_comb begin
        assert(ds_pkg::negate96(value) == -value);
        assert(split[34:1] + {33'd0, split[0]} == reference);
    end
endmodule
