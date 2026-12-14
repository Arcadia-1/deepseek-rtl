// Direct-mapped, write-through RV32 RAM cache. The look-ahead address
// only probes the synchronous array. A real request and full physical tag
// comparison are required before a hit can complete. MMIO and weights bypass it.
// RAM is exclusively owned by this CPU from reset release to halt.
module ds_cpu_cache(
    input wire clk, resetn,
    input wire look_read,
    input wire [11:0] look_index,
    input wire cpu_valid,
    input wire [34:2] physical_word,
    input wire [3:0] strb,
    input wire [31:0] wdata,
    output wire cpu_ready,
    output wire [31:0] cpu_data,
    output wire ram_valid,
    input wire ram_ready,
    input wire [31:0] ram_rdata
);
    // 4096 entries of {valid, physical address tag, payload}. Invalidate by
    // sweeping one line/clock at startup, without relying on SRAM power-up data.
    reg [53:0] lines[0:4095];
    reg [53:0] probe;
    reg [11:0] probe_index, sweep;
    reg clearing, probe_valid;
    wire [11:0] index=physical_word[13:2];
    wire [20:0] tag=physical_word[34:14];
    wire store=|strb;
    wire hit=!store && probe_valid && probe_index==index &&
              probe[53] && probe[52:32]==tag;
    assign ram_valid=cpu_valid && !clearing && !hit;
    wire commit=ram_valid && ram_ready;
    assign cpu_ready=commit || (cpu_valid && !clearing && hit);
    assign cpu_data=hit ? probe[31:0] : ram_rdata;
    // A byte/halfword write invalidates the whole slot. Full stores allocate
    // only after acknowledgement, so a failed write cannot create a valid line.
    wire [53:0] fill={(!store || (&strb)),tag,store ? wdata : ram_rdata};
    wire [11:0] dest=clearing ? sweep : index;
    always @(posedge clk) begin
        if(resetn && (clearing || commit)) lines[dest]<=clearing ? 54'd0 : fill;
        if(look_read) begin
            probe<=lines[look_index];
            probe_index<=look_index;
        end
        if(!resetn) begin
            clearing<=1; sweep<=0; probe_valid<=0;
        end else begin
            // Discard ambiguous read-during-write results. If no valid probe
            // is available the normal RAM transaction remains authoritative.
            probe_valid<=look_read && !clearing && !commit && !ram_valid;
            if(clearing) begin
                sweep<=sweep+1'b1;
                if(&sweep) clearing<=0;
            end
        end
    end
endmodule
