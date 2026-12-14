// Integration top. One external AXI4-Lite memory bus, no simulation dependencies.
module ds_soc_axi(
    input wire clk, resetn,
    output wire token_valid, input wire token_ready, output wire [31:0] token_id,
    output wire halted, output wire [31:0] status, progress, output wire trap,
    output wire [39:0] m_axi_awaddr, output wire [2:0] m_axi_awprot,
    output wire m_axi_awvalid, input wire m_axi_awready,
    output wire [63:0] m_axi_wdata, output wire [7:0] m_axi_wstrb,
    output wire m_axi_wvalid, input wire m_axi_wready,
    input wire [1:0] m_axi_bresp, input wire m_axi_bvalid, output wire m_axi_bready,
    output wire [39:0] m_axi_araddr, output wire [2:0] m_axi_arprot,
    output wire m_axi_arvalid, input wire m_axi_arready,
    input wire [63:0] m_axi_rdata, input wire [1:0] m_axi_rresp,
    input wire m_axi_rvalid, output wire m_axi_rready
);
    wire ram_valid, ram_ready, weight_valid, weight_ready;
    wire [34:0] ram_addr;
    wire [31:0] ram_wdata, ram_rdata;
    wire [3:0] ram_strb, weight_bytes;
    wire [47:0] weight_addr;
    wire [63:0] weight_data;
    wire [2:0] fault;
    wire core_halted, core_valid;
    wire [31:0] core_status;
    wire bad=|fault;
    assign halted=core_halted || bad;
    assign status=bad ? (32'h300 | {29'b0,fault}) : core_status;
    assign token_valid=core_valid && !bad;

    ds_soc core(.resetn(resetn && !bad),.halted(core_halted),.status(core_status),
                .token_valid(core_valid),.*);
    ds_axi_bridge memory(.*);
endmodule
