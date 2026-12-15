// Integration top. One external AXI4-Lite memory bus, no simulation dependencies.
module ds_soc_axi #(
    parameter integer CacheBits  = ds_pkg::CacheIndexBits
) (
    input logic clk,
    input logic rst_n,
    input logic cfg_valid,
    input logic cfg_run,
    input logic fault_clear,
    input logic [7:0] cfg_data,
    output logic cfg_ready,
    output logic fault_irq,
    output logic token_valid,
    input logic token_ready,
    output logic [31:0] token_id,
    output logic halted,
    output logic [31:0] status,
    output logic [31:0] progress,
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
    output logic m_axi_rready
);
    wire ram_valid, ram_instr, ram_ready, weight_valid, weight_ready;
    wire [34:0] ram_addr;
    wire [31:0] ram_wdata;
    wire [63:0] ram_rdata;
    wire [3:0] ram_strb;
    wire [5:0] weight_bytes;
    wire [47:0] weight_addr;
    wire [63:0] weight_data;
    wire [ 2:0] fault;
    wire core_halted, core_valid;
    wire [31:0] core_status;
    wire running, cfg_error, mapped, quiescent;
    wire [39:0] base, length;
    wire  bad = |fault || cfg_error;
    logic core_rst_n;
    wire [31:0] core_id, core_progress;
    wire held, core_ready;
    wire  clear = fault_clear && !held && quiescent && (bad || core_halted || trap);
    assign fault_irq = bad || (core_rst_n && (trap || (core_halted && |core_status)));
    assign halted = bad || (core_rst_n && core_halted);
    assign status=cfg_error ? 32'h306 : |fault ? (32'h300 | {29'b0,fault}) :
                  core_rst_n ? core_status : 32'd0;
    wire issue = core_rst_n && !bad && !core_halted && !trap;
    ds_host_output host (
        .clk(clk), .rst_n(rst_n), .clear(clear), .core_rst_n(core_rst_n), .issue(issue),
        .core_id(core_id), .core_progress(core_progress), .core_valid(core_valid),
        .core_ready(core_ready), .held(held),
        .token_id(token_id), .token_valid(token_valid), .token_ready(token_ready),
        .progress(progress)
    );
    // Synchronous reset input. Register distribution, including soft restart.
    always_ff @(posedge clk) core_rst_n <= rst_n && running && !bad && !clear;

    ds_weight_map translation (
        .clk(clk),
        .rst_n(rst_n),
        .clear(clear),
        .cfg_valid(cfg_valid),
        .cfg_run(cfg_run),
        .cfg_ready(cfg_ready),
        .cfg_data(cfg_data),
        .running(running),
        .cfg_error(cfg_error),
        .slot(weight_addr[47:40]),
        .stream_slot(8'd0),
        .stream_mapped(),
        .stream_base(),
        .stream_length(),
        .mapped(mapped),
        .base(base),
        .length(length)
    );
    ds_soc #(
        .Line64(1'b1),
        .CacheBits (CacheBits),
        .DenseLanes(8)
    ) core (
        .rst_n(rst_n && core_rst_n),
        .halted(core_halted),
        .status(core_status),
        .token_valid(core_valid),
        .clk(clk),
        .ram_valid(ram_valid),
        .ram_ready(ram_ready),
        .ram_addr(ram_addr),
        .ram_instr(ram_instr),
        .ram_wdata(ram_wdata),
        .ram_strb(ram_strb),
        .ram_rdata(ram_rdata),
        .weight_valid(weight_valid),
        .weight_ready(weight_ready),
        .weight_addr(weight_addr),
        .weight_span(),
        .weight_data(weight_data),
        .weight_bytes(weight_bytes),
        .token_id(core_id),
        .token_ready(core_ready),
        .progress(core_progress),
        .trap(trap)
    );
    ds_axi_bridge memory (
        .clk(clk),
        .ram_valid(ram_valid && issue),
        .ram_ready(ram_ready),
        .ram_addr(ram_addr),
        .ram_instr(ram_instr),
        .ram_wdata(ram_wdata),
        .ram_strb(ram_strb),
        .ram_rdata(ram_rdata),
        .weight_valid(weight_valid && issue),
        .weight_ready(weight_ready),
        .weight_addr(weight_addr),
        .weight_data(weight_data),
        .weight_bytes(weight_bytes[3:0]),
        .rst_n(rst_n),
        .clear(clear),
        .quiescent(quiescent),
        .stop_issue(!issue),
        .mapped(mapped),
        .base(base),
        .length(length),
        .fault(fault),
        .m_axi_awaddr(m_axi_awaddr),
        .m_axi_awprot(m_axi_awprot),
        .m_axi_awvalid(m_axi_awvalid),
        .m_axi_awready(m_axi_awready),
        .m_axi_wdata(m_axi_wdata),
        .m_axi_wstrb(m_axi_wstrb),
        .m_axi_wvalid(m_axi_wvalid),
        .m_axi_wready(m_axi_wready),
        .m_axi_bresp(m_axi_bresp),
        .m_axi_bvalid(m_axi_bvalid),
        .m_axi_bready(m_axi_bready),
        .m_axi_araddr(m_axi_araddr),
        .m_axi_arprot(m_axi_arprot),
        .m_axi_arvalid(m_axi_arvalid),
        .m_axi_arready(m_axi_arready),
        .m_axi_rdata(m_axi_rdata),
        .m_axi_rresp(m_axi_rresp),
        .m_axi_rvalid(m_axi_rvalid),
        .m_axi_rready(m_axi_rready)
    );
endmodule
