// Small local register file. Synchronous read returns the old value.

module ds_rf #(
    parameter integer Width = 32,
    parameter integer Depth = 64
) (
    input logic clk,
    input logic we,
    input logic re,
    input logic [$clog2(Depth)-1:0] wa,
    input logic [$clog2(Depth)-1:0] ra,
    input logic [Width-1:0] wd,
    output logic [Width-1:0] rd
);
    (* ram_style = "distributed" *) logic [Width-1:0] mem[0:Depth-1];
    always_ff @(posedge clk) begin
        if (we) mem[wa] <= wd;
        if (re) rd <= mem[ra];
    end
endmodule
