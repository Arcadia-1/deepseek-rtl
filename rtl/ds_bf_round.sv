// Q40.24 to BF16, RNE. A sample accepted at edge N appears at N+4.
// The high bit of the discarded field is guard. All lower bits form sticky.
module ds_bf_round (
    input logic clk,
    input logic rst_n,
    input logic take,
    input logic signed [63:0] number,
    output logic valid,
    output logic signed [63:0] rounded,
    output logic [15:0] bf16
);
    logic [3:0] pipe, sign_pipe;
    logic [63:0] mag, aligned, restored;
    logic [5:0] lead, exp_q;
    logic [15:0] encoding, delayed;
    wire [5:0] pos = ds_pkg::msb64(mag);
    wire inc = aligned[55] && (|aligned[54:0] || aligned[56]);
    wire [8:0] mant = {1'b0, aligned[63:56]} + {8'd0, inc};
    logic [8:0] sig;
    // Positive 2^39 is the only BF16 rounding result outside signed Q40.24.
    // Clamp both outputs to the largest common positive representation.
    wire saturate = !sign_pipe[1] && lead==62 && mant[8];
    wire [7:0] exponent = 8'd103 + {2'b0, lead} + {7'b0, mant[8]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pipe  <= 0;
            valid <= 0;
        end else begin
            pipe  <= {pipe[2:0], take};
            valid <= pipe[3];
        end
        sign_pipe <= {sign_pipe[2:0], number[63]};
        if (take) mag <= number[63] ? ds_pkg::negate64(number) : number;
        if (pipe[0]) begin
            lead <= pos;
            aligned <= mag << (6'd63 - pos);
        end
        if (pipe[1]) begin
            sig <= saturate ? 9'd255 : mant;
            exp_q <= lead;
            encoding <= aligned == 0 ? 0 : saturate ? 16'h52ff :
                        {sign_pipe[1], exponent, mant[6:0]};
        end
        if (pipe[2]) begin
            restored<=exp_q>=7 ? {55'd0,sig}<<(exp_q-6'd7) : {55'd0,sig}>>(6'd7-exp_q);
            delayed <= encoding;
        end
        if (pipe[3]) bf16 <= delayed;
        if (pipe[3]) rounded <= sign_pipe[3] ? ds_pkg::negate64(restored) : restored;
    end
endmodule
