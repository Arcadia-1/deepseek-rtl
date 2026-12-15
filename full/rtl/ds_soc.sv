// Firmware-driven token-to-token SoC. Both buses complete when valid && ready.
// RAM stores are 32-bit with byte strobes. AXI reads return aligned 64-bit
// lines. Weights use an unaligned 64-bit or 256-bit
// read port, address = {safetensors shard ordinal [7:0], byte offset [39:0]}.
module ds_soc #(
    parameter bit Prefill = 0,
    parameter bit StackRam = 0,
    parameter bit Line64 = 0,
    parameter bit ProbeStores = 1,
    parameter integer CacheBits  = ds_pkg::CacheIndexBits,
    parameter integer DenseLanes = ds_pkg::DenseLanes
) (
    input logic clk,
    input logic rst_n,
    output logic ram_valid, ram_instr,
    input logic ram_ready,
    output logic [34:0] ram_addr,
    output logic [31:0] ram_wdata,
    output logic [3:0] ram_strb,
    input logic [(Line64 ? 64 : 32)-1:0] ram_rdata,
    output logic weight_valid,
    input logic weight_ready,
    output logic [5:0] weight_bytes,
    output logic [34:0] weight_span,
    output logic [47:0] weight_addr,
    input logic [DenseLanes*8-1:0] weight_data,
    output logic token_valid,
    input logic token_ready,
    output logic [31:0] token_id,
    output logic halted,
    output logic [31:0] status,
    output logic [31:0] progress,
    output logic trap
);
    wire cpu_valid, cpu_instr, ack, look_read, look_write, mem_ack;
    wire [31:0] look_addr, mem_data;
    wire [31:0] cpu_addr, cpu_wdata, cpu_rdata;
    wire [3:0] cpu_strb;
    picorv32 #(
        .PROGADDR_RESET(32'h10000),
        .STACKADDR(32'h03fffff0),
        .ENABLE_FAST_MUL(1),
        .COMPRESSED_ISA(1),
        .ENABLE_DIV(1),
        .BARREL_SHIFTER(1),
        .ENABLE_COUNTERS(0),
        .ENABLE_COUNTERS64(0),
        .REGS_INIT_ZERO(1)
    ) cpu (
        .clk(clk),
        .resetn(rst_n),
        .trap(trap),
        .mem_valid(cpu_valid),
        .mem_instr(cpu_instr),
        .mem_ready(ack),
        .mem_addr(cpu_addr),
        .mem_wdata(cpu_wdata),
        .mem_wstrb(cpu_strb),
        .mem_rdata(cpu_rdata),
        .mem_la_read(look_read),
        .mem_la_write(look_write),
        .mem_la_addr(look_addr),
        .irq(32'b0),
        .pcpi_wr(1'b0),
        .pcpi_rd(32'b0),
        .pcpi_wait(1'b0),
        .pcpi_ready(1'b0)
    );
    wire mbusy, dbusy, mreq, dreq, dvalid, dfault, cmd_ready;
    // Fence the failing cycle as well as all later cycles. A posted AXI
    // command is owned by the bridge and can still drain independently.
    wire reject = dfault && !dbusy;
    wire tile_busy, tile_fault, tile_push, tile_start, tile_consume;
    wire [15:0] tile_x;
    wire tile_valid;
    wire [34:0] tile_addr;
    wire [31:0] tile_wdata;
    wire [3:0] tile_strb;
    wire mix_fault;
    wire [31:0] dot_result;
    wire active = rst_n && !halted && !trap && !reject && !tile_fault && !mix_fault;
    wire cpu_owns = active && !tile_busy;
    // The RAM bridge samples this hint only for the selected read. Posted
    // writes can drain during instruction fetch. DMA reads are always data.
    assign ram_instr = cpu_owns && cpu_instr && !(|ram_strb);
    localparam bit Wide = DenseLanes == 32;
    localparam bit HaveTile = Prefill && Line64 && Wide;
    localparam integer ScaleBits = Wide ? 16 : 8;
    wire stores_empty, cache_valid, cache_ready;
    logic [6:0] bank;
    wire [34:0] physical = cpu_addr[31:28] == 4'h1 ? {bank, cpu_addr[27:0]} : {3'd0, cpu_addr};
    // [0x03ffe000,0x04000000) is CPU-private when enabled. Decode after
    // translation so the bank-zero aperture cannot bypass the private copy.
    localparam logic [34:0] StackBase = 35'h003ffe000;
    wire stack_select = StackRam && physical[34:13] == StackBase[34:13];
    wire stack_hint = StackRam && look_addr[31:13] == StackBase[31:13];
    wire stack_ack;
    wire [31:0] stack_data;
    if (StackRam) begin : private_stack
        ds_stack_ram ram (
            .clk(clk), .rst_n(rst_n),
            .look_read(cpu_owns && look_read && stack_hint),
            .look_index(look_addr[12:2]),
            .valid(cpu_owns && cpu_valid && stack_select),
            .index(physical[12:2]), .strb(cpu_strb), .wdata(cpu_wdata),
            .ready(stack_ack), .rdata(stack_data)
        );
    end else begin : external_stack
        assign stack_ack = 0;
        assign stack_data = 0;
    end
    // Check the entire request before any effect, including a destructive
    // result read. A bad access must never wait for the selected port.
    wire fenced = cpu_owns && stores_empty && cpu_valid;
    wire mmio = fenced && cpu_addr[31:30] == 2'b01;
    wire [5:0] port = cpu_addr[7:2];
    wire store = |cpu_strb;
    wire free_bus = !mbusy && !dbusy;
    wire bad_port = cpu_instr || (|cpu_addr[29:8]) ||
                    !ds_pkg::valid_mmio_port(port, store, Wide, HaveTile);
    wire moe_read = port == ds_pkg::ExpertId || port == ds_pkg::MoeResult;
    // Only a result read can retire a dense row. Waiting for free_bus
    // instead holds the sole CPU that could consume that row.
    wire blocked_by_dense = dbusy && port != ds_pkg::DenseResult && !moe_read;
    wire no_producer = (port == ds_pkg::DenseResult && !dbusy) ||
                       (moe_read && cmd_ready);
    wire bad_order, is_shared;
    wire bad_command = bad_order || (store && port == ds_pkg::GateTable && cmd_ready) ||
                       (store && port == ds_pkg::HaltPort && !cmd_ready && cpu_wdata == 0);
    wire partial = store && !(&cpu_strb);
    wire io_fault = mmio && (bad_port || partial || blocked_by_dense || no_producer || bad_command);
    wire weight_fault = fenced && cpu_addr[31] && (store || dbusy);
    wire io = mmio && !io_fault;
    wire wr = io && store;
    wire rd = io && !store;
    ds_cpu_cache #(
        .IndexBits(CacheBits), .Line64(Line64)
    ) cache (
        .clk(clk),
        .rst_n(rst_n),
        .invalidate(tile_busy && tile_valid && ram_ready && (|tile_strb)),
        .invalidate_index(tile_addr[CacheBits+1:2]),
        .look_read(cpu_owns && look_read && !stack_hint),
        .look_store(cpu_owns && Line64 && ProbeStores && look_write && !stack_hint && look_addr[31:30]==0),
        .look_index(look_addr[CacheBits+1:2]),
        .cpu_valid(cpu_owns && cpu_valid && !stack_select && cpu_addr[31:30] == 0),
        .physical_word(physical[34:2]),
        .strb(cpu_strb),
        .wdata(cpu_wdata),
        .cpu_ready(mem_ack),
        .cpu_data(mem_data),
        .ram_valid(cache_valid),
        .ram_ready(cache_ready),
        .ram_rdata(ram_rdata)
    );
    if (Wide) begin : posted
        wire normal_valid;
        wire [34:0] normal_addr;
        wire [31:0] normal_wdata;
        wire [3:0] normal_strb;
        assign ram_valid = tile_busy ? tile_valid : normal_valid;
        assign ram_addr  = tile_busy ? tile_addr : normal_addr;
        assign ram_wdata = tile_busy ? tile_wdata : normal_wdata;
        assign ram_strb  = tile_busy ? tile_strb : normal_strb;
        ds_store_queue writes (
            .clk(clk), .rst_n(rst_n), .active(cpu_owns),
            .valid(cache_valid), .ready(cache_ready), .empty(stores_empty),
            .addr(physical), .wdata(cpu_wdata), .strb(cpu_strb),
            .ram_valid(normal_valid), .ram_ready(ram_ready), .ram_addr(normal_addr),
            .ram_wdata(normal_wdata), .ram_strb(normal_strb)
        );
    end else begin : blocking
        assign stores_empty = 1'b1;
        assign cache_ready = ram_ready;
        assign ram_valid = cache_valid;
        assign ram_addr = physical;
        assign ram_wdata = cpu_wdata;
        assign ram_strb = cpu_strb;
    end
    // Commit a token only after the external receiver accepted it.
    logic token_ack;
    assign token_valid = wr && free_bus && port == ds_pkg::TokenPort && !token_ack;
    assign token_id = cpu_wdata;
    logic [16:0] page;
    logic [47:0] base[0:5];
    logic [15:0] dense_width;
    logic [17:0] dense_rows;
    logic [1:0] fmt;
    logic [15:0] hidden_width, ffn_width;
    logic [31:0] head_word;
    logic [7:0] host_scale;
    wire [47:0] dma_addr, dense_addr, gain_addr;
    wire gain_valid;
    wire [5:0] mbytes;
    wire [5:0] dbytes;
    wire [34:0] mspan, dspan;
    assign weight_span = mbusy ? mspan : dbusy ? dspan : 0;
    assign weight_bytes = mbusy ? mbytes : dbusy ? dbytes : gain_valid ? 6'd8 : 6'd4;
    wire [31:0] dense_result;
    logic scalar_ack;
    logic [31:0] scalar_data;
    wire scalar = fenced && cpu_addr[31] && !store && free_bus && !scalar_ack;
    // A mix launch requires free_bus. The CPU remains fenced until
    // completion, so gain reads own the scalar Lite path exclusively.
    assign weight_valid = active && (mreq || dreq || gain_valid || scalar);
    assign weight_addr  = mbusy ? dma_addr : dbusy ? dense_addr :
                          gain_valid ? gain_addr : {page, cpu_addr[30:0]};
    ds_dense #(
        .Lanes(DenseLanes)
    ) dense (
        .clk(clk),
        .rst_n(rst_n),
        .push(tile_push || (wr && port == ds_pkg::DensePush && free_bus)),
        .start(tile_start || (wr && port == ds_pkg::DenseStart && free_bus)),
        .x(tile_busy ? tile_x : cpu_wdata[15:0]),
        .fmt(fmt),
        .weights(base[0]),
        .scales(base[1]),
        .nrows(dense_rows),
        .width_k(dense_width),
        .busy(dbusy),
        .request(dreq),
        .address(dense_addr),
        .read_bytes(dbytes),.stream_bytes(dspan),
        .ready(weight_ready),
        .data(weight_data),
        .valid(dvalid),
        .consume(tile_consume || (rd && port == ds_pkg::DenseResult)),
        .result(dense_result),
        .fault(dfault)
    );

    if (HaveTile) begin : prefill
        wire proj_busy, proj_valid, mix_busy, mix_valid;
        wire [34:0] proj_addr, mix_addr;
        wire [31:0] proj_wdata, mix_wdata;
        wire [3:0] proj_strb, mix_strb;
        // Doorbells are CPU writes and cannot retire during either DMA.
        // Both writers use the same per-response cache invalidation path.
        assign tile_busy = proj_busy || mix_busy;
        assign tile_valid = mix_busy ? mix_valid : proj_valid;
        assign tile_addr = mix_busy ? mix_addr : proj_addr;
        assign tile_wdata = mix_busy ? mix_wdata : proj_wdata;
        assign tile_strb = mix_busy ? mix_strb : proj_strb;
        wire sum_re, sum_we;
        wire [8:0] sum_ra, sum_wa;
        wire [31:0] sum_wdata, sum_rdata;
        ds_sram_dp #(.Width(32), .Depth(512)) value_sums (
            .clk(clk), .re(sum_re), .ra(sum_ra), .rd(sum_rdata),
            .we(sum_we), .wa(sum_wa), .wd(sum_wdata)
        );
        ds_residual_dma residual (
            .clk(clk), .rst_n(rst_n), .active(active),
            .sum_re(sum_re), .sum_ra(sum_ra), .sum_rdata(sum_rdata),
            .sum_we(sum_we), .sum_wa(sum_wa), .sum_wdata(sum_wdata),
            .write_reg(wr && free_bus && port>=ds_pkg::MixCoeff && port<=ds_pkg::DotStart),
            .full_word(&cpu_strb), .reg_id(port[2:0]), .arg(cpu_wdata),
            .busy(mix_busy), .fault(mix_fault), .dot_result(dot_result),
            .gain_valid(gain_valid), .gain_addr(gain_addr),
            .gain_ready(weight_ready), .gain_data(weight_data[63:0]),
            .ram_valid(mix_valid),
            .ram_addr(mix_addr), .ram_wdata(mix_wdata), .ram_strb(mix_strb),
            .ram_ready(ram_ready), .ram_rdata(ram_rdata)
        );
        ds_projection_dma controller (
            .clk(clk), .rst_n(rst_n), .active(active),
            .configure(wr && free_bus && port[5:3] == 3'b100),
            .launch(wr && free_bus && port == ds_pkg::ProjectionLaunch),
            .slot(port[2:0]), .arg(cpu_wdata), .width_k(dense_width),
            .nrows(dense_rows), .fmt(fmt), .weights(base[0]), .scales(base[1]),
            .busy(proj_busy), .fault(tile_fault),
            .ram_valid(proj_valid), .ram_addr(proj_addr), .ram_wdata(proj_wdata),
            .ram_strb(proj_strb), .ram_ready(ram_ready), .ram_rdata(ram_rdata),
            .push(tile_push), .start(tile_start), .consume(tile_consume), .x(tile_x),
            .master_busy(dbusy), .master_valid(dvalid), .master_fault(dfault),
            .master_request(dreq), .master_result(dense_result),
            .ready(weight_ready), .data(weight_data)
        );
    end else begin : no_prefill
        assign gain_valid = 0;
        assign gain_addr = 0;
        assign mix_fault = 0;
        assign dot_result = 0;
        assign tile_busy = 0;
        assign tile_fault = 0;
        assign tile_push = 0;
        assign tile_start = 0;
        assign tile_consume = 0;
        assign tile_x = 0;
        assign tile_valid = 0;
        assign tile_addr = 0;
        assign tile_wdata = 0;
        assign tile_strb = 0;
    end

    wire msend, mready, expert_valid, output_valid;
    wire [DenseLanes*8-1:0] mword;
    wire [ScaleBits-1:0] mscale;
    wire [ 8:0] eid;
    wire [15:0] alpha, obf;
    wire [4:0] err;
    wire [63:0] unused_fixed;
    wire unused_done;
    logic io_ready;
    ds_moe_mmio protocol (
        .clk(clk), .rst_n(rst_n), .idle(cmd_ready),
        .port(port), .store(store), .commit(io && io_ready),
        .hidden_blocks(cpu_wdata[7:0]), .host_gate(cpu_wdata[16]),
        .packed_words(hidden_width[12:3]),
        .shared_id(eid == 384), .shared(is_shared), .bad_order(bad_order)
    );
    // An idle engine cannot consume a push or a DMA stream. Reject such
    // writes before the CPU can wait forever or a DMA can read a stale base.
    wire shape_ok = ds_pkg::valid_moe_shape(cpu_wdata[7:0], cpu_wdata[15:8]);
    wire moe_write = wr && free_bus;
    wire reject_moe = moe_write && cmd_ready &&
        ((port == ds_pkg::MoeStart && !shape_ok) || port == ds_pkg::MoePush ||
         port == ds_pkg::GateStart || port == ds_pkg::ExpertStart);
    if (Wide) begin : wide_stream
        ds_wide_dma dma (
            .clk(clk),
            .rst_n(rst_n),
            .bias_push(moe_write && port == ds_pkg::GateTable && !cmd_ready),
            .clear_bias(moe_write && port == ds_pkg::MoeStart && cmd_ready),
            .h(hidden_width),
            .f(ffn_width),
            .gate_start(moe_write && port == ds_pkg::GateStart && !cmd_ready),
            .expert_start(moe_write && port == ds_pkg::ExpertStart && !cmd_ready),
            .shared(is_shared),
            .bias(cpu_wdata),
            .w1(base[0]),
            .s1(base[1]),
            .w3(base[2]),
            .s3(base[3]),
            .w2(base[4]),
            .s2(base[5]),
            .busy(mbusy),
            .request(mreq),
            .address(dma_addr),
            .read_bytes(mbytes),.stream_bytes(mspan),
            .ready(weight_ready),
            .data(weight_data),
            .send(msend),
            .sink_ready(mready),
            .word(mword),
            .scale(mscale)
        );
    end else begin : compact_stream
        wire [3:0] size;
        assign mbytes = {2'd0, size};
        ds_stream_dma dma (
            .clk(clk),
            .rst_n(rst_n),
            .h(hidden_width),
            .f(ffn_width),
            .gate_start(moe_write && port == ds_pkg::GateStart && !cmd_ready),
            .expert_start(moe_write && port == ds_pkg::ExpertStart && !cmd_ready),
            .shared(is_shared),
            .bias(cpu_wdata),
            .w1(base[0]),
            .s1(base[1]),
            .w3(base[2]),
            .s3(base[3]),
            .w2(base[4]),
            .s2(base[5]),
            .busy(mbusy),
            .request(mreq),
            .address(dma_addr),
            .read_bytes(size),.stream_bytes(mspan),
            .ready(weight_ready),
            .data(weight_data[63:0]),
            .send(msend),
            .sink_ready(mready),
            .word(mword),
            .scale(mscale)
        );
    end
    ds_chip #(
        .PackedFp4(1), .Wide(Wide)
    ) moe (
        .clk(clk),
        .rst_n(rst_n),
        .cmd_valid(moe_write && port == ds_pkg::MoeStart && shape_ok),
        .cmd_ready(cmd_ready),
        .host_gate(cpu_wdata[16]),
        .hidden_blocks(cpu_wdata[7:0]),
        .ffn_blocks(cpu_wdata[15:8]),
        .in_valid(mbusy ? msend : moe_write && port == ds_pkg::MoePush),
        .in_ready(mready),
        .in_data(mbusy ? mword : (DenseLanes*8)'({head_word, cpu_wdata})),
        .in_scale(mbusy ? mscale : ScaleBits'(host_scale)),
        .req_valid(expert_valid),
        .req_ready(rd && port == ds_pkg::ExpertId),
        .req_id(eid),
        .req_alpha(alpha),
        .out_valid(output_valid),
        .out_ready(rd && port == ds_pkg::MoeResult),
        .out_data(unused_fixed),
        .out_bf16(obf),
        .done(unused_done),
        .error(err)
    );
    always_comb begin
        case (port)
            ds_pkg::TokenPort: io_ready = rd ? free_bus : token_ack;
            ds_pkg::DenseResult: io_ready = dvalid;
            ds_pkg::MoeStart: io_ready = free_bus && cmd_ready;
            ds_pkg::MoePush: io_ready = free_bus && mready;
            ds_pkg::ExpertId: io_ready = expert_valid;
            ds_pkg::MoeResult: io_ready = output_valid;
            default: io_ready = free_bus;
        endcase
    end
    assign ack = cpu_owns && ((io && io_ready) || scalar_ack || (stack_select ? stack_ack : mem_ack));
    assign cpu_rdata=cpu_addr[31] ? scalar_data : stack_select ? stack_data : !io ? mem_data :
        port==ds_pkg::DotCapacity ? (HaveTile ? 32'd20480 : 32'd0) :
        port==ds_pkg::DotStart ? dot_result :
        port==ds_pkg::MixCoeff ? (HaveTile ? 32'd20 : 32'd0) :
        port==ds_pkg::ProjectionLaunch ? (HaveTile ? 32'd4 : 32'd0) :
        port==ds_pkg::TokenPort ? 32'd0 :
        port==ds_pkg::GateTable ? {31'd0,Wide} :
        port==ds_pkg::DenseResult ? dense_result : port==ds_pkg::ExpertId ? {alpha,7'b0,eid} :
        port==ds_pkg::MoeResult ? {16'd0,obf} : {26'd0,dfault,err};
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            scalar_ack <= 0;
            token_ack  <= 0;
        end else begin
            scalar_ack <= scalar && weight_ready;
            token_ack  <= token_valid && token_ready;
            if (scalar && weight_ready) scalar_data <= weight_data[31:0];
        end
    end
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            dense_width <= 0;
            dense_rows <= 0;
            fmt <= 0;
            hidden_width <= 0;
            ffn_width <= 0;
            for (integer i = 0; i < 6; i = i + 1) base[i] <= 0;
            halted <= 0;
            status <= 0;
            progress <= 0;
            page <= 0;
            head_word <= 0;
            host_scale <= 0;
            bank <= 0;
        end else if (halted) begin
            // Preserve the original completion reason until soft or hard reset.
            halted <= 1;
        end else if (mix_fault) begin
            halted <= 1;
            status <= 32'h123;
        end else if (tile_fault) begin
            halted <= 1;
            status <= 32'h121;
        end else if (reject) begin
            // A rejected shape issues no memory access and no row response.
            // Terminate even if the driver is waiting for that first row.
            halted <= 1;
            status <= 32'h120;
        end else if (io_fault || weight_fault) begin
            halted <= 1;
            // Keep the descriptor-specific partial-write diagnostics.
            if (mmio && !bad_port && partial && port >= ds_pkg::ProjectionSrc)
                status <= (port <= ds_pkg::ProjectionLaunch) ? 32'h121 : 32'h123;
            else status <= ds_pkg::AccessFault;
        end else if (reject_moe) begin
            halted <= 1;
            status <= 32'h101;
        end else begin
            if (wr && ack)
                case (port)
                    0:  page <= cpu_wdata[16:0];
                    ds_pkg::HaltPort: begin
                        halted <= 1;
                        status <= cpu_wdata;
                    end
                    3:  progress <= cpu_wdata;
                    6:  dense_width <= cpu_wdata[15:0];
                    7: begin
                        fmt <= cpu_wdata[25:24];
                        dense_rows <= cpu_wdata[17:0];
                    end
                    ds_pkg::MoeStart: begin
                        hidden_width <= {3'b0, cpu_wdata[7:0], 5'd0};
                        ffn_width <= {3'b0, cpu_wdata[15:8], 5'd0};
                    end
                    ds_pkg::GateHigh: head_word <= cpu_wdata;
                    ds_pkg::GateScale: host_scale <= cpu_wdata[7:0];
                    30: bank <= cpu_wdata[6:0];
                    default:
                    if (port >= ds_pkg::FirstBase && port <= ds_pkg::LastBase) begin
                        if (port[0]) base[port[3:1]][47:32] <= cpu_wdata[15:0];
                        else base[port[3:1]][31:0] <= cpu_wdata;
                    end
                endcase
        end
    end
endmodule
