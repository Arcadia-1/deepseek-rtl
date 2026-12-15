// Convert an unsigned magnitude times 2^(base-127-30) to binary32.
// Preserve gradual underflow. An infinite result signals overflow upstream.
module ds_mix_round (
    input logic clk,
    input logic [31:0] magnitude,
    input logic signed [9:0] base,
    output logic [30:0] result
);
    wire [4:0] lead = 5'(ds_pkg::msb64({32'd0,magnitude}));
    logic [31:0] normalized;
    logic signed [9:0] exponent;
    logic [30:0] truncated;
    logic increment, overflow;
    // For a right shift of 32 the leading one is the guard bit.
    // For larger shifts the magnitude rounds to zero.
    wire [5:0] shift = exponent >= 1 ? 6'd0 :
                       exponent < -31 ? 6'd33 : 6'(10'sd1-exponent);
    wire [63:0] shifted = {normalized,32'd0} >> shift;
    always_ff @(posedge clk) begin
        normalized <= magnitude << (5'd31-lead);
        exponent <= base + $signed({5'd0,lead}) - 10'sd30;

        truncated <= {shifted[63] ? exponent[7:0] : 8'd0, shifted[62:40]};
        increment <= shifted[39] && (shifted[40] || (|shifted[38:0]));
        overflow <= exponent > 254 && normalized!=0;

        result <= overflow ? 31'h7f800000 : truncated + {30'd0,increment};
    end
endmodule
