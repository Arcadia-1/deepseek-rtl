// One weight stream, up to four independent FP8 projections. Lane zero is
// the existing SoC dense engine. The extra lanes have smaller vector banks.
// The CPU has drained its store queue and yields RAM until the last write ACK.
module ds_projection_dma (
    input logic clk, rst_n, active,
    input logic configure, launch,
    input logic [2:0] slot,
    input logic [31:0] arg,
    input logic [15:0] width_k,
    input logic [17:0] nrows,
    input logic [1:0] fmt,
    input logic [47:0] weights, scales,
    output logic busy, fault,
    output logic ram_valid,
    output logic [34:0] ram_addr,
    output logic [31:0] ram_wdata,
    output logic [3:0] ram_strb,
    input logic ram_ready,
    input logic [63:0] ram_rdata,
    output logic push, start, consume,
    output logic [15:0] x,
    input logic master_busy, master_valid, master_fault, master_request,
    input logic [31:0] master_result,
    input logic ready,
    input logic [255:0] data
);
    typedef enum logic [3:0] {Idle, Check, Fetch, Supply, Flush, Start, Run, Drain, Failed} state_t;
    state_t state;
    logic [31:0] src[0:3], dst[0:3];
    logic [7:0] programmed;
    logic [1:0] last, load_id, store_id;
    logic [3:0] mask;
    logic [15:0] remaining;
    logic [17:0] rows_left;
    logic [31:0] cursor;
    logic [31:0] pair_bf;
    logic [1:0] fraction;
    // Only the selected word belongs to this vector. A neighbour in the
    // first or last line may be outside the buffer entirely.
    wire bad_word = fraction[cursor[2]];
    logic pending;
    logic [31:0] saved[0:3];
    wire [3:0] requests, valids, errors, running;
    wire [31:0] values[0:3];
    assign requests[0] = master_request;
    assign valids[0] = master_valid;
    assign errors[0] = master_fault;
    assign running[0] = master_busy;
    assign values[0] = master_result;
    assign busy = state != Idle;
    wire q_valid, q_last, q_fault;
    assign fault = state == Failed || q_fault;
    wire load_word = active && !fault && q_valid;
    ds_fp8_block quantizer (
        .clk(clk), .rst_n(rst_n), .take(active && !fault && state==Supply && !bad_word),
        .sample(cursor[2] ? pair_bf[31:16] : pair_bf[15:0]),
        .end_vector(remaining==1), .valid(q_valid), .last(q_last),
        .result(x), .fault(q_fault)
    );
    assign push = load_word && load_id == 0;
    assign start = active && state == Start;
    assign consume = active && state == Run && !pending && master_valid;
    wire writing = pending && (state == Run || state == Drain);
    assign ram_valid = active && !fault && (state == Fetch || writing);
    assign ram_addr = {3'd0, writing ? dst[store_id] : cursor};
    assign ram_strb = writing ? 4'hf : 4'h0;
    assign ram_wdata = saved[store_id];

    // Match bf() in fw/model.h, including ties to even.
    function automatic [31:0] round_bf(input logic [31:0] v);
        logic inc;
        begin
            inc = v[15] && (v[16] || (|v[14:0]));
            round_bf = {v[31:16] + {15'd0,inc}, 16'd0};
        end
    endfunction

    for (genvar t=1; t<4; t=t+1) begin : companion
        wire [47:0] unused_addr;
        wire [34:0] unused_span;
        wire [5:0] unused_bytes;
        ds_dense #(.Lanes(32), .MaxK(8192)) dot (
            .clk(clk), .rst_n(rst_n), .push(load_word && load_id == t),
            .start(start && mask[t]), .x(x), .fmt(2'd2),
            .weights(weights), .scales(scales), .nrows(nrows), .width_k(width_k),
            .busy(running[t]), .request(requests[t]), .address(unused_addr),
            .read_bytes(unused_bytes), .stream_bytes(unused_span), .ready(ready), .data(data),
            .valid(valids[t]), .consume(consume), .result(values[t]), .fault(errors[t])
        );
    end
    // Check each descriptor before the first RAM transfer. The staging area
    // is ordinary low RAM. It excludes the bank aperture and the model map.
    wire [32:0] end_src = {1'b0,src[load_id]} + {15'd0,width_k,2'b0};
    wire [32:0] end_dst = {1'b0,dst[load_id]} + {13'd0,nrows,2'b0};
    // Compare each active destination only with its predecessors. Slot
    // three is checked against slots zero through two, never against itself.
    wire [2:0] collisions;
    for (genvar t=0; t<3; t=t+1) begin : check_overlap
        wire [32:0] other_end = {1'b0,dst[t]} + {13'd0,nrows,2'b0};
        assign collisions[t] = 2'(t) < load_id && {1'b0,dst[t]} < end_dst &&
                               {1'b0,dst[load_id]} < other_end;
    end
    wire malformed = fmt != 2 || nrows == 0 || width_k == 0 || width_k > 8192 ||
                     (|width_k[4:0]) || !programmed[{1'b0,load_id}] ||
                     !programmed[{1'b1,load_id}] || |collisions ||
                     src[load_id] < 65536 || dst[load_id] < 65536 ||
                     |src[load_id][1:0] || |dst[load_id][1:0] ||
                     end_src > ds_pkg::DmaRamEnd || end_dst > ds_pkg::DmaRamEnd;
    wire divergence = |(mask & (requests ^ {4{master_request}})) ||
                      |(mask & (valids ^ {4{master_valid}})) || (running & mask) != mask;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= Idle;
            programmed <= 0;
            pending <= 0;
            mask <= 0;
            store_id <= 0;
            load_id <= 0;
            cursor <= 0;
        end else if (active && !fault) begin
            if (writing && ram_ready) begin
                dst[store_id] <= dst[store_id] + 4;
                if (store_id == last) begin
                    pending <= 0;
                    store_id <= 0;
                end else store_id <= store_id + 1'b1;
            end
            case (state)
                Idle: begin
                    if (configure) begin
                        programmed[slot] <= 1;
                        if (slot[2]) dst[slot[1:0]] <= arg;
                        else src[slot[1:0]] <= arg;
                    end
                    if (launch) begin
                        last <= arg[1:0];
                        mask <= 4'hf >> (2'd3-arg[1:0]);
                        load_id <= 0;
                        if (|arg[31:2] || configure) state <= Failed;
                        else state <= Check;
                    end
                end
                Check: begin
                    if (malformed) state <= Failed;
                    else if (load_id == last) begin
                        programmed <= 0;
                        remaining <= width_k;
                        rows_left <= nrows;
                        cursor <= src[0];
                        load_id <= 0;
                        state <= Fetch;
                    end else load_id <= load_id + 1'b1;
                end
                Fetch: if (ram_ready) begin
                    pair_bf <= {ram_rdata[63:48],ram_rdata[31:16]};
                    fraction <= {|ram_rdata[47:32],|ram_rdata[15:0]};
                    state <= Supply;
                end
                Supply: begin
                    if (bad_word) state <= Failed;
                    else if (remaining == 1) state <= Flush;
                    else begin
                        cursor <= cursor + 4;
                        remaining <= remaining - 1'b1;
                        if (cursor[2]) state <= Fetch;
                    end
                end
                // Keep load_id stable until the final reconstructed sample
                // has been accepted by this slot's vector SRAM.
                Flush: if (q_valid && q_last) begin
                    if (load_id == last) state <= Start;
                    else begin
                        load_id <= load_id + 1'b1;
                        cursor <= src[load_id + 1'b1];
                        remaining <= width_k;
                        state <= Fetch;
                    end
                end
                Start: state <= Run;
                Run: begin
                    if (divergence || |(mask & errors)) state <= Failed;
                    else if (consume) begin
                        for (integer i=0; i<4; i=i+1) saved[i] <= round_bf(values[i]);
                        pending <= 1;
                        rows_left <= rows_left - 1'b1;
                        if (rows_left == 1) state <= Drain;
                    end
                end
                Drain: if (writing && ram_ready && store_id == last) state <= Idle;
                default: state <= Failed;
            endcase
        end
    end
endmodule
