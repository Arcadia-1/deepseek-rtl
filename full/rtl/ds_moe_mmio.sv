// Track the next legal MoE transfer and ownership of shared matrix descriptors.
// Count accepted MMIO transactions. A valid read can wait for the producer during
// DMA and pipeline drain, while an impossible read must fail immediately.
module ds_moe_mmio (
    input logic clk, rst_n, idle,
    input logic [5:0] port,
    input logic store, commit,
    input logic [31:0] wdata,
    input logic [9:0] packed_words,
    input logic shared_id, fp8,
    output logic shared, bad_order, bad_matrix, bad_payload
);
    typedef enum logic [3:0] {
        Native, Scores, Packed, Rows, Biases, TableFull, NeedId, NeedDma, Results
    } phase_t;
    phase_t phase;
    logic [12:0] remaining;
    // All engines share the same physical bases. Clear all validity bits
    // together at handoff, even when a consumer uses only one pointer.
    // Bits 11:0 cover the six pointer pairs, 12 is K and 13 is rows/format.
    logic [13:0] written;
    logic manual_input;
    wire base_write = store && port >= ds_pkg::FirstBase && port <= ds_pkg::LastBase;
    wire dense_start = store && port == ds_pkg::DenseStart;
    wire projection = store && port == ds_pkg::ProjectionLaunch;
    wire matrix_ready = (&written[13:12]) && (&written[1:0]) &&
                        (!(fp8 || projection) || (&written[3:2]));
    // A projection supplies all its own activations. Do not fetch any
    // source lines if the shared dense bank already contains CPU pushes.
    assign bad_matrix = ((dense_start || projection) && !matrix_ready) ||
                        (projection && manual_input);
    wire first_row = phase == Rows && remaining == 384;
    logic high_fresh, scale_fresh;
    wire host_input = phase == Scores || phase == Packed;
    // Packed words contain eight E4M3 elements. H is divisible by 32.
    wire new_group = phase == Packed && remaining[1:0] == 0;
    wire push_allowed = phase == Native ||
                        (host_input && high_fresh && (!new_group || scale_fresh));

    // Check the original CPU word before truncating fields or marking them
    // fresh. In bypass mode the same push port carries all 32 low bits of
    // a score or a packed activation. Only native inputs are zero-extended.
    always_comb begin
        bad_payload = 0;
        if (store) begin
            case (port)
                ds_pkg::WeightPage, ds_pkg::MoeStart: bad_payload = |wdata[31:17];
                ds_pkg::DensePush, ds_pkg::DenseWidth: bad_payload = |wdata[31:16];
                ds_pkg::DenseShape: bad_payload = |{wdata[31:26], wdata[23:18]};
                ds_pkg::MoePush: bad_payload = !idle && phase == Native && |wdata[31:16];
                ds_pkg::GateScale: bad_payload = |wdata[31:8];
                ds_pkg::KvBank: bad_payload = |wdata[31:7];
                default: bad_payload = base_write && port[0] && |wdata[31:16];
            endcase
        end
    end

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
                ds_pkg::ExpertStart: bad_order = phase != NeedDma || !(&written[11:0]);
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
            manual_input <= 0;
            shared <= 0;
            high_fresh <= 0;
            scale_fresh <= 0;
        end else if (commit) begin
            if (base_write) written[port[3:0]] <= 1;
            case (port)
                ds_pkg::DenseWidth: if (store) written[12] <= 1;
                ds_pkg::DenseShape: if (store) written[13] <= 1;
                ds_pkg::DensePush: if (store) manual_input <= 1;
                ds_pkg::MoeStart: begin
                    // Native accepts H BF16 words. Bypass accepts 384
                    // scores followed by H/8 packed activation words.
                    if (wdata[16]) begin
                        phase <= Scores;
                        remaining <= 384;
                    end else begin
                        phase <= Native;
                        remaining <= {wdata[7:0],5'd0};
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
                ds_pkg::DenseStart, ds_pkg::ProjectionLaunch: if (store) begin
                    written <= 0;
                    manual_input <= 0;
                end
                default: begin end
            endcase
        end
    end
endmodule
