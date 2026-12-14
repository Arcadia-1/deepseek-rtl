// Single-token, streamed DeepSeek-V4.1-Flash-1214 MoE accelerator.
// See docs/interface.md for beat order, fixed-point formats and error flags.
module ds_moe (
    input wire clk, rst_n,
    input wire cmd_valid,
    output wire cmd_ready,
    input wire [7:0] hidden_blocks, ffn_blocks,
    input wire in_valid,
    output wire in_ready,
    input wire [63:0] in_data,
    input wire [7:0] in_scale,
    output wire req_valid,
    input wire req_ready,
    output wire [8:0] req_id,
    output reg [15:0] req_alpha,
    output wire out_valid,
    input wire out_ready,
    output reg signed [63:0] out_data,
    output wire [15:0] out_bf16,
    output reg done,
    output reg [3:0] error
);
    localparam [3:0] IDLE=0, ROUTE=1, LOAD=2, PREP=3, DIV=4, REQUEST=5,
        FEED=6, DRAIN=7, ACT=8, WAIT_ACT=9, QUANT=10, WRITE=11, STORE=12;
    localparam [1:0] W1=0, W3=1, W2=2;
    reg [3:0] state;
    reg [1:0] matrix;
    reg [8:0] candidate;
    reg [2:0] expert;
    reg [12:0] row;
    reg [9:0] beat, h_last, f_last;
    reg [8:0] z_addr;
    wire shared = expert==6;
    wire final_h = row=={h_last,3'b111};
    wire final_f = row=={f_last,3'b111};
    wire final_beat = beat==(matrix==W2 ? f_last : h_last);
    assign cmd_ready=state==IDLE;
    assign in_ready=(state==ROUTE || state==LOAD || state==FEED);
    assign out_valid=state==WRITE;
    assign req_valid=state==REQUEST;
    wire accept_w=state==FEED && in_valid;

    // Stable streaming insertion, strongest first. Each candidate is compared
    // to the PREVIOUS six slots. A later equal rank cannot displace an earlier ID.
    reg signed [33:0] ranks[0:5];
    reg [8:0] ids[0:5];
    reg [31:0] scores[0:5];
    wire signed [33:0] rank_in=$signed({2'b0,in_data[31:0]})+
                               $signed({{2{in_data[63]}},in_data[63:32]});
    assign req_id=shared ? 9'd384 : ids[expert];
    always @(posedge clk) begin
        if (state==IDLE) begin
            for (integer j=0;j<6;j=j+1) ranks[j]<={1'b1,33'd0};
        end else if (state==ROUTE && in_valid) begin
            if (rank_in>ranks[0]) begin
                ranks[0]<=rank_in; ids[0]<=candidate; scores[0]<=in_data[31:0];
            end
            for (integer j=1;j<6;j=j+1) begin
                if (rank_in>ranks[j]) begin
                    if (rank_in>ranks[j-1]) begin
                        ranks[j]<=ranks[j-1]; ids[j]<=ids[j-1]; scores[j]<=scores[j-1];
                    end else begin
                        ranks[j]<=rank_in; ids[j]<=candidate; scores[j]<=in_data[31:0];
                    end
                end
            end
        end
    end
    // Binary division of (49152*raw + floor(sum/2)) by the unbiased sum.
    wire [34:0] score_sum={3'b0,scores[0]}+{3'b0,scores[1]}+{3'b0,scores[2]}+
                         {3'b0,scores[3]}+{3'b0,scores[4]}+{3'b0,scores[5]};
    reg [50:0] remainder;
    reg [3:0] bitpos;
    wire [50:0] trial={16'd0,score_sum} << bitpos;
    wire [50:0] raw={19'd0,scores[expert]};

    // Synchronous memories. Read the next word only when this beat transfers.
    reg [71:0] x_mem[0:639];
    reg [71:0] z_mem[0:287];
    reg signed [63:0] y_mem[0:5119];
    reg [71:0] x_reg, z_reg;
    reg signed [63:0] y_reg;
    wire [9:0] next_addr=state!=FEED ? 10'd0 : (!in_valid ? beat :
                         (final_beat ? 10'd0 : beat+1'b1));
    wire [71:0] operand=matrix==W2 ? z_reg : x_reg;
    wire [71:0] z_word;
    wire emit, finished;
    wire signed [63:0] scaled;
    reg signed [63:0] row_acc, gate, up;
    wire signed [63:0] projection=row_acc+scaled;
    reg signed [63:0] row_total;
    wire signed [63:0] proj_bf, unused_sum;
    wire [15:0] unused_code;
    ds_bf_round project_round(.number(row_total),.rounded(proj_bf),.bf16(unused_code));
    ds_bf_round output_round(.number(out_data),.rounded(unused_sum),.bf16(out_bf16));
    wire signed [63:0] combined=proj_bf+(expert==0 ? 64'sd0 : y_reg);
    wire scaled_valid, scaled_last, invalid, range_err;
    wire act_valid;
    wire signed [33:0] act_result;
    wire write_y=state==STORE && matrix==W2 && !shared;
    always @(posedge clk) begin
        if (state==LOAD && in_valid) x_mem[beat]<={in_scale,in_data};
        if (emit) z_mem[z_addr]<=z_word;
        if (write_y) y_mem[row]<=combined;
        x_reg<=x_mem[next_addr];
        z_reg<=z_mem[next_addr[8:0]];
        y_reg<=y_mem[row];
    end

    ds_dot8 mac(.clk(clk),.rst_n(rst_n),.take(accept_w),.shared(shared),
        .block_end(&beat[1:0]),.row_end(final_beat),.x(operand[63:0]),.w(in_data),
        .sx(operand[71:64]),.sw(in_scale),.invalid(invalid),.range_err(range_err),
        .valid(scaled_valid),.last(scaled_last),.value(scaled));
    ds_swiglu activation(.clk(clk),.rst_n(rst_n),.start(state==ACT),
        .gate(gate),.up(up),.alpha(req_alpha),.valid(act_valid),.result(act_result));
    ds_quant quant(.clk(clk),.rst_n(rst_n),.push(act_valid),.pos(row[4:0]),
        .sample(act_result),.emit(emit),.finished(finished),.word(z_word));

    reg [7:0] block_scale;
    always @(posedge clk) begin
        if (!rst_n) begin
            state<=IDLE; error<=0; done<=0; row_acc<=0;
            row<=0; expert<=0; matrix<=W1; beat<=0;
        end else begin
            done<=0;
            if ((accept_w || (state==LOAD && in_valid))) begin
                if (beat[1:0]==0) block_scale<=in_scale;
                else if (in_scale!=block_scale) error[2]<=1;
            end
            if (accept_w && invalid) error[1]<=1;
            if (accept_w && range_err) error[2]<=1;
            if (emit) z_addr<=z_addr+1'b1;
            if (scaled_valid) row_acc<=scaled_last ? 64'sd0 : projection;
            case (state)
                IDLE: if (cmd_valid) begin
                    error<=0;
                    if (hidden_blocks==0 || hidden_blocks>160 ||
                        ffn_blocks==0 || ffn_blocks>72) begin
                        done<=1; error<=1;
                    end else begin
                        h_last<={hidden_blocks,2'b0}-1'b1;
                        f_last<={ffn_blocks,2'b0}-1'b1;
                        candidate<=0; expert<=0; beat<=0; state<=ROUTE;
                    end
                end
                ROUTE: if (in_valid) begin
                    candidate<=candidate+1'b1;
                    if (candidate==383) state<=LOAD;
                end
                LOAD: if (in_valid) begin
                    beat<=beat+1'b1;
                    if (beat==h_last) begin beat<=0; state<=PREP; end
                end
                PREP: begin
                    if (shared || score_sum==0) begin
                        req_alpha<=shared ? 16'd32768 : 16'd0;
                        if (score_sum==0) error[3]<=1;
                        state<=REQUEST;
                    end else begin
                        remainder<=(raw<<15)+(raw<<14)+{17'd0,score_sum[34:1]};
                        bitpos<=15; req_alpha<=0; state<=DIV;
                    end
                end
                DIV: begin
                    if (remainder>=trial) begin
                        remainder<=remainder-trial;
                        req_alpha[bitpos]<=1;
                    end
                    bitpos<=bitpos-1'b1;
                    if (bitpos==0) state<=REQUEST;
                end
                REQUEST: if (req_ready) begin
                    row<=0; beat<=0; matrix<=W1; z_addr<=0; state<=FEED;
                end
                FEED: if (in_valid) begin
                    if (final_beat) begin beat<=0; state<=DRAIN; end
                    else beat<=beat+1'b1;
                end
                DRAIN: if (scaled_valid && scaled_last) begin
                    row_total<=projection; state<=STORE;
                end
                STORE: begin
                    case (matrix)
                        W1: begin gate<=proj_bf; matrix<=W3; state<=FEED; end
                        W3: begin up<=proj_bf; state<=ACT; end
                        default: begin
                            if (shared) begin out_data<=combined; state<=WRITE; end
                            else if (final_h) begin expert<=expert+1'b1; state<=PREP; end
                            else begin row<=row+1'b1; state<=FEED; end
                        end
                    endcase
                end
                ACT: state<=WAIT_ACT;
                WAIT_ACT: if (act_valid) begin
                    if (&row[4:0]) state<=QUANT;
                    else begin row<=row+1'b1; matrix<=W1; state<=FEED; end
                end
                QUANT: if (finished) begin
                    matrix<=final_f ? W2 : W1;
                    row<=final_f ? 0 : row+1'b1;
                    state<=FEED;
                end
                WRITE: if (out_ready) begin
                    if (final_h) begin done<=1; state<=IDLE; end
                    else begin row<=row+1'b1; state<=FEED; end
                end
                default: state<=IDLE;
            endcase
        end
    end
endmodule
