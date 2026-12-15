// Burst MoE reader. Fetch 32 complete rows of one matrix at a time.
// A tile carries K routed scale bytes or K/32 shared scale bytes.
// The scale store is single-port: fill, prime, then read during payload.
module ds_wide_dma (
    input logic clk, rst_n,
    input logic [15:0] h, f,
    input logic gate_start, expert_start, shared, bias_push, clear_bias,
    input logic [31:0] bias,
    input logic [47:0] w1, s1, w3, s3, w2, s2,
    output logic busy, request,
    output logic [47:0] address,
    output logic [5:0] read_bytes,
    output logic [34:0] stream_bytes,
    input logic ready,
    input logic [255:0] data,
    output logic send,
    input logic sink_ready,
    output logic [255:0] word,
    output logic [15:0] scale
);
    typedef enum logic [2:0] {Idle, Setup, Fill, Prime, Payload, Drain} state_t;
    state_t state;
    logic [47:0] weights[0:2], scales[0:2];
    logic [1:0] matrix;
    logic [15:0] row;
    logic [21:0] left;
    logic [12:0] position;
    logic [31:0] saved_bias;
    logic gate, fp8;
    wire [15:0] width_k = matrix == 2 ? f : h;
    wire [12:0] nscale = fp8 ? {2'd0, width_k[15:5]} : width_k[12:0];
    wire split = !gate && !fp8 && width_k[5];
    wire short_read = state == Fill && left < 32;
    assign busy = state != Idle;
    assign read_bytes = short_read ? 6'd1 : 6'd32;
    // Never fetch past a shared scale row. The prefix is one contiguous
    // burst stream. At most 31 single-byte Lite reads form the final word.
    assign stream_bytes = state == Fill ? {13'd0, left[21:5], 5'd0} :
                          state == Payload ? {13'd0, left} : 35'd0;

    logic [271:0] slots[0:1];
    logic head, tail;
    logic [1:0] count, lane;
    wire [271:0] front = slots[head];
    wire [255:0] payload = front[255:0];
    assign request = state == Fill || (state == Payload && count < 2);
    wire enqueue = state == Payload && request && ready;
    assign send = count != 0;
    wire transfer = send && sink_ready;
    wire dequeue = transfer && (gate ? &lane : !split || lane[0]);
    // A complete bias table arms one contiguous 384-row gate stream.
    // Without a table the original single-row firmware remains supported.
    logic [8:0] bias_count, gate_row;
    logic [15:0] gate_col;
    logic all_rows;
    wire start_table = gate_start && bias_count == 384;
    wire next_bias = gate && all_rows && transfer && gate_col + 16'd4 == h && gate_row != 383;
    wire [31:0] bias_q;
    ds_rf #(.Width(32), .Depth(384)) biases (
        .clk(clk), .we(bias_push && bias_count < 384), .wa(bias_count), .wd(bias),
        .re(start_table || next_bias), .ra(start_table ? 9'd0 : gate_row + 1'b1), .rd(bias_q)
    );
    always_ff @(posedge clk) begin
        if (!rst_n || clear_bias || gate_start) bias_count <= 0;
        else if (bias_push && bias_count < 384) bias_count <= bias_count + 1'b1;
        if (!rst_n || gate_start) begin
            all_rows <= rst_n && start_table;
            gate_row <= 0;
            gate_col <= 0;
        end else if (next_bias) begin
            gate_row <= gate_row + 1'b1;
            gate_col <= 0;
        end else if (gate && transfer) gate_col <= gate_col + 16'd4;
    end
    assign word = gate ? {160'd0, all_rows ? bias_q : saved_bias, payload[{lane, 6'd0}+:64]} :
                  split ? {128'd0, payload[{lane[0], 7'd0}+:128]} : payload;
    assign scale = gate ? 16'd0 : split ? {8'd0, (lane[0] ? front[271:264] : front[263:256])} :
                   front[271:256];

    wire filling = state == Fill && ready;
    wire final_fill = left == {16'd0, read_bytes};
    wire commit = filling && (!short_read || final_fill);
    wire [12:0] next_pos = fp8 && position + 1'b1 == nscale ? 13'd0 :
                           position + (fp8 ? 13'd1 : 13'd2);
    wire advance = enqueue && !gate && left != 32 && position[12:5] != next_pos[12:5];
    logic [255:0] fragment;
    wire [255:0] fragment_next = (fragment & ~(256'hff << {position[4:0],3'd0})) |
                                 ({248'd0,data[7:0]} << {position[4:0],3'd0});
    wire [255:0] scale_line;
    ds_sram_sp #(.Width(256), .Depth(160)) scale_store (
        .clk(clk), .en(rst_n && (commit || state == Prime || advance)),
        .addr(commit ? position[12:5] : state == Prime ? 8'd0 : next_pos[12:5]),
        .mask(commit), .wd(short_read ? fragment_next : data), .rd(scale_line)
    );
    wire [7:0] single_scale = scale_line[{position[4:0],3'd0}+:8];
    wire [15:0] scale_pair = scale_line[{position[4:1],4'd0}+:16];
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            head <= 0;
            tail <= 0;
            lane <= 0;
            count <= 0;
        end else begin
            if (enqueue) begin
                slots[tail] <= {gate ? 16'd0 : fp8 ? {8'd0,single_scale} : scale_pair, data};
                tail <= !tail;
            end
            if (dequeue) begin
                head <= !head;
                lane <= 0;
            end else if (transfer) lane <= lane + 1'b1;
            case ({enqueue, dequeue})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= Idle;
            address <= 0;
            left <= 0;
            matrix <= 0;
            position <= 0;
            gate <= 0;
            fp8 <= 0;
            row <= 0;
            saved_bias <= 0;
        end else begin
            case (state)
                Idle: begin
                    if (gate_start) begin
                        gate <= 1;
                        saved_bias <= bias;
                        address <= w1;
                        left <= start_table ? {h[12:0], 9'd0} + {1'b0, h[12:0], 8'd0} :
                                {5'd0, h, 1'b0};
                        state <= Payload;
                    end else if (expert_start) begin
                        gate <= 0;
                        fp8 <= shared;
                        row <= 0;
                        matrix <= 0;
                        weights[0] <= w1;
                        weights[1] <= w3;
                        weights[2] <= w2;
                        scales[0] <= s1;
                        scales[1] <= s3;
                        scales[2] <= s2;
                        state <= Setup;
                    end
                end
                Setup: begin
                    left <= {9'd0, nscale};
                    address <= scales[matrix];
                    position <= 0;
                    fragment <= 0;
                    state <= Fill;
                end
                Fill: if (ready) begin
                    address <= address + {42'd0, read_bytes};
                    left <= left - {16'd0, read_bytes};
                    position <= position + {7'd0, read_bytes};
                    if (short_read) fragment <= fragment_next;
                    if (final_fill) begin
                        scales[matrix] <= address + {42'd0, read_bytes};
                        state <= Prime;
                    end
                end
                Prime: begin
                    position <= 0;
                    address <= weights[matrix];
                    left <= fp8 ? {4'd0, width_k[12:0], 5'd0} : {5'd0, width_k[12:0], 4'd0};
                    state <= Payload;
                end
                Payload: if (enqueue) begin
                    address <= address + 48'd32;
                    left <= left - 22'd32;
                    if (!gate) position <= next_pos;
                    if (left == 32) begin
                        if (!gate) weights[matrix] <= address + 48'd32;
                        state <= Drain;
                    end
                end
                Drain: if (dequeue && count == 1) begin
                    if (gate || (matrix == 2 && row + 16'd32 == h)) state <= Idle;
                    else begin
                        state <= Setup;
                        if (matrix == 0) matrix <= 1;
                        else if (matrix == 1 && row + 16'd32 == f) begin
                            matrix <= 2;
                            row <= 0;
                        end else begin
                            if (matrix == 1) matrix <= 0;
                            row <= row + 16'd32;
                        end
                    end
                end
                default: state <= Idle;
            endcase
        end
    end
endmodule
