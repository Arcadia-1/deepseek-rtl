// Independent transaction-level oracle for matrix setup. Arbitrary gaps
// between commits, arbitrary restarts and both scale requirements. The
// directed MoE tests cover transfers that change the shared base owner.
module matrix_contract (
    input wire clk, restart, accept, store, fp8,
    input wire [5:0] port,
    input wire [31:0] wdata,
    output wire exercised, rejected_half
);
    reg started = 0;
    wire rst_n = started && !restart;
    wire dense = store && port == 5;
    wire tile = store && port == 40;
    wire setup = store && ((port >= 4 && port <= 7) ||
                           (port >= 16 && port <= 27) || (port >= 32 && port <= 40));
    wire bad_matrix, bad_order, bad_payload;
    wire commit = rst_n && accept && (setup || (!store && port == 40)) &&
                  !bad_matrix && !bad_order && !bad_payload;
    ds_moe_mmio dut (
        .clk(clk), .rst_n(rst_n), .idle(1'b1), .store(store), .port(port),
        .commit(commit), .fp8(fp8), .shared_id(1'b0),
        .wdata(wdata), .packed_words(10'd4), .bad_payload(bad_payload),
        .bad_order(bad_order), .bad_matrix(bad_matrix)
    );

    // Independent encoding masks for every port while MoE is idle.
    // The active native and bypass phases are exercised in moe_mmio.sv.
    reg [31:0] allowed;
    always @* begin
        case (port)
            0,9: allowed = 32'h0001ffff;
            4,6,17,19,21,23,25,27: allowed = 32'h0000ffff;
            7: allowed = 32'h0303ffff;
            29: allowed = 32'h000000ff;
            30: allowed = 32'h0000007f;
            default: allowed = 32'hffffffff;
        endcase
    end

    // One bit per missing field in the CPU-visible register map.
    reg [5:0] missing;
    reg pushed, saw_dense, saw_tile, attempted_half;
    wire need_scale = fp8 || tile;
    wire incomplete = |missing[3:0] || (need_scale && |missing[5:4]);
    assign exercised = rst_n && saw_tile && dense && accept && bad_matrix;
    // Controller-only probe after a refused high half. The actual CPU
    // halts on the field write, so it cannot issue this follow-up launch.
    assign rejected_half = rst_n && attempted_half && dense && accept && !fp8 &&
                           missing[3:0] == 4'b1000 && bad_matrix;
    always @(posedge clk) begin
        started <= 1;
        if (!rst_n) begin
            missing <= '1;
            pushed <= 0;
            saw_dense <= 0;
            saw_tile <= 0;
            attempted_half <= 0;
        end else begin
            attempted_half <= accept && store && port == 17 && wdata == 32'h00010100 && bad_payload;
            assert(!bad_order);
            assert(bad_payload == (store && (wdata & allowed) != wdata));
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
