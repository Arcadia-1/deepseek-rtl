// Registered read requests and payloads. No downstream ready -> valid path.
// W1,W3 alternate by row. W2 follows all pairs. Each FP4 transfer carries
// sixteen weights, FP8 carries eight. Scales are fetched once per 32 values.
module ds_stream_dma (
    input logic clk,
    input logic rst_n,
    input logic [15:0] h,
    input logic [15:0] f,
    input logic gate_start,
    input logic expert_start,
    input logic shared,
    input logic [31:0] bias,
    input logic [47:0] w1,
    input logic [47:0] s1,
    input logic [47:0] w3,
    input logic [47:0] s3,
    input logic [47:0] w2,
    input logic [47:0] s2,
    output logic busy,
    output logic request,
    output logic [47:0] address,
    output logic [3:0] read_bytes,
    output logic [34:0] stream_bytes,
    input logic ready,
    input logic [63:0] data,
    output logic send,
    input logic sink_ready,
    output logic [63:0] word,
    output logic [7:0] scale
);
    typedef enum logic [2:0] {
        Idle,
        Gate,
        GateOut,
        SelectScale,
        Scale,
        Data,
        DataOut
    } state_t;
    state_t state;
    logic [1:0] matrix;
    logic [15:0] row, col;
    logic [31:0] saved_bias;
    logic [63:0] payload, scales;
    logic [47:0] weight_ptr[0:2], scale_ptr[0:2], scale_base[0:2];
    wire [15:0] width_k = matrix == 2 ? f : h;
    wire packed_scale = width_k[7:0] == 0;
    wire [15:0] next_col = col + (shared ? 16'd8 : 16'd16);
    wire [47:0] next_scale = address + {44'd0, read_bytes};
    wire [15:0] left = width_k-col;
    assign stream_bytes=state==Gate ? {18'd0,h-col,1'b0} :
        state==Data ? {19'd0,shared ? left : left>>1} : 0;
    assign busy = state != Idle;
    assign request = state == Gate || state == Data || state == Scale;
    assign send = state == GateOut || state == DataOut;
    assign word = state == GateOut ? {saved_bias, 16'b0, payload[15:0]} : payload;
    assign scale = scales[7:0];
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= Idle;
            row <= 0;
            col <= 0;
            matrix <= 0;
            address <= 0;
            scales <= 0;
            saved_bias <= 0;
            read_bytes <= 0;
            for (integer i = 0; i < 3; i = i + 1) begin
                weight_ptr[i] <= 0;
                scale_ptr[i]  <= 0;
                scale_base[i] <= 0;
            end
        end else
            case (state)
                Idle: begin
                    col <= 0;
                    row <= 0;
                    matrix <= 0;
                    if (gate_start) begin
                        address <= w1;
                        read_bytes <= 8;
                        saved_bias <= bias;
                        state <= Gate;
                    end else if (expert_start) begin
                        weight_ptr[0] <= w1;
                        weight_ptr[1] <= w3;
                        weight_ptr[2] <= w2;
                        scale_ptr[0] <= s1;
                        scale_ptr[1] <= s3;
                        scale_ptr[2] <= s2;
                        scale_base[0] <= s1;
                        scale_base[1] <= s3;
                        scale_base[2] <= s2;
                        state <= SelectScale;
                    end
                end
                Gate:
                if (ready) begin
                    payload <= data;
                    address <= address + 8;
                    state   <= GateOut;
                end
                GateOut:
                if (sink_ready) begin
                    payload <= payload >> 16;
                    col <= col + 1'b1;
                    if (col + 1'b1 == h) state <= Idle;
                    else if (&col[1:0]) state <= Gate;
                end
                SelectScale: begin
                    address <= scale_ptr[matrix];
                    read_bytes <= packed_scale ? 8 : 1;
                    state <= Scale;
                end
                Scale:
                if (ready) begin
                    scales <= data;
                    scale_ptr[matrix] <= next_scale;
                    address <= weight_ptr[matrix];
                    read_bytes <= 8;
                    state <= Data;
                end
                Data:
                if (ready) begin
                    payload <= data;
                    weight_ptr[matrix] <= address + 8;
                    address <= address + 8;
                    state <= DataOut;
                end
                DataOut:
                if (sink_ready) begin
                    col   <= next_col;
                    state <= Data;
                    if (next_col[4:0] == 0) begin
                        if (!packed_scale || next_col[7:5] == 0) state <= SelectScale;
                        else scales <= scales >> 8;
                    end
                    if (next_col == width_k) begin
                        col <= 0;
                        // Each shared tile reuses the same scale addresses
                        // for 32 rows. Routed scales advance on every row.
                        if (shared && !(&row[4:0])) scale_ptr[matrix] <= scale_base[matrix];
                        else scale_base[matrix] <= scale_ptr[matrix];
                        if (matrix == 0) matrix <= 1;
                        else if (matrix == 1) begin
                            if (row + 1'b1 == f) begin
                                matrix <= 2;
                                row <= 0;
                            end else begin
                                matrix <= 0;
                                row <= row + 1'b1;
                            end
                        end else if (row + 1'b1 == h) state <= Idle;
                        else row <= row + 1'b1;
                    end
                end
                default: state <= Idle;
            endcase
    end
endmodule
