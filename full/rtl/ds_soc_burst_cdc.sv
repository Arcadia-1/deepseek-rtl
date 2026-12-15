// Optional ASIC boundary. Host, tokens and AXI4-Lite stay on core_clk.
// Only the AXI4 weight reader crosses into mem_clk.
module ds_soc_burst_cdc #(
    parameter bit Prefill = 0,
    parameter bit StackRam = 0,
    parameter integer Outstanding = 16,
    parameter integer AddrBits = 3
) (
    input logic core_clk, mem_clk, hard_rst_n,
    output logic core_rst_n, mem_rst_n,
    input logic cfg_valid, cfg_run, fault_clear,
    input logic [7:0] cfg_data,
    output logic cfg_ready, fault_irq, token_valid,
    input logic token_ready,
    output logic [31:0] token_id,
    output logic halted,
    output logic [31:0] status, progress,
    output logic trap,
    output logic [39:0] m_axi_awaddr,
    output logic [2:0] m_axi_awprot,
    output logic m_axi_awvalid,
    input logic m_axi_awready,
    output logic [63:0] m_axi_wdata,
    output logic [7:0] m_axi_wstrb,
    output logic m_axi_wvalid,
    input logic m_axi_wready,
    input logic [1:0] m_axi_bresp,
    input logic m_axi_bvalid,
    output logic m_axi_bready,
    output logic [39:0] m_axi_araddr,
    output logic [2:0] m_axi_arprot,
    output logic m_axi_arvalid,
    input logic m_axi_arready,
    input logic [63:0] m_axi_rdata,
    input logic [1:0] m_axi_rresp,
    input logic m_axi_rvalid,
    output logic m_axi_rready,
    output logic [39:0] w_axi_araddr,
    output logic [7:0] w_axi_arlen,
    output logic [2:0] w_axi_arsize,
    output logic [1:0] w_axi_arburst,
    output logic w_axi_arvalid,
    input logic w_axi_arready,
    input logic [255:0] w_axi_rdata,
    input logic [1:0] w_axi_rresp,
    input logic w_axi_rlast, w_axi_rvalid,
    output logic w_axi_rready
);
    wire [39:0] addr;
    wire [7:0] len;
    wire [2:0] size;
    wire [1:0] burst, resp;
    wire [255:0] data;
    wire arvalid, arready, rvalid, rready, last;

    ds_soc_burst #(
        .Prefill(Prefill), .StackRam(StackRam), .Outstanding(Outstanding)
    ) soc (
        .clk(core_clk), .rst_n(core_rst_n),
        .w_axi_araddr(addr), .w_axi_arlen(len), .w_axi_arsize(size),
        .w_axi_arburst(burst), .w_axi_arvalid(arvalid), .w_axi_arready(arready),
        .w_axi_rdata(data), .w_axi_rresp(resp), .w_axi_rlast(last),
        .w_axi_rvalid(rvalid), .w_axi_rready(rready),
        .*
    );

    ds_axi_cdc #(.AddrBits(AddrBits)) weights (
        .hard_rst_n(hard_rst_n),
        .core_clk(core_clk), .core_rst_n(core_rst_n),
        .mem_clk(mem_clk), .mem_rst_n(mem_rst_n),
        .s_axi_araddr(addr), .s_axi_arlen(len), .s_axi_arsize(size),
        .s_axi_arburst(burst), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(data), .s_axi_rresp(resp), .s_axi_rlast(last),
        .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .m_axi_araddr(w_axi_araddr), .m_axi_arlen(w_axi_arlen),
        .m_axi_arsize(w_axi_arsize), .m_axi_arburst(w_axi_arburst),
        .m_axi_arvalid(w_axi_arvalid), .m_axi_arready(w_axi_arready),
        .m_axi_rdata(w_axi_rdata), .m_axi_rresp(w_axi_rresp), .m_axi_rlast(w_axi_rlast),
        .m_axi_rvalid(w_axi_rvalid), .m_axi_rready(w_axi_rready)
    );
endmodule
