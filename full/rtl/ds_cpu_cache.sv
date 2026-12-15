// Direct-mapped, write-through RV32 RAM cache. The look-ahead address
// only probes the synchronous array. A real request and full physical tag
// comparison are required before a hit can complete. MMIO and weights bypass it.
// The descriptor engine takes exclusive RAM ownership only after the CPU
// drains its stores. Each committed DMA write invalidates its indexed row.
module ds_cpu_cache #(
    parameter bit Line64 = 0,
    parameter integer IndexBits = ds_pkg::CacheIndexBits
) (
    input logic clk,
    input logic rst_n,
    input logic invalidate,
    input logic [IndexBits-1:0] invalidate_index,
    input logic look_read, look_store,
    input logic [IndexBits-1:0] look_index,
    input logic cpu_valid,
    input logic [34:2] physical_word,
    input logic [3:0] strb,
    input logic [31:0] wdata,
    output logic cpu_ready,
    output logic [31:0] cpu_data,
    output logic ram_valid,
    input logic ram_ready,
    input logic [(Line64 ? 64 : 32)-1:0] ram_rdata
);
    // IndexBits counts 32-bit word addresses. Keep the total data capacity
    // constant when combining adjacent words under one physical tag.
    localparam integer Words = Line64 ? 2 : 1;
    localparam integer Rows = IndexBits - (Line64 ? 1 : 0);
    localparam integer Width = 33 - IndexBits + 33*Words;
    wire [Width-1:0] probe;
    logic [Rows-1:0] probe_index, sweep;
    logic clearing, probe_valid, store_probe;
    wire [Rows-1:0] index = physical_word[IndexBits+1:IndexBits+2-Rows];
    wire [32-IndexBits:0] tag = physical_word[34:IndexBits+2];
    wire [Words-1:0] present = probe[Width-1-:Words];
    wire [Words-1:0] selected = Line64 && physical_word[2] ? Words'(2) : Words'(1);
    wire store = |strb;
    wire probe_match = probe_valid && probe_index == index && probe[Width-Words-1:32*Words] == tag;
    wire hit = !store && !store_probe && probe_match && |(present & selected);
    wire [31:0] current_word, refill_word;
    if (Line64) begin : line
        assign current_word = physical_word[2] ? probe[63:32] : probe[31:0];
        assign refill_word = physical_word[2] ? ram_rdata[63:32] : ram_rdata[31:0];
    end else begin : single
        assign current_word = probe[31:0];
        assign refill_word = ram_rdata;
    end
    logic completed;
    logic [31:0] returned;
    assign ram_valid = cpu_valid && !invalidate && !clearing && !hit && !completed;
    wire commit = ram_valid && ram_ready;
    assign cpu_ready = !invalidate && (completed || (cpu_valid && !clearing && hit));
    assign cpu_data  = completed ? returned : current_word;
    // Only a store probe for the actual physical line can carry valid data
    // across a write. Keep the old tag comparison off the data mux. Stale
    // bytes are never marked valid after an alias or an uncertain lookup.
    wire [Words-1:0] retained = (probe_match && store_probe) ? present : Words'(0);
    wire [Words-1:0] allocated = (&strb) ? selected : Words'(0);
    wire [Words-1:0] valid_mask = store ? (retained | allocated) : {Words{1'b1}};
    wire [31:0] merged;
    for (genvar b=0; b<4; b=b+1) begin : byte_update
        assign merged[8*b+:8] = strb[b] ? wdata[8*b+:8] : current_word[8*b+:8];
    end
    wire [32*Words-1:0] stored;
    if (Line64) begin : update_line
        assign stored = physical_word[2] ? {merged,probe[31:0]} : {probe[63:32],merged};
    end else begin : update_word
        assign stored = merged;
    end
    wire [Width-1:0] fill = {valid_mask, tag, store ? stored : ram_rdata};
    wire [Rows-1:0] inv_row = Rows'(invalidate_index >> (Line64 ? 1 : 0));
    wire [Rows-1:0] dest = clearing ? sweep : invalidate ? inv_row : index;
    wire write_line = clearing || invalidate || commit;
    wire [Rows-1:0] look_row = Rows'(look_index >> (Line64 ? 1 : 0));
    // During a stalled command the synchronous output belongs to the
    // current request. Speculative look-ahead must not overwrite it.
    wire probing = (look_read || look_store) && !write_line && !ram_valid;
    ds_sram_sp #(
        .Width(Width),
        .Depth(1 << Rows)
    ) cache_lines (
        .clk(clk),
        .en (rst_n && (write_line || probing)),
        .mask(write_line),
        .addr(write_line ? dest : look_row),
        .wd ((clearing || invalidate) ? {Width{1'b0}} : fill),
        .rd (probe)
    );
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            completed <= 0;
            clearing <= 1;
            sweep <= 0;
            probe_valid <= 0;
            store_probe <= 0;
        end else begin
            if (probing) begin
                probe_index <= look_row;
                store_probe <= look_store;
            end
            completed <= commit;
            if (commit) returned <= refill_word;
            if (write_line) probe_valid <= 0;
            else if (!(ram_valid && store)) probe_valid <= probing;
            if (clearing) begin
                sweep <= sweep + 1'b1;
                if (&sweep) clearing <= 0;
            end
        end
    end
endmodule
