// Dual-port integration. Matrix payloads use independent AXI4 INCR bursts.
// CPU, scalar weights and scale reads retain their own AXI4-Lite interface.
module ds_soc_burst #(
    parameter bit Prefill = 0,
    parameter bit StackRam = 0,
    parameter bit ProbeStores = 1,
    parameter bit Line64 = 1,
    parameter integer Outstanding = 16,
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
    wire ram_valid, ram_instr, ram_ready, weight_valid, weight_ready;
    wire [34:0] ram_addr;
    wire [31:0] ram_wdata;
    wire [63:0] ram_rdata;
    wire [3:0] ram_strb;
    wire [5:0] weight_bytes;
    wire [47:0] weight_addr;
    wire [255:0] weight_data, burst_data;
    wire [63:0] lite_data;
    wire [34:0] weight_span;
    wire burst_ready, lite_ready, burst_idle, burst_fault;
    wire bulk=|weight_span;
    assign weight_ready=bulk ? burst_ready : lite_ready;
    assign weight_data=bulk ? burst_data : {192'd0,lite_data};
    wire [ 2:0] fault;
    wire core_halted, core_valid;
    wire [31:0] core_status;
    wire running, cfg_error, mapped, quiescent;
    wire [39:0] base, length;
    wire stream_mapped;
    wire [39:0] stream_base, stream_length;
    wire  bad = |fault || cfg_error || burst_fault;
    logic core_rst_n;
    wire [31:0] core_id, core_progress;
    wire held, core_ready;
    wire  clear = fault_clear && !held && quiescent && burst_idle && (bad || core_halted || trap);
    assign fault_irq = bad || (core_rst_n && (trap || (core_halted && |core_status)));
    assign halted = bad || (core_rst_n && core_halted);
    assign status=cfg_error ? 32'h306 : |fault ? (32'h300 | {29'b0,fault}) :
                  burst_fault ? 32'h307 : core_rst_n ? core_status : 32'd0;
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

    // The core still issues one logical weight request per cycle. Hold
    // each client's previous slot when the other client owns that port.
    wire lite_lookup = weight_valid && !bulk && issue;
    wire stream_lookup = weight_valid && bulk && issue;
    logic [7:0] last_lite_slot, last_stream_slot;
    always_ff @(posedge clk) begin
        if (!rst_n || clear) begin
            last_lite_slot <= 0;
            last_stream_slot <= 0;
        end else begin
            if (lite_lookup) last_lite_slot <= weight_addr[47:40];
            if (stream_lookup) last_stream_slot <= weight_addr[47:40];
        end
    end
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
        .slot(lite_lookup ? weight_addr[47:40] : last_lite_slot),
        .stream_slot(stream_lookup ? weight_addr[47:40] : last_stream_slot),
        .stream_mapped(stream_mapped),
        .stream_base(stream_base),
        .stream_length(stream_length),
        .mapped(mapped),
        .base(base),
        .length(length)
    );
    // Retain a four-byte control for matched same-RTL measurements.
    localparam integer ReadBits = Line64 ? 64 : 32;
    wire [ReadBits-1:0] fill_data = ReadBits'(ram_rdata >> (!Line64 && ram_addr[2] ? 32 : 0));
    ds_soc #(
        .Prefill(Prefill), .StackRam(StackRam), .Line64(Line64), .ProbeStores(ProbeStores),
        .CacheBits (CacheBits),
        .DenseLanes(32)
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
        .ram_rdata(fill_data),
        .weight_valid(weight_valid),
        .weight_ready(weight_ready),
        .weight_addr(weight_addr),
        .weight_span(weight_span),
        .weight_data(weight_data),
        .weight_bytes(weight_bytes),
        .token_id(core_id),
        .token_ready(core_ready),
        .progress(core_progress),
        .trap(trap)
    );
    ds_axi_stream #(.Outstanding(Outstanding)) prefetch (
        .clk(clk),.rst_n(rst_n),.clear(clear),.abort_stream(|fault || cfg_error),
        .stop_issue(core_halted || trap),
        .request(stream_lookup),.address(weight_addr),
        .span(weight_span),.size(weight_bytes),.mapped(stream_mapped),.base(stream_base),.length(stream_length),
        .ready(burst_ready),.data(burst_data),.fault(burst_fault),.idle(burst_idle),
        .araddr(w_axi_araddr),.arlen(w_axi_arlen),.arsize(w_axi_arsize),
        .arburst(w_axi_arburst),.arvalid(w_axi_arvalid),.arready(w_axi_arready),
        .rdata(w_axi_rdata),.rresp(w_axi_rresp),.rlast(w_axi_rlast),
        .rvalid(w_axi_rvalid),.rready(w_axi_rready));
    ds_axi_bridge memory (
        .clk(clk),
        .ram_valid(ram_valid && issue),
        .ram_ready(ram_ready),
        .ram_addr(ram_addr),
        .ram_instr(ram_instr),
        .ram_wdata(ram_wdata),
        .ram_strb(ram_strb),
        .ram_rdata(ram_rdata),
        .weight_valid(lite_lookup),
        .weight_ready(lite_ready),
        .weight_addr(weight_addr),
        .weight_data(lite_data),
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
