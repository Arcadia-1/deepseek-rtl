// Synchronous immutable coefficients. Synthesis must materialize the hex
// data (FPGA init or constant logic), never infer uninitialized ASIC SRAM.
module ds_rom #(
    parameter integer Width = 36,
    parameter integer Depth = 4096,
    parameter logic [8*12-1:0] File = "rtl/gate.hex"
) (
    input logic clk,
    input logic re,
    input logic [$clog2(Depth)-1:0] ra,
    output logic [Width-1:0] rd
);
    logic [Width-1:0] mem[0:Depth-1];
    initial $readmemh(File, mem);
    always_ff @(posedge clk) if (re) rd <= mem[ra];
endmodule
