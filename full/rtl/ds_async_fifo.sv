// Parameterized dual-clock Gray-coded asynchronous FIFO for AXI CDC boundaries.
// Both local resets must come from the same asynchronously asserted hard
// reset. Soft recovery drains both FIFOs with their clocks running.
module ds_async_fifo #(
    parameter integer Width = 32,
    parameter integer AddrBits = 3
) (
    input  logic             wr_clk,
    input  logic             wr_rst_n,
    input  logic             wr_valid,
    output logic             wr_ready,
    input  logic [Width-1:0] wr_data,

    input  logic             rd_clk,
    input  logic             rd_rst_n,
    output logic             rd_valid,
    input  logic             rd_ready,
    output logic [Width-1:0] rd_data
);
    // Depth is a power of two, at least two words. Adding one depth
    // toggles the two most significant Gray bits, even at depth two.
    localparam logic [AddrBits:0] WrapMask = {2'b11, {(AddrBits-1){1'b0}}};

    logic [AddrBits:0] wr_bin, wr_gray;
    logic [AddrBits:0] rd_bin, rd_gray;

    (* ASYNC_REG = "TRUE" *) logic [AddrBits:0] rd_gray_s1, rd_gray_s2;
    (* ASYNC_REG = "TRUE" *) logic [AddrBits:0] wr_gray_s1, wr_gray_s2;

    wire wr_fire = wr_valid && wr_ready;
    wire rd_fire = rd_valid && rd_ready;

    wire [AddrBits:0] wr_bin_next = wr_bin + {{AddrBits{1'b0}}, wr_fire};
    wire [AddrBits:0] wr_gray_next = wr_bin_next ^ (wr_bin_next >> 1);
    wire [AddrBits:0] rd_bin_next = rd_bin + {{AddrBits{1'b0}}, rd_fire};
    wire [AddrBits:0] rd_gray_next = rd_bin_next ^ (rd_bin_next >> 1);

    logic wr_full, rd_empty;
    wire wr_full_next = wr_gray_next == (rd_gray_s2 ^ WrapMask);
    wire rd_empty_next = rd_gray_next == wr_gray_s2;

    assign wr_ready = !wr_full;
    assign rd_valid = !rd_empty;
    // Prefetch on empty-to-valid and when consuming a word with a successor.
    // Keep the read pointer on the offered word until the AXI handshake.
    wire fetch = !rd_empty_next && (rd_empty || rd_fire);
    ds_cdc_storage #(.Width(Width), .AddrBits(AddrBits)) payload (
        .wr_clk(wr_clk), .we(wr_fire), .wa(wr_bin[AddrBits-1:0]), .wd(wr_data),
        .rd_clk(rd_clk), .re(fetch), .ra(rd_bin_next[AddrBits-1:0]), .rd(rd_data)
    );

    always_ff @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            wr_bin <= 0;
            wr_gray <= 0;
            // Hold READY low until a local clock edge after reset release.
            wr_full <= 1'b1;
            rd_gray_s1 <= 0;
            rd_gray_s2 <= 0;
        end else begin
            rd_gray_s1 <= rd_gray;
            rd_gray_s2 <= rd_gray_s1;
            wr_bin <= wr_bin_next;
            wr_gray <= wr_gray_next;
            wr_full <= wr_full_next;
        end
    end

    always_ff @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            rd_bin <= 0;
            rd_gray <= 0;
            rd_empty <= 1'b1;
            wr_gray_s1 <= 0;
            wr_gray_s2 <= 0;
        end else begin
            wr_gray_s1 <= wr_gray;
            wr_gray_s2 <= wr_gray_s1;
            rd_bin <= rd_bin_next;
            rd_gray <= rd_gray_next;
            rd_empty <= rd_empty_next;
        end
    end
endmodule
