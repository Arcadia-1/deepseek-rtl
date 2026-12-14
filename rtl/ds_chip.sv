// One-token MoE engine. On the native path the input and Wgate are BF16.
// host_gate=1 provides a bypass for feeding a precomputed routing decision input.
module ds_chip #(
    parameter bit PackedFp4 = 0
) (
    input logic clk,
    input logic rst_n,
    input logic cmd_valid,
    output logic cmd_ready,
    input logic host_gate,
    input logic [7:0] hidden_blocks,
    input logic [7:0] ffn_blocks,
    input logic in_valid,
    output logic in_ready,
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
    output logic [4:0] error
);
    typedef enum logic [2:0] {
        FORWARD = 0,
        INPUT_X = 1,
        PACK = 2,
        GATE = 3,
        FLUSH = 4,
        SCORE = 5,
        MULTIPLY = 6,
        INTERP = 7
    } state_t;
    state_t state;
    logic [12:0] col, last_col;
    logic [8:0] id;
    logic [9:0] x_write;
    logic front_error;
    wire core_ready, routed;
    logic second;
    logic [31:0] upper;
    logic [7:0] saved_scale;
    always_ff @(posedge clk) begin
        if (!rst_n) second <= 0;
        else if (second && core_ready) second <= 0;
        else if (PackedFp4 && routed && in_ready && in_valid) begin
            upper <= in_data[63:32];
            saved_scale <= in_scale;
            second <= 1;
        end
    end
    wire [3:0] core_error;
    assign error = {front_error, core_error};
    assign in_ready = state == FORWARD ? core_ready && !second : state == INPUT_X || state == GATE;
    wire load_x = state == INPUT_X && in_valid;
    wire load_w = state == GATE && in_valid;

    // BF16 -> signed Q6.24. Underflow rounds to nearest, ties away.
    wire [7:0] ex = in_data[14:7];
    wire [7:0] sig = {1'b1, in_data[6:0]};
    wire [4:0] left = ex[4:0] - 5'd14;
    wire [3:0] right = 4'd14 - ex[3:0];
    wire [7:0] shifted = sig >> (right - 1'b1);
    wire [28:0] mag=ex>=110 ? {21'b0,sig}<<left :
                    ex<102 ? 29'd0 : {22'b0,shifted[7:1]}+{28'b0,shifted[0]};
    wire signed [29:0] q = in_data[15] ? -$signed({1'b0, mag}) : $signed({1'b0, mag});

    wire signed [29:0] x_operand;
    wire emit, packed_done;
    wire first_col = (state == PACK && packed_done && col == last_col) ||
                     (state == SCORE && core_ready && id != 383);
    wire [12:0] read_col = state != GATE ? 13'd0 : (load_w && col != last_col ? col + 1'b1 : col);
    ds_sram_sp #(
        .Width(30),
        .Depth(5120)
    ) gate_input (
        .clk(clk),
        .en (rst_n && (load_x || first_col || (load_w && col != last_col))),
        .mask(load_x),
        .addr(load_x ? col : read_col),
        .wd (q),
        .rd (x_operand)
    );
    wire [71:0] qword;
    ds_quant input_quant (
        .clk(clk),
        .rst_n(rst_n),
        .push(load_x),
        .pos(col[4:0]),
        .sample({{4{q[29]}}, q}),
        .emit(emit),
        .finished(packed_done),
        .word(qword)
    );

    // Buffer both operands before the multiplier so bubbles are harmless.
    logic signed [29:0] lhs, rhs;
    logic operands_valid;
    logic signed [59:0] product;
    logic prod_valid;
    logic signed [73:0] acc;
    wire signed [73:0] sum = acc + {{14{product[59]}}, product};
    // 4096 piecewise-linear intervals, width 1/64. Domain [-24,40).
    wire [35:0] segment;
    logic [15:0] frac;
    logic [31:0] bias;
    logic underflow;
    wire [28:0] interp = segment[12:0] * frac;
    wire [11:0] seg_addr = sum[53:42] + 12'd1536;
    ds_rom gate_coeff (
        .clk(clk),
        .re (state == FLUSH),
        .ra (seg_addr),
        .rd (segment)
    );
    wire [19:0] score_q16=20'(({1'b0,segment[35:13],16'b0}+{11'b0,interp}+40'd524288)>>20);
    logic [31:0] score;
    always_ff @(posedge clk) begin
        if (load_w) begin
            lhs <= x_operand;
            rhs <= q;
        end
        if (operands_valid) product <= lhs * rhs;
        if (state == FLUSH) begin
            frac <= sum[41:26];
            underflow <= sum < -(74'sd24 <<< 48);
        end
        if (!rst_n) begin
            state <= FORWARD;
            front_error <= 0;
            operands_valid <= 0;
            prod_valid <= 0;
            acc <= 0;
            col <= 0;
            x_write <= 0;
        end else begin
            operands_valid <= load_w;
            prod_valid <= operands_valid;
            if (prod_valid) acc <= sum;
            if (emit) x_write <= x_write + 1'b1;
            if ((load_x || load_w) && ex >= 132) front_error <= 1;
            case (state)
                FORWARD:
                if (cmd_valid && cmd_ready) begin
                    front_error <= 0;
                    if (!host_gate && ds_pkg::valid_moe_shape(hidden_blocks, ffn_blocks)) begin
                        col <= 0;
                        id <= 0;
                        x_write <= 0;
                        acc <= 0;
                        last_col <= {hidden_blocks, 5'b0} - 1'b1;
                        state <= INPUT_X;
                    end
                end
                INPUT_X:
                if (in_valid) begin
                    if (&col[4:0]) state <= PACK;
                    else col <= col + 1'b1;
                end
                PACK:
                if (packed_done) begin
                    col <= col == last_col ? 13'd0 : col + 1'b1;
                    begin
                        if (col == last_col) state <= GATE;
                        else state <= INPUT_X;
                    end
                end
                GATE:
                if (in_valid) begin
                    if (col == last_col) begin
                        bias  <= in_data[63:32];
                        col   <= 0;
                        state <= MULTIPLY;
                    end else col <= col + 1'b1;
                end
                MULTIPLY: state <= FLUSH;
                FLUSH: begin
                    if (sum >= (74'sd40 <<< 48)) front_error <= 1;
                    state <= INTERP;
                end
                INTERP: begin
                    // Hold the interpolated score through any ROUTE stalls.
                    score <= underflow ? 32'd0 : {12'd0, score_q16};
                    state <= SCORE;
                end
                SCORE:
                if (core_ready) begin
                    acc <= 0;
                    id  <= id + 1'b1;
                    begin
                        if (id == 383) state <= FORWARD;
                        else state <= GATE;
                    end
                end
                default:  state <= FORWARD;
            endcase
        end
    end

    wire core_valid = state == FORWARD ? second || in_valid : state == SCORE;
    wire [63:0] core_data = state == FORWARD ? (second ? {32'd0, upper} : in_data) : {bias, score};
    ds_moe core (
        .clk(clk),
        .rst_n(rst_n),
        .cmd_valid(cmd_valid),
        .cmd_ready(cmd_ready),
        .hidden_blocks(hidden_blocks),
        .ffn_blocks(ffn_blocks),
        .in_valid(core_valid),
        .in_ready(core_ready),
        .in_data(core_data),
        .routed(routed),
        .in_scale(second ? saved_scale : in_scale),
        .host_gate(host_gate),
        .x_we(emit),
        .x_wa(x_write),
        .x_wd(qword),
        .req_valid(req_valid),
        .req_ready(req_ready),
        .req_id(req_id),
        .req_alpha(req_alpha),
        .out_valid(out_valid),
        .out_ready(out_ready),
        .out_data(out_data),
        .out_bf16(out_bf16),
        .done(done),
        .error(core_error)
    );
endmodule
