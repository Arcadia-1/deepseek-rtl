// Independent transaction-level oracle for matrix setup. Arbitrary gaps
// between commits, arbitrary restarts and both scale requirements. The
// directed MoE tests cover transfers that change the shared base owner.
module matrix_contract (
    input wire clk, restart, accept, store, fp8,
    input wire [5:0] port,
    output wire exercised
);
    reg started = 0;
    wire rst_n = started && !restart;
    wire dense = store && port == 5;
    wire tile = store && port == 40;
    wire setup = store && ((port >= 4 && port <= 7) ||
                           (port >= 16 && port <= 27) || (port >= 32 && port <= 40));
    wire bad_matrix, bad_order;
    wire commit = rst_n && accept && (setup || (!store && port == 40)) &&
                  !bad_matrix && !bad_order;
    ds_moe_mmio dut (
        .clk(clk), .rst_n(rst_n), .idle(1'b1), .store(store), .port(port),
        .commit(commit), .fp8(fp8), .host_gate(1'b0), .shared_id(1'b0),
        .hidden_blocks(8'd1), .packed_words(10'd4),
        .bad_order(bad_order), .bad_matrix(bad_matrix)
    );

    // One bit per missing field in the CPU-visible register map.
    reg [5:0] missing;
    reg pushed, saw_dense, saw_tile;
    wire need_scale = fp8 || tile;
    wire incomplete = |missing[3:0] || (need_scale && |missing[5:4]);
    assign exercised = rst_n && saw_tile && dense && accept && bad_matrix;
    always @(posedge clk) begin
        started <= 1;
        if (!rst_n) begin
            missing <= '1;
            pushed <= 0;
            saw_dense <= 0;
            saw_tile <= 0;
        end else begin
            assert(!bad_order);
            if (dense) assert(bad_matrix == incomplete);
            else if (tile) assert(bad_matrix == (incomplete || pushed));
            else assert(!bad_matrix);
            if (commit && store) begin
                case (port)
                    4: pushed <= 1;
                    6: missing[0] <= 0;
                    7: missing[1] <= 0;
                    16: missing[2] <= 0;
                    17: missing[3] <= 0;
                    18: missing[4] <= 0;
                    19: missing[5] <= 0;
                    5,40: begin
                        missing <= '1;
                        pushed <= 0;
                        saw_dense <= dense;
                        saw_tile <= tile && saw_dense;
                    end
                    default: begin end
                endcase
            end
        end
    end
endmodule
