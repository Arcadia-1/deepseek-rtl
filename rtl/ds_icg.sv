// A transparent-low enable holds the gate constant throughout each high
// pulse. Test enable follows the same timing contract as functional enable.
module ds_icg (
    input  logic clk_i,
    input  logic en_i,
    input  logic test_en_i,
    output logic clk_o
);
`ifdef DS_ICS55_ICG
    // The integration bundle must supply this adapter using its approved
    // library cell and pin mapping. A missing adapter fails elaboration.
    ds_ics55_icg u_icg (
        .clk_i(clk_i), .en_i(en_i), .test_en_i(test_en_i), .clk_o(clk_o)
    );
`else
    logic en_q;
    always_latch begin
        if (!clk_i) en_q = en_i | test_en_i;
    end
    assign clk_o = clk_i & en_q;
`endif
endmodule
