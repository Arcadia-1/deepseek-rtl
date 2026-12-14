// One-token MoE engine. On the native path the input and Wgate are BF16.
// host_gate=1 provides a bypass for feeding a precomputed routing decision input.
module ds_chip(
    input wire clk, rst_n,
    input wire cmd_valid,
    output wire cmd_ready,
    input wire host_gate,
    input wire [7:0] hidden_blocks, ffn_blocks,
    input wire in_valid,
    output wire in_ready,
    input wire [63:0] in_data,
    input wire [7:0] in_scale,
    output wire req_valid,
    input wire req_ready,
    output wire [8:0] req_id,
    output wire [15:0] req_alpha,
    output wire out_valid,
    input wire out_ready,
    output wire signed [63:0] out_data,
    output wire [15:0] out_bf16,
    output wire done,
    output wire [4:0] error
);
    localparam [2:0] FORWARD=0, INPUT_X=1, PACK=2, GATE=3, FLUSH=4, SCORE=5, REPLAY=6;
    reg [2:0] state;
    reg [12:0] col, last_col;
    reg [8:0] id;
    reg [9:0] x_write, x_read;
    reg front_error;
    wire core_ready;
    wire [3:0] core_error;
    assign error={front_error,core_error};
    assign in_ready=state==FORWARD ? core_ready : state==INPUT_X || state==GATE;
    wire load_x=state==INPUT_X && in_valid;
    wire load_w=state==GATE && in_valid;

    // BF16 -> signed Q6.24. Underflow rounds to nearest, ties away.
    wire [7:0] ex=in_data[14:7];
    wire [7:0] sig={1'b1,in_data[6:0]};
    wire [4:0] left=ex[4:0]-5'd14;
    wire [3:0] right=4'd14-ex[3:0];
    wire [7:0] shifted=sig>>(right-1'b1);
    wire [28:0] mag=ex>=110 ? {21'b0,sig}<<left :
                    ex<102 ? 29'd0 : {22'b0,shifted[7:1]}+{28'b0,shifted[0]};
    wire signed [29:0] q=in_data[15] ? -$signed({1'b0,mag}) : $signed({1'b0,mag});

    reg signed [29:0] x_ram[0:5119];
    reg signed [29:0] x_operand;
    reg [71:0] q_ram[0:639];
    reg [71:0] replay_word;
    wire [12:0] read_col=state!=GATE ? 13'd0 :
        (load_w && col!=last_col ? col+1'b1 : col);
    wire [9:0] read_beat=state!=REPLAY ? 10'd0 :
        (core_ready && x_read!=last_col[12:3] ? x_read+1'b1 : x_read);
    wire emit, packed_done;
    wire [71:0] qword;
    ds_quant input_quant(.clk(clk),.rst_n(rst_n),.push(load_x),.pos(col[4:0]),
        .sample({{4{q[29]}},q}),.emit(emit),.finished(packed_done),.word(qword));

    always @(posedge clk) begin
        if (load_x) x_ram[col]<=q;
        x_operand<=x_ram[read_col];
        if (emit) q_ram[x_write]<=qword;
        replay_word<=q_ram[read_beat];
    end

    reg signed [59:0] product;
    reg prod_valid;
    reg signed [73:0] acc;
    wire signed [73:0] sum=acc+{{14{product[59]}},product};
    // 4096 piecewise-linear intervals, width 1/64. Domain [-24,40).
    reg [35:0] gate_rom[0:4095];
    initial $readmemh("rtl/gate.hex",gate_rom);
    reg [35:0] segment;
    reg [15:0] frac;
    reg [31:0] bias;
    reg underflow;
    wire [28:0] interp=segment[12:0]*frac;
    wire [11:0] seg_addr=sum[53:42]+12'd1536;
    wire [19:0] score_q16=20'(({1'b0,segment[35:13],16'b0}+{11'b0,interp}+40'd524288)>>20);
    wire [31:0] score=underflow ? 32'd0 : {12'd0,score_q16};
    always @(posedge clk) begin
        if (load_w) product<=x_operand*q;
        if (state==FLUSH) begin
            segment<=gate_rom[seg_addr];
            frac<=sum[41:26];
            underflow<=sum< -(74'sd24<<<48);
        end
        if (!rst_n) begin
            state<=FORWARD; front_error<=0; prod_valid<=0; acc<=0;
            col<=0; x_read<=0; x_write<=0;
        end else begin
            prod_valid<=load_w;
            if (prod_valid) acc<=sum;
            if (emit) x_write<=x_write+1'b1;
            if ((load_x || load_w) && ex>=132) front_error<=1;
            case (state)
                FORWARD: if (cmd_valid && cmd_ready) begin
                    front_error<=0;
                    if (!host_gate && hidden_blocks>=1 && hidden_blocks<=160 &&
                            ffn_blocks>=1 && ffn_blocks<=72) begin
                        col<=0; id<=0; x_write<=0; x_read<=0; acc<=0;
                        last_col<={hidden_blocks,5'b0}-1'b1;
                        state<=INPUT_X;
                    end
                end
                INPUT_X: if (in_valid) begin
                    if (&col[4:0]) state<=PACK;
                    else col<=col+1'b1;
                end
                PACK: if (packed_done) begin
                    col<=col==last_col ? 13'd0 : col+1'b1;
                    state<=col==last_col ? GATE : INPUT_X;
                end
                GATE: if (in_valid) begin
                    if (col==last_col) begin
                        bias<=in_data[63:32]; col<=0; state<=FLUSH;
                    end else col<=col+1'b1;
                end
                FLUSH: begin
                    if (sum>=(74'sd40<<<48)) front_error<=1;
                    state<=SCORE;
                end
                SCORE: if (core_ready) begin
                    acc<=0; id<=id+1'b1;
                    state<=id==383 ? REPLAY : GATE;
                end
                REPLAY: if (core_ready) begin
                    if (x_read==last_col[12:3]) state<=FORWARD;
                    else x_read<=x_read+1'b1;
                end
                default: state<=FORWARD;
            endcase
        end
    end

    wire core_valid=state==FORWARD ? in_valid : state==SCORE || state==REPLAY;
    wire [63:0] core_data=state==FORWARD ? in_data :
        state==SCORE ? {bias,score} : replay_word[63:0];
    ds_moe core(
        .clk(clk),.rst_n(rst_n),.cmd_valid(cmd_valid),.cmd_ready(cmd_ready),
        .hidden_blocks(hidden_blocks),.ffn_blocks(ffn_blocks),
        .in_valid(core_valid),.in_ready(core_ready),.in_data(core_data),
        .in_scale(state==FORWARD ? in_scale : replay_word[71:64]),
        .req_valid(req_valid),.req_ready(req_ready),.req_id(req_id),.req_alpha(req_alpha),
        .out_valid(out_valid),.out_ready(out_ready),.out_data(out_data),.out_bf16(out_bf16),
        .done(done),.error(core_error));
endmodule
