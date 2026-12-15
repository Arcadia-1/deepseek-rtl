// Dedicated 1R1W storage with independent clocks. Read data is registered
// and held while disabled. FIFO pointers prevent same-address collisions.
module ds_cdc_storage #(
    parameter integer Width = 32,
    parameter integer AddrBits = 3
) (
    input logic wr_clk, we,
    input logic [AddrBits-1:0] wa,
    input logic [Width-1:0] wd,
    input logic rd_clk, re,
    input logic [AddrBits-1:0] ra,
    output logic [Width-1:0] rd
);
    logic [Width-1:0] mem[0:(1 << AddrBits)-1];
    always_ff @(posedge wr_clk) if (we) mem[wa] <= wd;
    always_ff @(posedge rd_clk) if (re) rd <= mem[ra];
endmodule
