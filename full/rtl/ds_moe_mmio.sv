// Track the CPU's next legal MoE transfer. Count accepted MMIO transactions,
// not internal engine cycles. A valid read can wait for the producer during
// DMA and pipeline drain, while an impossible read must fail immediately.
module ds_moe_mmio (
    input logic clk, rst_n, idle,
    input logic [5:0] port,
    input logic store, commit,
    input logic [7:0] hidden_blocks,
    input logic [9:0] packed_words,
    input logic host_gate, shared_id,
    output logic shared, bad_order
);
    typedef enum logic [3:0] {
        Native, Scores, Packed, Rows, Biases, TableFull, NeedId, NeedDma, Results
    } phase_t;
    phase_t phase;
    logic [12:0] remaining;
    // The six physical base registers survive between experts. Their valid
    // bits do not. Every half must be supplied after consuming this ID.
    logic [11:0] written;
    wire base_write = store && port >= ds_pkg::FirstBase && port <= ds_pkg::LastBase;
    wire first_row = phase == Rows && remaining == 384;
    logic high_fresh, scale_fresh;
    wire host_input = phase == Scores || phase == Packed;
    // Packed words contain eight E4M3 elements. H is divisible by 32.
    wire new_group = phase == Packed && remaining[1:0] == 0;
    wire push_allowed = phase == Native ||
                        (host_input && high_fresh && (!new_group || scale_fresh));

    // Neither commit nor a combinational engine ready enters this decode.
    // Idle push and DMA errors retain the SoC's existing 0x101 diagnostic.
    always_comb begin
        bad_order = 0;
        if (!idle) begin
            case (port)
                ds_pkg::MoeStart: bad_order = 1;
                ds_pkg::MoePush: bad_order = !push_allowed;
                ds_pkg::GateHigh: bad_order = !host_input;
                ds_pkg::GateScale: bad_order = !new_group;
                ds_pkg::GateTable: bad_order = store && !(first_row || phase == Biases);
                ds_pkg::GateStart:
                    bad_order = (phase != Rows && phase != TableFull) || !(&written[1:0]);
                ds_pkg::ExpertId: bad_order = phase != NeedId;
                ds_pkg::ExpertStart: bad_order = phase != NeedDma || !(&written);
                ds_pkg::MoeResult: bad_order = phase != Results;
                ds_pkg::TokenPort: bad_order = store;
                default: bad_order = 0;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            phase <= Native;
            remaining <= 0;
            written <= 0;
            shared <= 0;
            high_fresh <= 0;
            scale_fresh <= 0;
        end else if (commit) begin
            if (base_write) written[port[3:0]] <= 1;
            case (port)
                ds_pkg::MoeStart: begin
                    // Native accepts H BF16 words. Bypass accepts 384
                    // scores followed by H/8 packed activation words.
                    if (host_gate) begin
                        phase <= Scores;
                        remaining <= 384;
                    end else begin
                        phase <= Native;
                        remaining <= {hidden_blocks,5'd0};
                    end
                    written <= 0;
                    shared <= 0;
                    high_fresh <= 0;
                    scale_fresh <= 0;
                end
                ds_pkg::GateHigh: high_fresh <= 1;
                ds_pkg::GateScale: scale_fresh <= 1;
                ds_pkg::MoePush: if (!idle) begin
                    high_fresh <= 0;
                    scale_fresh <= 0;
                    if (remaining == 1) begin
                        case (phase)
                            Native: begin
                                phase <= Rows;
                                remaining <= 384;
                            end
                            Scores: begin
                                phase <= Packed;
                                remaining <= {3'd0,packed_words};
                            end
                            default: phase <= NeedId;
                        endcase
                        written <= 0;
                    end else remaining <= remaining - 1'b1;
                end
                ds_pkg::GateTable: if (store) begin
                    if (remaining == 1) phase <= TableFull;
                    else phase <= Biases;
                    remaining <= remaining - 1'b1;
                end
                ds_pkg::GateStart: if (!idle) begin
                    written <= 0;
                    if (phase == TableFull || remaining == 1) phase <= NeedId;
                    else remaining <= remaining - 1'b1;
                end
                ds_pkg::ExpertId: begin
                    phase <= NeedDma;
                    shared <= shared_id;
                    written <= 0;
                end
                ds_pkg::ExpertStart: if (!idle) begin
                    if (shared) phase <= Results;
                    else phase <= NeedId;
                    written <= 0;
                end
                // Other users of the same pointer registers consume them.
                ds_pkg::DenseStart, ds_pkg::ProjectionLaunch: if (store) written <= 0;
                default: begin end
            endcase
        end
    end
endmodule
