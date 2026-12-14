// One address, synchronous read or masked write. A write holds rd.
// The mask is active high, one bit per WordBits-wide slice.
module ds_sram_sp #(
    parameter integer Width = 128,
    parameter integer Depth = 1024,
    parameter integer WordBits = Width
) (
    input logic clk,
    input logic en,
    input logic [$clog2(Depth)-1:0] addr,
    input logic [Width/WordBits-1:0] mask,
    input logic [Width-1:0] wd,
    output logic [Width-1:0] rd
);
    logic [Width-1:0] mem[0:Depth-1];
`ifdef DS_CHECK_SRAM
    if ((Depth & (Depth-1)) != 0) begin : check_bounds
        always @(posedge clk)
            if (en && ($isunknown(addr) || int'(addr) >= Depth))
                $fatal(1, "%m enabled address %0d outside depth %0d", addr, Depth);
    end
`endif
    always_ff @(posedge clk) begin
        if (en) begin
            if (|mask) begin
                for (integer i = 0; i < Width/WordBits; i = i + 1)
                    if (mask[i]) mem[addr][WordBits*i+:WordBits] <= wd[WordBits*i+:WordBits];
            end else rd <= mem[addr];
        end
    end
endmodule
