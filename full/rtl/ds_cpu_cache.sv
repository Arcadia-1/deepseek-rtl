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
    input logic look_read,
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
    logic clearing, probe_valid;
    wire [Rows-1:0] index = physical_word[IndexBits+1:IndexBits+2-Rows];
    wire [32-IndexBits:0] tag = physical_word[34:IndexBits+2];
    wire [Words-1:0] present = probe[Width-1-:Words];
    wire [Words-1:0] selected = Line64 && physical_word[2] ? Words'(2) : Words'(1);
    wire store = |strb;
    wire hit = !store && probe_valid && probe_index == index && |(present & selected) &&
               probe[Width-Words-1:32*Words] == tag;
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
    // A byte/halfword write invalidates the whole slot. Full stores allocate
    // on local acceptance. Posted errors stop the core and reset sweeps all tags.
    // A full store allocates only its own half. The adjacent word may
    // belong to another tag and is never inferred from stale probe data.
    wire [Words-1:0] valid_mask = !store ? {Words{1'b1}} : (&strb) ? selected : Words'(0);
    wire [Width-1:0] fill = {valid_mask, tag, store ? {Words{wdata}} : ram_rdata};
    wire [Rows-1:0] inv_row = Rows'(invalidate_index >> (Line64 ? 1 : 0));
    wire [Rows-1:0] dest = clearing ? sweep : invalidate ? inv_row : index;
    wire write_line = clearing || invalidate || commit;
    wire [Rows-1:0] look_row = Rows'(look_index >> (Line64 ? 1 : 0));
    ds_sram_sp #(
        .Width(Width),
        .Depth(1 << Rows)
    ) cache_lines (
        .clk(clk),
        .en (rst_n && (write_line || look_read)),
        .mask(write_line),
        .addr(write_line ? dest : look_row),
        .wd ((clearing || invalidate) ? {Width{1'b0}} : fill),
        .rd (probe)
    );
    always_ff @(posedge clk) begin
        if (look_read) begin
            probe_index <= look_row;
        end
        if (!rst_n) begin
            completed <= 0;
            clearing <= 1;
            sweep <= 0;
            probe_valid <= 0;
        end else begin
            completed <= commit;
            if (commit) returned <= refill_word;
            // Discard ambiguous read-during-write results. If no valid probe
            // is available the normal RAM transaction remains authoritative.
            probe_valid <= look_read && !invalidate && !clearing && !commit && !ram_valid;
            if (clearing) begin
                sweep <= sweep + 1'b1;
                if (&sweep) clearing <= 0;
            end
        end
    end
endmodule
