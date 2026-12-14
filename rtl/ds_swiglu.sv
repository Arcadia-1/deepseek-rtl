// Both input projections are signed Q40.24. Only the gate upper bound
// is clipped, as in Expert.forward. Alpha is applied BEFORE the W2 GEMV.
module ds_swiglu (
    input logic clk,
    input logic rst_n,
    input logic start,
    input logic signed [63:0] gate,
    input logic signed [63:0] up,
    input logic [15:0] alpha,
    output logic valid,
    output logic signed [33:0] result
);
    function automatic signed [24:0] clip_q20(input signed [63:0] x);
        logic [63:0] m;
        logic [24:0] q;
        begin
            m = x[63] ? -x : x;
            q = (m >= 64'd167772160) ? 25'd10485760 : m[28:4] + {24'd0, m[3]};
            clip_q20 = x[63] ? -$signed(q) : $signed(q);
        end
    endfunction
    // SiLU(x) = ReLU(x) - |x|/(1+exp(|x|)). 1/64 segments over [0,16).
    // For x < -16 the tail is discarded, not clipped to -10.
    wire [63:0] gm = gate[63] ? -gate : gate;
    wire [63:0] clipped = !gate[63] && gm > 167772160 ? 64'd167772160 : gm;
    wire [24:0] abs_q = clipped[28:4] + {24'd0, clipped[3]};
    wire [33:0] segment;
    ds_rom #(
        .Width(34),
        .Depth(1024),
        .File ("rtl/silu.hex")
    ) coeff (
        .clk(clk),
        .re (start),
        .ra (abs_q[23:14]),
        .rd (segment)
    );
    logic [13:0] fraction;
    logic tail;
    logic signed [24:0] relu_q, up_q, silu, up_d;
    wire signed [29:0] interp = $signed(segment[14:0]) * $signed({1'b0, fraction});
    wire signed [24:0] delta = 25'((interp + 30'sd8192) >>> 14);
    wire signed [24:0] correction = $signed({6'b0, segment[33:15]}) + delta;
    logic signed [49:0] gated;
    logic signed [66:0] weighted;
    wire [66:0] mag = weighted[66] ? -weighted : weighted;
    wire [33:0] q24 = 34'((mag + 67'd1073741824) >> 31);
    logic [3:0] pipeline;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pipeline <= 0;
            valid <= 0;
        end else begin
            pipeline <= {pipeline[2:0], start};
            valid <= pipeline[3];
        end
        if (start) begin
            fraction <= abs_q[13:0];
            tail <= clipped >= 268435456 || abs_q[24];
            relu_q <= gate[63] ? 25'sd0 : clip_q20(gate);
            up_q <= clip_q20(up);
        end
        if (pipeline[0]) begin
            silu <= tail ? 25'sd0 : relu_q - correction;
            up_d <= up_q;
        end
        if (pipeline[1]) gated <= silu * up_d;
        if (pipeline[2]) weighted <= gated * $signed({1'b0, alpha});
        if (pipeline[3]) result <= weighted[66] ? -$signed(q24) : $signed(q24);
    end
endmodule
