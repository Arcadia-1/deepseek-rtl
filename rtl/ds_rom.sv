// Synchronous immutable coefficients. Synthesis must materialize the hex
// data in a ROM macro or constant logic. Uninitialized SRAM is unsuitable.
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
`ifdef DS_ROM_ROOT
    // Simulation builds can bind the source root once at compile time.
    // The stable relative File parameter remains part of the ASIC inventory.
    initial $readmemh({`DS_ROM_ROOT, "/", File}, mem);
`else
    initial $readmemh(File, mem);
`endif
    always_ff @(posedge clk) if (re) rd <= mem[ra];
endmodule
