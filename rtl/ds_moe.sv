// Single-token, streamed DeepSeek-V4.1-Flash-1214 MoE accelerator.
// See docs/interface.md for beat order, fixed-point formats and error flags.
module ds_moe (
    input logic clk,
    input logic rst_n,
    input logic cmd_valid,
    input logic host_gate,
    input logic x_we,
    input logic [9:0] x_wa,
    input logic [71:0] x_wd,
    output logic cmd_ready,
    input logic [7:0] hidden_blocks,
    input logic [7:0] ffn_blocks,
    input logic in_valid,
    output logic in_ready,
    output logic routed,
    input logic [63:0] in_data,
    input logic [7:0] in_scale,
    output logic req_valid,
    input logic req_ready,
    output logic [8:0] req_id,
    output logic [15:0] req_alpha,
    output logic out_valid,
    input logic out_ready,
    output logic signed [63:0] out_data,
    output logic [15:0] out_bf16,
    output logic done,
    output logic [3:0] error
);
    typedef enum logic [3:0] {
        IDLE = 0,
        ROUTE = 1,
        LOAD = 2,
        PREP = 3,
        DIV = 4,
        REQUEST = 5,
        FEED = 6,
        DRAIN = 7,
        WRITE = 8,
        READ_Y = 9,
        ROUND_Y = 10,
        WAIT_Y = 11
    } state_t;
    localparam logic [1:0] W1 = 0, W3 = 1, W2 = 2;
    logic bypass;
    state_t state;
    logic [1:0] matrix;
    logic [8:0] candidate;
    logic [2:0] expert;
    logic [12:0] row;
    logic [9:0] beat, h_last, f_last;
    logic [8:0] z_addr;
    wire shared = expert == 6;
    wire final_h = row == {h_last, 3'b111};
    wire final_f = row == {f_last, 3'b111};
    wire final_beat = beat == (matrix == W2 ? f_last : h_last);
    assign routed = state == FEED && !shared;
    assign cmd_ready = state == IDLE;
    assign in_ready = (state == ROUTE || state == LOAD || state == FEED);
    assign out_valid = state == WRITE;
    assign req_valid = state == REQUEST;
    wire accept_w = state == FEED && in_valid;

    // Stable streaming insertion, strongest first. Each candidate is compared
    // to the PREVIOUS six slots. A later equal rank cannot displace an earlier ID.
    logic signed [33:0] ranks[0:5];
    logic [8:0] ids[0:5];
    logic [31:0] scores[0:5];
    wire signed [33:0] rank_in = $signed(
        {2'b0, in_data[31:0]}
    ) + $signed(
        {{2{in_data[63]}}, in_data[63:32]}
    );
    assign req_id = shared ? 9'd384 : ids[expert];
    always_ff @(posedge clk) begin
        if (state == IDLE) begin
            for (integer j = 0; j < 6; j = j + 1) ranks[j] <= {1'b1, 33'd0};
        end else if (state == ROUTE && in_valid) begin
            if (rank_in > ranks[0]) begin
                ranks[0] <= rank_in;
                ids[0] <= candidate;
                scores[0] <= in_data[31:0];
            end
            for (integer j = 1; j < 6; j = j + 1) begin
                if (rank_in > ranks[j]) begin
                    if (rank_in > ranks[j-1]) begin
                        ranks[j] <= ranks[j-1];
                        ids[j] <= ids[j-1];
                        scores[j] <= scores[j-1];
                    end else begin
                        ranks[j] <= rank_in;
                        ids[j] <= candidate;
                        scores[j] <= in_data[31:0];
                    end
                end
            end
        end
    end
    // Binary division of (49152*raw + floor(sum/2)) by the unbiased sum.
    wire [34:0] score_sum={3'b0,scores[0]}+{3'b0,scores[1]}+{3'b0,scores[2]}+
                         {3'b0,scores[3]}+{3'b0,scores[4]}+{3'b0,scores[5]};
    logic [50:0] remainder;
    logic [3:0] bitpos;
    wire [50:0] trial = {16'd0, score_sum} << bitpos;
    wire [50:0] raw = shared ? 51'd0 : {19'd0, scores[expert]};

    // Synchronous memories. Read the next word only when this beat transfers.
    wire [71:0] x_reg, z_reg;
    wire signed [63:0] y_reg;
    wire [9:0] next_addr=state!=FEED ? 10'd0 : (!in_valid ? beat :
                         (final_beat ? 10'd0 : beat+1'b1));
    wire [71:0] operand = matrix == W2 ? z_reg : x_reg;
    wire [71:0] z_word;
    wire emit, finished;
    wire signed [63:0] scaled;
    logic signed [63:0] row_acc, gate;
    wire signed [63:0] projection = row_acc + scaled;
    wire signed [63:0] proj_bf, unused_sum;
    wire [15:0] unused_code;
    wire scaled_valid, scaled_last, invalid, range_err;
    wire act_valid, rounded_valid, output_valid;
    wire signed [33:0] act_result;
    // The receive counter can be several rows ahead of retirement. W1/W3
    // always alternate until the last activation block has been quantized.
    logic up_next;
    logic [12:0] retired;
    logic [4:0] act_pos;
    wire is_down = matrix == W2;
    wire activate = rounded_valid && !is_down && up_next;
    wire write_y = rounded_valid && is_down;
    wire signed [63:0] combined = proj_bf + (expert == 0 ? 64'sd0 : y_reg);
    wire host_load = state == LOAD && in_valid;
    wire start_expert = state == REQUEST && req_ready;
    wire start_down = state == DRAIN && !is_down && finished && {1'b0, z_addr} == f_last;
    // The output bank has one port. Read the next partial sum one cycle
    // after retirement, when retired has advanced. Even the shortest W2
    // row takes four beats. Expert zero initializes every sum from scratch.
    logic prefetch_y;
    always_ff @(posedge clk) begin
        if (!rst_n) prefetch_y <= 0;
        else prefetch_y <= expert != 0 &&
            (start_down || (write_y && retired != {h_last, 3'b111}));
    end
    ds_sram_sp #(
        .Width(72),
        .Depth(640)
    ) inputs (
        .clk(clk),
        .en (rst_n && (x_we || host_load || start_expert || (accept_w && !is_down))),
        .mask(x_we || host_load),
        .addr(x_we ? x_wa : host_load ? beat : next_addr),
        .wd (x_we ? x_wd : {in_scale, in_data}),
        .rd (x_reg)
    );
    ds_sram_dp #(
        .Width(72),
        .Depth(288)
    ) hidden (
        .clk(clk),
        .we (rst_n && emit),
        .wa (z_addr),
        .wd (z_word),
        .re (rst_n && (start_down || (accept_w && is_down))),
        .ra (next_addr[8:0]),
        .rd (z_reg)
    );
    ds_sram_sp #(
        .Width(64),
        .Depth(5120)
    ) outputs (
        .clk(clk),
        .en (rst_n && (state == READ_Y || write_y || prefetch_y)),
        .mask(write_y),
        .addr(state == READ_Y ? row : retired),
        .wd (combined),
        .rd (y_reg)
    );
    ds_bf_round project_round (
        .clk(clk),
        .rst_n(rst_n),
        .take(scaled_valid && scaled_last),
        .valid(rounded_valid),
        .number(projection),
        .rounded(proj_bf),
        .bf16(unused_code)
    );
    ds_bf_round output_round (
        .clk(clk),
        .rst_n(rst_n),
        .take(state == ROUND_Y),
        .valid(output_valid),
        .number(y_reg),
        .rounded(unused_sum),
        .bf16(out_bf16)
    );

    ds_dot8 mac (
        .clk(clk),
        .rst_n(rst_n),
        .take(accept_w),
        .shared(shared),
        .block_end(&beat[1:0]),
        .row_end(final_beat),
        .x(operand[63:0]),
        .w(in_data),
        .sx(operand[71:64]),
        .sw(in_scale),
        .invalid(invalid),
        .range_err(range_err),
        .valid(scaled_valid),
        .last(scaled_last),
        .value(scaled)
    );
    ds_swiglu activation (
        .clk(clk),
        .rst_n(rst_n),
        .start(activate),
        .gate(gate),
        .up(proj_bf),
        .alpha(req_alpha),
        .valid(act_valid),
        .result(act_result)
    );
    ds_quant quant (
        .clk(clk),
        .rst_n(rst_n),
        .push(act_valid),
        .pos(act_pos),
        .sample(act_result),
        .emit(emit),
        .finished(finished),
        .word(z_word)
    );

    logic [7:0] block_scale;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= IDLE;
            error <= 0;
            done <= 0;
            row_acc <= 0;
            bypass <= 0;
            up_next <= 0;
            retired <= 0;
            act_pos <= 0;
            z_addr <= 0;
            req_alpha <= 0;
            candidate <= 0;
            h_last <= 0;
            f_last <= 0;
            bitpos <= 0;
            row <= 0;
            expert <= 0;
            matrix <= W1;
            beat <= 0;
        end else begin
            done <= 0;
            if ((accept_w || (state == LOAD && in_valid))) begin
                if (beat[1:0] == 0) block_scale <= in_scale;
                else if (in_scale != block_scale) error[2] <= 1;
            end
            if (accept_w && invalid) error[1] <= 1;
            if (accept_w && range_err) error[2] <= 1;
            if (emit) z_addr <= z_addr + 1'b1;
            if (act_valid) act_pos <= act_pos + 1'b1;
            if (rounded_valid && !is_down) begin
                if (!up_next) gate <= proj_bf;
                up_next <= !up_next;
            end
            if (write_y) retired <= retired + 1'b1;
            if (scaled_valid) row_acc <= scaled_last ? 64'sd0 : projection;
            case (state)
                IDLE:
                if (cmd_valid) begin
                    error <= 0;
                    if (!ds_pkg::valid_moe_shape(hidden_blocks, ffn_blocks)) begin
                        done  <= 1;
                        error <= 1;
                    end else begin
                        h_last <= {hidden_blocks, 2'b0} - 1'b1;
                        f_last <= {ffn_blocks, 2'b0} - 1'b1;
                        bypass <= host_gate;
                        candidate <= 0;
                        expert <= 0;
                        beat <= 0;
                        state <= ROUTE;
                    end
                end
                ROUTE:
                if (in_valid) begin
                    candidate <= candidate + 1'b1;
                    if (candidate == 383) begin
                        if (bypass) state <= LOAD;
                        else state <= PREP;
                    end
                end
                LOAD:
                if (in_valid) begin
                    beat <= beat + 1'b1;
                    if (beat == h_last) begin
                        beat  <= 0;
                        state <= PREP;
                    end
                end
                PREP: begin
                    if (shared || score_sum == 0) begin
                        req_alpha <= shared ? 16'd32768 : 16'd0;
                        if (score_sum == 0) error[3] <= 1;
                        state <= REQUEST;
                    end else begin
                        remainder <= (raw << 15) + (raw << 14) + {17'd0, score_sum[34:1]};
                        bitpos <= 15;
                        req_alpha <= 0;
                        state <= DIV;
                    end
                end
                DIV: begin
                    if (remainder >= trial) begin
                        remainder <= remainder - trial;
                        req_alpha[bitpos] <= 1;
                    end
                    bitpos <= bitpos - 1'b1;
                    if (bitpos == 0) state <= REQUEST;
                end
                REQUEST:
                if (req_ready) begin
                    row <= 0;
                    beat <= 0;
                    matrix <= W1;
                    z_addr <= 0;
                    state <= FEED;
                    up_next <= 0;
                    act_pos <= 0;
                    retired <= 0;
                end
                FEED:
                if (in_valid) begin
                    if (!final_beat) beat <= beat + 1'b1;
                    else begin
                        beat <= 0;
                        case (matrix)
                            W1: matrix <= W3;
                            W3:
                            if (final_f) state <= DRAIN;
                            else begin
                                matrix <= W1;
                                row <= row + 1'b1;
                            end
                            default:
                            if (final_h) state <= DRAIN;
                            else row <= row + 1'b1;
                        endcase
                    end
                end
                // One barrier per phase, never one per row. finished refers
                // to the fourth emitted word of a full 32-activation group.
                DRAIN:
                if (start_down) begin
                    matrix <= W2;
                    row <= 0;
                    state <= FEED;
                end else if (write_y && retired == {h_last, 3'b111}) begin
                    if (shared) begin
                        row   <= 0;
                        state <= READ_Y;
                    end else begin
                        expert <= expert + 1'b1;
                        state  <= PREP;
                    end
                end
                READ_Y:  state <= ROUND_Y;
                ROUND_Y: begin
                    out_data <= y_reg;
                    state <= WAIT_Y;
                end
                WAIT_Y:  if (output_valid) state <= WRITE;
                WRITE:
                if (out_ready) begin
                    if (final_h) begin
                        done  <= 1;
                        state <= IDLE;
                    end else begin
                        row   <= row + 1'b1;
                        state <= READ_Y;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
