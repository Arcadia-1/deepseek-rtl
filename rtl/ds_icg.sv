// Glitch-free integrated clock gating (ICG) wrapper for coarse-grain block
// power management. Define DS_ICS55_ICG during ASIC mapping to bind a
// technology ICG cell while preserving a clean, latch-free behavioral model
// for simulation and generic synthesis.
module ds_icg (
    input  logic clk_i,
    input  logic en_i,
    input  logic test_en_i,
    output logic clk_o
);
`ifdef DS_ICS55_ICG
    // Technology-specific ICsprout55 ICG cell hook for #13/#32 binding.
    wire gate_en = en_i | test_en_i;
    ICG_CELL u_icg (
        .CK (clk_i),
        .E  (gate_en),
        .SE (test_en_i),
        .ECK(clk_o)
    );
`else
    logic en_q;
    always_ff @(negedge clk_i) begin
        en_q <= en_i | test_en_i;
    end
    assign clk_o = clk_i & en_q;
`endif
endmodule
