// One 64 or 256-bit weight beat per accepted transfer. The 1214 graph uses K
// divisible by 32. Each lane forms an exact product before Q40.56 alignment.
module ds_dense #(
    parameter integer Lanes = ds_pkg::DenseLanes,
    parameter integer MaxK = 32768
) (
    input logic clk,
    input logic rst_n,
    input logic push,
    input logic start,
    input logic [15:0] x,
    input logic [1:0] fmt,  // 0: F32 x2, 1: BF16 x4, 2: E4M3FN x8
    input logic [47:0] weights,
    input logic [47:0] scales,
    input logic [17:0] nrows,
    input logic [15:0] width_k,
    output logic busy,
    output logic request,
    output logic [47:0] address,
    output logic [5:0] read_bytes,
    output logic [34:0] stream_bytes,
    input logic ready,
    input logic [Lanes*8-1:0] data,
    output logic valid,
    input logic consume,
    output logic [31:0] result,
    output logic fault
);
    typedef enum logic [2:0] {
        IDLE = 0,
        SCALE = 1,
        WEIGHT = 2,
        DRAIN = 3,
        OUTPUT_ROW = 4,
        ABS = 5,
        NORMAL = 6,
        ENCODE = 7
    } state_t;
    state_t state;
    logic [15:0] wr;
    logic [14:0] col;
    logic [17:0] row;
    logic [47:0] ptr, srow;
    logic signed [95:0] acc;
    wire fp8 = fmt == 2;
    localparam integer BankBits = $clog2(Lanes);
    localparam integer VectorBits = $clog2(MaxK/Lanes);
    localparam integer ScaleBits = $clog2(MaxK/32);
    localparam integer Groups = Lanes/8;
    localparam integer Stages = Lanes==32 ? 7 : 5;
    wire [5:0] lanes = fp8 ? 6'(Lanes) : fmt == 1 ? 6'(Lanes / 2) : 6'(Lanes / 4);
    wire [15:0] next_col = {1'b0, col} + {10'd0, lanes};
    wire last = next_col == width_k;
    wire take = state == WEIGHT && ready;
    wire packed_scales = Lanes==32 && width_k[7:0]==0;
    assign read_bytes = state == SCALE ? (packed_scales ? 6'd8 : 6'd1) : 6'(Lanes);
    assign busy = state != IDLE;
    assign valid = state == OUTPUT_ROW;
    assign request = state == WEIGHT || state == SCALE;
    assign address = state == SCALE ? srow + {38'd0, col[14:5]} : ptr;

    // The burst port needs the remaining extent only at the first payload.
    // Register shape arithmetic away from address, valid and ready.
    logic [34:0] remaining;
    assign stream_bytes = state == WEIGHT ? remaining : 0;
    always_ff @(posedge clk) begin
        if(!rst_n) remaining<=0;
        else if(start && state==IDLE) remaining<=(35'(nrows)*35'(width_k)) << (2-fmt);
        else if(take) remaining<=remaining-35'(Lanes);
    end

    // A push updates one 16-bit slice. Start prefetches column zero
    // after the last push. Stalls hold the current synchronous read.
    wire [14:BankBits] rd_col = take ? (last ? 0 : next_col[14:BankBits]) : col[14:BankBits];
    wire [16*Lanes-1:0] vec;
    wire push_x = state == IDLE && push && !start;
    wire load_x = push_x && wr < 16'(MaxK);
    for (genvar b = 0; b < Groups; b = b + 1) begin : bank
        wire write_bank = load_x && (int'(wr[BankBits-1:0]) >> 3)==b;
        ds_sram_sp #(
            .Width(128),
            .WordBits(16),
            .Depth(MaxK/Lanes)
        ) vector_bank (
            .clk(clk),
            .en (rst_n && (write_bank || (state == IDLE && start) || take)),
            .mask(write_bank ? (8'b1 << wr[2:0]) : 8'd0),
            .addr(VectorBits'(write_bank ? wr[14:BankBits] : rd_col)),
            .wd ({8{x}}),
            .rd (vec[128*b+:128])
        );
    end

    // One scale per 32x32 tile. Row zero of each tile fills the local
    // scale row. All subsequent rows read that buffer, never stale SRAM.
    // For a full-width matrix fetch eight adjacent scale bytes at once.
    // Write one per payload beat, so subsequent rows keep a single SRAM port.
    logic [63:0] scale_word;
    wire [7:0] fetched_scale=scale_word[7:0];
    wire [7:0] cached_scale;
    wire fill = row[4:0] == 0;
    wire [7:0] scale = fill ? fetched_scale : cached_scale;
    wire write_scale = packed_scales ? take && fill && fp8 : state == SCALE && ready;
    ds_sram_sp #(
        .Width(8),
        .Depth(MaxK/32)
    ) scale_bank (
        .clk(clk),
        // Prefetch scale zero when retiring a row, including after a
        // packed fill whose final beat occupied the write port.
        .en (rst_n && (write_scale || (fp8 && !fill && take) ||
                       (fp8 && valid && consume && !(&row[4:0])))),
        .mask(write_scale),
        .addr(ScaleBits'(write_scale ? col[14:5] : rd_col[14:5])),
        .wd (packed_scales ? fetched_scale : data[7:0]),
        .rd (cached_scale)
    );
    always_ff @(posedge clk) begin
        if(state==SCALE && ready) scale_word<=data[63:0];
        else if(packed_scales && take && fill) scale_word<=scale_word>>8;
    end

    logic signed [95:0] term[0:Lanes-1];
    logic signed [96:0] pair_sum[0:Lanes/2-1];
    logic signed [97:0] quad_sum[0:Lanes/4-1];
    logic signed [98:0] oct_sum[0:Groups-1];
    wire signed [100:0] beat_sum;
    logic [Stages-1:0] pipe;
    wire [Lanes-1:0] invalid;
    for (genvar i = 0; i < Lanes; i = i + 1) begin : lane
        // Each 8-element bank group supplies 1, 2, or 4 consecutive beats.
        wire active = lanes > i;
        // The column advances by Lanes, Lanes/2 or Lanes/4.
        // The upper half is FP8-only, and only the first quarter takes FP32.
        wire [15:0] a;
        wire [7:0] code = data[8*i+:8];
        wire [7:0] ma = {|a[14:7], a[6:0]};
        wire [3:0] sig8 = {|code[6:3], code[2:0]};
        wire [31:23] w;
        wire weight_nonzero;
        wire [31:0] product;
        if (i < Lanes/4) begin : all_formats
            wire [1:0] quarter = col[BankBits-1-:2];
            assign a = vec[(quarter*(4*Lanes)+16*i)+:16];
            wire [31:16] hi = fmt == 1 ? data[16*i+:16] : data[32*i+16+:16];
            assign w = hi[31:23];
            wire [15:0] low = fmt == 1 ? 16'd0 : data[32*i+:16];
            wire [23:0] mb = fp8 ? {20'd0, sig8} : {|hi[30:23], hi[22:16], low};
            assign weight_nonzero = |mb;
            assign product = ma * mb;
        end else if (i < Lanes/2) begin : short_formats
            assign a = col[BankBits-1] ? vec[16*(i+Lanes/2)+:16] : vec[16*i+:16];
            wire [31:16] hi = data[16*i+:16];
            assign w = hi[31:23];
            wire [7:0] mb = fp8 ? {4'd0, sig8} : {|hi[30:23], hi[22:16]};
            assign weight_nonzero = |mb;
            wire [15:0] short_product = ma * mb;
            assign product = fp8 ? {16'd0, short_product} : {short_product, 16'd0};
        end else begin : fp8_only
            assign a = vec[16*i+:16];
            assign w = 0;
            assign weight_nonzero = |sig8;
            assign product = ma * sig8;
        end
        // A subnormal has no hidden one and uses the exponent of
        // the smallest normal. Its product can still reach the accumulator.
        wire [10:0] ex = |a[14:7] ? {3'b0, a[14:7]} : 11'd1;
        wire [10:0] wide_exp = |w[30:23] ? {3'b0, w[30:23]} : 11'd1;
        wire [10:0] ew = code[6:3] == 0 ? 11'd1 : {7'd0, code[6:3]};
        wire signed [10:0] s = fp8 ? $signed(
            ex + ew + {3'b0, scale} - 11'd215
        ) : $signed(
            ex + wide_exp - 11'd228
        );
        wire nz = (|ma) && weight_nonzero;
        assign invalid[i]=active && ((&a[14:7]) || (fp8 ? (&code[6:0]) : (&w[30:23])) ||
                                      (nz && s>(fp8 ? 83 : 63)));
        logic [31:0] prod;
        logic signed [10:0] shift;
        logic neg;
        wire [95:0] mag=shift < -31 ? 96'd0 :
            (shift<0 ? {64'd0,prod}>>(-shift[4:0]) : {64'd0,prod}<<shift[6:0]);
        always_ff @(posedge clk) begin
            if (take) begin
                prod  <= (active && nz) ? product : 32'd0;
                shift <= s;
                neg   <= a[15] ^ (fp8 ? code[7] : w[31]);
            end
            if (pipe[0]) term[i] <= neg ? $signed(ds_pkg::negate96(mag)) : $signed(mag);
        end
    end
    // Sign-extend at each tree level. The pipeline drains on every row;
    // bubbles in the memory response stream never advance the column twice.
    always_ff @(posedge clk) begin
        if (pipe[1]) for (integer j = 0; j < Lanes/2; j = j + 1) pair_sum[j] <= term[2*j] + term[2*j+1];
        if (pipe[2])
            for (integer j = 0; j < Lanes/4; j = j + 1) quad_sum[j] <= pair_sum[2*j] + pair_sum[2*j+1];
        if(pipe[3]) for(integer j=0;j<Groups;j=j+1)
            oct_sum[j]<=quad_sum[2*j]+quad_sum[2*j+1];
    end
    if(Lanes==32) begin : wide_tree
        logic signed [99:0] subtotal[0:1];
        logic signed [100:0] sum;
        always_ff @(posedge clk) begin
            if(pipe[4]) begin
                subtotal[0]<=oct_sum[0]+oct_sum[1];
                subtotal[1]<=oct_sum[2]+oct_sum[3];
            end
            if(pipe[5]) sum<=subtotal[0]+subtotal[1];
        end
        assign beat_sum=sum;
    end else begin : compact_tree
        assign beat_sum={{2{oct_sum[0][98]}},oct_sum[0]};
    end
    wire signed [101:0] total = beat_sum + $signed({{6{acc[95]}}, acc});
    wire invalid_scale = state==SCALE && ready && data[7:0]==255;
    wire invalid_input = take && (|invalid || (packed_scales && fp8 && scale==255));
    wire overflow = pipe[Stages-1] && total[101:96] != {6{total[95]}};
    // Q40.56 to binary32 with round-to-nearest-even.
    logic [95:0] magnitude, normalized;
    logic [6:0] exponent;
    wire [6:0] lead = |magnitude[95:64] ? {1'b1, ds_pkg::msb64(
        {32'd0, magnitude[95:64]}
    )} : {1'b0, ds_pkg::msb64(
        magnitude[63:0]
    )};
    wire bump = normalized[71] && (|normalized[70:0] || normalized[72]);
    wire [30:0] enc = {8'd71 + {1'b0, exponent}, normalized[94:72]} + {30'd0, bump};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= IDLE;
            row <= 0;
            ptr <= 0;
            srow <= 0;
            result <= 0;
            wr <= 0;
            col <= 0;
            fault <= 0;
            pipe <= 0;
        end else if (invalid_scale || invalid_input || overflow) begin
            // Terminate the local producer. The SoC blocks new commands
            // and its AXI bridges retain ownership of outstanding traffic.
            fault <= 1;
            state <= IDLE;
            pipe <= 0;
        end else begin
            pipe <= {pipe[Stages-2:0], take};
            // Keep an overflow sentinel until start. No excess push can
            // overwrite vector zero or wrap back to a legal K.
            if (push_x && wr <= 16'(MaxK)) wr <= wr + 1'b1;
            if (pipe[Stages-1]) acc <= total[95:0];
            case (state)
                IDLE:
                if (start) begin
                    fault <= 0;
                    wr <= 0;
                    row <= 0;
                    col <= 0;
                    acc <= 0;
                    ptr <= weights;
                    srow <= scales;
                    if(push || fmt==3 || nrows==0 || width_k==0 || width_k>16'(MaxK) ||
                       width_k[4:0]!=0 || wr!=width_k) begin
                        fault <= 1;
                        state <= IDLE;
                    end else if (fp8) state <= SCALE;
                    else state <= WEIGHT;
                end
                SCALE: if (ready) state <= WEIGHT;
                WEIGHT:
                if (ready) begin
                    ptr <= ptr + 48'(Lanes);
                    col <= last ? 15'd0 : next_col[14:0];
                    if (last) state <= DRAIN;
                    else if (fp8 && fill && (packed_scales ? next_col[7:0]==0 : next_col[4:0]==0)) state <= SCALE;
                end
                DRAIN: if (pipe == {1'b1,{(Stages-1){1'b0}}}) state <= ABS;
                ABS: begin
                    magnitude <= acc[95] ? ds_pkg::negate96(acc) : acc;
                    state <= NORMAL;
                end
                NORMAL: begin
                    exponent <= lead;
                    normalized <= magnitude << (7'd95 - lead);
                    state <= ENCODE;
                end
                ENCODE: begin
                    result <= normalized == 0 ? 32'd0 : {acc[95], enc};
                    state  <= OUTPUT_ROW;
                end
                OUTPUT_ROW:
                if (consume) begin
                    acc <= 0;
                    col <= 0;
                    row <= row + 1'b1;
                    if (&row[4:0]) srow <= srow + {37'd0, width_k[15:5]};
                    if (row + 1'b1 >= nrows) state <= IDLE;
                    else if (fp8 && (&row[4:0])) state <= SCALE;
                    else state <= WEIGHT;
                end
                default: begin
                    state <= IDLE;
                    fault <= 1;
                end
            endcase
        end
    end
endmodule
