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
    // A Q24 magnitude of 16 already selects the discarded negative tail.
    // Saturate larger magnitudes before rounding. The low 29 bits alone
    // would alias -32 to zero, so check the exact negative boundary too.
    function automatic [28:0] magnitude(input signed [63:0] x);
        logic overflow;
        begin
            overflow = x[63] ? !(&x[62:29]) || x[28:0]==0 : |x[62:29];
            magnitude = overflow ? 29'd268435456 : x[63] ? -x[28:0] : x[28:0];
        end
    endfunction
    function automatic [24:0] round_q20(input [28:3] m);
        round_q20 = m[28:4] + {24'd0,m[3]};
    endfunction
    wire [28:0] gm = magnitude(gate);
    wire [28:0] um = magnitude(up);
    wire [28:0] clipped = !gate[63] && gm>167772160 ? 29'd167772160 : gm;
    logic [28:3] gate_mag, up_mag;
    logic gate_neg, up_neg;
    wire [24:0] abs_q = round_q20(gate_mag);
    wire signed [24:0] up_abs = $signed(round_q20(up_mag));
    logic [15:0] alpha0, alpha1, alpha2, alpha3;
    // SiLU(x) = ReLU(x) - |x|/(1+exp(|x|)). 1/64 segments over [0,16).
    wire [33:0] segment;
    logic [4:0] pipeline;
    ds_rom #(
        .Width(34),
        .Depth(1024),
        .File ("rtl/silu.hex")
    ) coeff (
        .clk(clk),
        .re (pipeline[0]),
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
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pipeline <= 0;
            valid <= 0;
        end else begin
            pipeline <= {pipeline[3:0], start};
            valid <= pipeline[4];
        end
        if (start) begin
            gate_mag <= 26'(clipped >> 3);
            up_mag <= um>167772160 ? 26'd20971520 : um[28:3];
            gate_neg <= gate[63];
            up_neg <= up[63];
            alpha0 <= alpha;
        end
        if (pipeline[0]) begin
            fraction <= abs_q[13:0];
            tail <= gate_mag[28] || abs_q[24];
            relu_q <= gate_neg ? 25'sd0 : $signed(abs_q);
            up_q <= up_neg ? -up_abs : up_abs;
            alpha1 <= alpha0;
        end
        if (pipeline[1]) begin
            silu <= tail ? 25'sd0 : relu_q - correction;
            up_d <= up_q;
            alpha2 <= alpha1;
        end
        if (pipeline[2]) begin
            gated <= silu * up_d;
            alpha3 <= alpha2;
        end
        if (pipeline[3]) weighted <= gated * $signed({1'b0, alpha3});
        if (pipeline[4]) result <= weighted[66] ? -$signed(q24) : $signed(q24);
    end
endmodule
