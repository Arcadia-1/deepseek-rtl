// Direct-mapped, write-through RV32 RAM cache. The look-ahead address
// only probes the synchronous array. A real request and full physical tag
// comparison are required before a hit can complete. MMIO and weights bypass it.
// RAM is exclusively owned by this CPU from reset release to halt.
module ds_cpu_cache #(
    parameter integer IndexBits = ds_pkg::CacheIndexBits
) (
    input logic clk,
    input logic rst_n,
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
    input logic [31:0] ram_rdata
);
    // 4096 entries of {valid, physical address tag, payload}. Invalidate by
    // sweeping one line/clock at startup, without relying on SRAM power-up data.
    localparam integer Width = 66 - IndexBits;
    wire [Width-1:0] probe;
    logic [IndexBits-1:0] probe_index, sweep;
    logic clearing, probe_valid;
    wire [IndexBits-1:0] index = physical_word[IndexBits+1:2];
    wire [32-IndexBits:0] tag = physical_word[34:IndexBits+2];
    wire store = |strb;
    wire hit=!store && probe_valid && probe_index==index &&
              probe[Width-1] && probe[Width-2:32]==tag;
    logic completed;
    logic [31:0] returned;
    assign ram_valid = cpu_valid && !clearing && !hit && !completed;
    wire commit = ram_valid && ram_ready;
    assign cpu_ready = completed || (cpu_valid && !clearing && hit);
    assign cpu_data  = completed ? returned : probe[31:0];
    // A byte/halfword write invalidates the whole slot. Full stores allocate
    // only after acknowledgement, so a failed write cannot create a valid line.
    wire [Width-1:0] fill = {(!store || (&strb)), tag, store ? wdata : ram_rdata};
    wire [IndexBits-1:0] dest = clearing ? sweep : index;
    wire write_line = clearing || commit;
    ds_sram_sp #(
        .Width(Width),
        .Depth(1 << IndexBits)
    ) cache_lines (
        .clk(clk),
        .en (rst_n && (write_line || look_read)),
        .mask(write_line),
        .addr(write_line ? dest : look_index),
        .wd (clearing ? {Width{1'b0}} : fill),
        .rd (probe)
    );
    always_ff @(posedge clk) begin
        if (look_read) begin
            probe_index <= look_index;
        end
        if (!rst_n) begin
            completed <= 0;
            clearing <= 1;
            sweep <= 0;
            probe_valid <= 0;
        end else begin
            completed <= commit;
            if (commit) returned <= ram_rdata;
            // Discard ambiguous read-during-write results. If no valid probe
            // is available the normal RAM transaction remains authoritative.
            probe_valid <= look_read && !clearing && !commit && !ram_valid;
            if (clearing) begin
                sweep <= sweep + 1'b1;
                if (&sweep) clearing <= 0;
            end
        end
    end
endmodule
