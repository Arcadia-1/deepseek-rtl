// Dual-clock asynchronous AXI4-Read CDC bridge for the 256-bit weight port.
// Isolates the compute subsystem clock (core_clk) from an external memory
// controller/PHY clock (mem_clk) while preserving AXI4 payload stability.
module ds_axi_cdc #(
    parameter integer AddrBits = 3
) (
    input  logic         hard_rst_n,
    input  logic         core_clk,
    output logic         core_rst_n,
    input  logic         s_axi_arvalid,
    output logic         s_axi_arready,
    input  logic [ 39:0] s_axi_araddr,
    input  logic [  7:0] s_axi_arlen,
    input  logic [  2:0] s_axi_arsize,
    input  logic [  1:0] s_axi_arburst,
    output logic         s_axi_rvalid,
    input  logic         s_axi_rready,
    output logic [255:0] s_axi_rdata,
    output logic [  1:0] s_axi_rresp,
    output logic         s_axi_rlast,

    input  logic         mem_clk,
    output logic         mem_rst_n,
    output logic         m_axi_arvalid,
    input  logic         m_axi_arready,
    output logic [ 39:0] m_axi_araddr,
    output logic [  7:0] m_axi_arlen,
    output logic [  2:0] m_axi_arsize,
    output logic [  1:0] m_axi_arburst,
    input  logic         m_axi_rvalid,
    output logic         m_axi_rready,
    input  logic [255:0] m_axi_rdata,
    input  logic [  1:0] m_axi_rresp,
    input  logic         m_axi_rlast
);
    localparam integer ArWidth = 40 + 8 + 3 + 2;
    localparam integer RWidth = 256 + 2 + 1;

    // Reset the entire AXI link, including the two attached endpoints.
    // Never connect the SoC's internal fault/soft reset to hard_rst_n.
    (* ASYNC_REG = "TRUE" *) logic [1:0] core_release, mem_release;
    always_ff @(posedge core_clk or negedge hard_rst_n) begin
        if (!hard_rst_n) core_release <= 0;
        else core_release <= {core_release[0],1'b1};
    end
    always_ff @(posedge mem_clk or negedge hard_rst_n) begin
        if (!hard_rst_n) mem_release <= 0;
        else mem_release <= {mem_release[0],1'b1};
    end
    assign core_rst_n = core_release[1];
    assign mem_rst_n = mem_release[1];

    wire [ArWidth-1:0] ar_in = {s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst};
    wire [ArWidth-1:0] ar_out;
    assign {m_axi_araddr, m_axi_arlen, m_axi_arsize, m_axi_arburst} = ar_out;

    ds_async_fifo #(
        .Width   (ArWidth),
        .AddrBits(AddrBits)
    ) ar_fifo (
        .wr_clk  (core_clk),
        .wr_rst_n(core_rst_n),
        .wr_valid(s_axi_arvalid),
        .wr_ready(s_axi_arready),
        .wr_data (ar_in),
        .rd_clk  (mem_clk),
        .rd_rst_n(mem_rst_n),
        .rd_valid(m_axi_arvalid),
        .rd_ready(m_axi_arready),
        .rd_data (ar_out)
    );

    wire [RWidth-1:0] r_in = {m_axi_rdata, m_axi_rresp, m_axi_rlast};
    wire [RWidth-1:0] r_out;
    assign {s_axi_rdata, s_axi_rresp, s_axi_rlast} = r_out;

    ds_async_fifo #(
        .Width   (RWidth),
        .AddrBits(AddrBits)
    ) r_fifo (
        .wr_clk  (mem_clk),
        .wr_rst_n(mem_rst_n),
        .wr_valid(m_axi_rvalid),
        .wr_ready(m_axi_rready),
        .wr_data (r_in),
        .rd_clk  (core_clk),
        .rd_rst_n(core_rst_n),
        .rd_valid(s_axi_rvalid),
        .rd_ready(s_axi_rready),
        .rd_data (r_out)
    );
endmodule
