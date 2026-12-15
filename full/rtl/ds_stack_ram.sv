// Private, byte-masked CPU stack. A look-ahead is only a read hint.
// Writes require a real, accepted CPU request. A wrong or missing hint
// costs one synchronous read, never an access to external RAM.
module ds_stack_ram #(
    parameter integer IndexBits = 11
) (
    input logic clk, rst_n,
    input logic look_read,
    input logic [IndexBits-1:0] look_index,
    input logic valid,
    input logic [IndexBits-1:0] index,
    input logic [3:0] strb,
    input logic [31:0] wdata,
    output logic ready,
    output logic [31:0] rdata
);
    logic clearing, probed;
    logic [IndexBits-1:0] sweep, prior_index;
    wire store = valid && (|strb);
    wire hit = probed && prior_index == index;
    wire demand = valid && !store && !hit;
    wire reading = !store && (demand || look_read);
    wire [IndexBits-1:0] row = clearing ? sweep :
                              (store || demand) ? index : look_index;
    assign ready = rst_n && !clearing && valid && (store || hit);

    ds_sram_sp #(.Width(32), .WordBits(8), .Depth(1 << IndexBits)) words (
        .clk(clk), .en(rst_n && (clearing || store || reading)),
        .mask(clearing ? 4'hf : store ? strb : 4'h0),
        .addr(row), .wd(clearing ? 32'd0 : wdata), .rd(rdata)
    );

    // Sweep in parallel with the normal cache. Never expose uninitialized
    // SRAM bytes, including after a partial first store or soft restart.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            clearing <= 1;
            sweep <= 0;
            probed <= 0;
        end else if (clearing) begin
            sweep <= sweep+1'b1;
            if (&sweep) clearing <= 0;
        end else begin
            probed <= reading;
            if (reading) prior_index <= row;
        end
    end
endmodule
