// One synchronous read port, one independent write port. Read before write.
// Clients never consume a colliding read. Keep memory contents across reset.
module ds_sram_dp #(
    parameter integer Width = 32,
    parameter integer Depth = 512
) (
    input logic clk,
    input logic we,
    input logic re,
    input logic [$clog2(Depth)-1:0] wa,
    input logic [$clog2(Depth)-1:0] ra,
    input logic [Width-1:0] wd,
    output logic [Width-1:0] rd
);
    logic [Width-1:0] mem[0:Depth-1];
    always_ff @(posedge clk) begin
        if (we) mem[wa] <= wd;
        if (re) rd <= mem[ra];
    end
endmodule
