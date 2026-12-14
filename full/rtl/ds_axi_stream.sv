// Read-only AXI4 master, single ordered ID. Transactions stop at 512-byte
// boundaries (and thus at every 4 KiB boundary). The local source may pause
// for scale loads. Never speculate outside the programmed shard.
module ds_axi_stream #(
    parameter integer Outstanding = 16
) (
    input logic clk, rst_n, clear, abort_stream,
    input logic request,
    input logic [47:0] address,
    input logic [34:0] span,
    input logic [5:0] size,
    input logic mapped,
    input logic [39:0] base, length,
    output logic ready,
    output logic [255:0] data,
    output logic fault, idle,
    output logic [39:0] araddr,
    output logic [7:0] arlen,
    output logic [2:0] arsize,
    output logic [1:0] arburst,
    output logic arvalid,
    input logic arready,
    input logic [255:0] rdata,
    input logic [1:0] rresp,
    input logic rlast, rvalid,
    output logic rready
);
    typedef enum logic [1:0] {Idle, Translate, Stream, Failed} state_t;
    state_t state;
    logic [47:0] expected;
    logic [34:0] remaining;
    logic [5:0] step;
    logic [39:0] issue_ptr;
    logic [30:0] issue_left, receive_left;
    logic [3:0] receive_index;
    logic [$clog2(Outstanding+1)-1:0] pending;
    logic [255:0] fifo[0:3];
    logic [1:0] head, tail;
    logic [2:0] fill;
    wire [40:0] physical={1'b0,base}+{1'b0,expected[39:0]};
    // Check the offset before relocation. base+offset+span can need 42 bits
    // on an invalid command, whereas offset+span always fits in 41.
    wire [40:0] logical_end={1'b0,expected[39:0]}+{6'd0,remaining};
    wire [40:0] limit={1'b0,base}+{1'b0,length};
    wire [40:0] aligned_end=(physical+{6'd0,remaining}+31)&~41'd31;
    wire [35:0] unused_low_extent={1'b0,remaining}+{31'b0,physical[4:0]}+36'd31;
    wire [4:0] space=5'd16-{1'b0,issue_ptr[8:5]};
    // The last shard word may have only 8, 16 or 24 mapped bytes.
    // Issue a separate narrow INCR burst and collect its aligned lanes.
    logic [1:0] tail_words, lane;
    logic [255:0] partial;
    wire narrow_issue=tail_words!=0 && issue_left==1;
    wire narrow_rx=tail_words!=0 && receive_left==1;
    wire [30:0] full_left=issue_left-{30'd0,tail_words!=0};
    wire [4:0] beats=narrow_issue ? 1 : full_left<{26'd0,space} ? full_left[4:0] : space;
    wire [255:0] lane_mask=256'hffffffffffffffff<<{lane,6'd0};
    wire [255:0] assembled=(partial & ~lane_mask) | (rdata & lane_mask);
    wire accepted=arvalid && arready;
    wire received=rvalid && rready;
    wire end_burst=narrow_rx ? lane+1'b1==tail_words :
        receive_index==15 || receive_left==1 || (tail_words!=0 && receive_left==2);
    wire push=received && (!narrow_rx || end_burst);
    // Drain by actual AXI transaction boundaries, including on a malformed RLAST.
    wire retire=received && rlast;
    wire [5:0] offset_next={1'b0,expected[4:0]}+step;
    wire available=fill>=(offset_next>32 ? 2 : 1);
    wire transfer=request && ready;
    wire pop=transfer && offset_next>=32;
    wire mismatch=address!=expected || size!=step || span!=remaining;
    wire [511:0] pair={fifo[head+2'd1],fifo[head]};
    assign data=256'(pair>>{expected[4:0],3'd0});
    assign ready=state==Stream && available && !mismatch;
    assign arburst=2'b01;
    assign rready=pending!=0 && (state==Failed || fill<4);
    assign idle=(state==Idle || state==Failed) && pending==0 && !arvalid;
    assign fault=state==Failed;

    always_ff @(posedge clk) begin
        if(!rst_n || (clear && idle)) begin
            state<=Idle;
            lane<=0; tail_words<=0; arsize<=0; pending<=0; arvalid<=0; araddr<=0; arlen<=0;
            fill<=0; head<=0; tail<=0; issue_left<=0; receive_left<=0;
            issue_ptr<=0; receive_index<=0; expected<=0; remaining<=0; step<=0;
        end else begin
            if(accepted) arvalid<=0;
            case({accepted,retire})
                2'b10: pending<=pending+1'b1;
                2'b01: pending<=pending-1'b1;
                default: pending<=pending;
            endcase
            if(received && narrow_rx) begin
                partial<=assembled;
                lane<=lane+1'b1;
            end
            if(push) begin
                receive_left<=receive_left-1'b1;
                receive_index<=receive_index+1'b1;
            end
            case(state)
                Idle: if(request) begin
                    expected<=address;
                    remaining<=span;
                    step<=size;
                    state<=Translate;
                end
                Translate: begin
                    if(!mapped || base[4:0]!=0 || length[2:0]!=0 || (step!=8 && step!=32) || remaining==0 ||
                        remaining[2:0]!=0 || (step==32 && remaining[4:0]!=0) ||
                        logical_end>{1'b0,length} || limit>(41'd1<<40)) state<=Failed;
                    else begin
                        tail_words<=aligned_end>limit ? limit[4:3] : 0;
                        lane<=0;
                        partial<=0;
                        issue_ptr<={physical[39:5],5'b0};
                        issue_left<=unused_low_extent[35:5];
                        receive_left<=unused_low_extent[35:5];
                        receive_index<=physical[8:5];
                        fill<=0; head<=0; tail<=0;
                        state<=Stream;
                    end
                end
                Stream: begin
                    // No dependency from ARREADY to ARVALID or RREADY.
                    if(!arvalid && issue_left!=0 && int'(pending)<Outstanding) begin
                        arvalid<=1;
                        araddr<=issue_ptr;
                        arsize<=narrow_issue ? 3'd3 : 3'd5;
                        arlen<=narrow_issue ? {6'd0,tail_words}-1'b1 : {3'd0,beats}-1'b1;
                        issue_ptr<=issue_ptr+{30'd0,beats,5'd0};
                        issue_left<=issue_left-{26'd0,beats};
                    end
                    if(push) begin
                        fifo[tail]<=narrow_rx ? assembled : rdata;
                        tail<=tail+1'b1;
                    end
                    if(pop) head<=head+1'b1;
                    case({push,pop})
                        2'b10: fill<=fill+1'b1;
                        2'b01: fill<=fill-1'b1;
                        default: fill<=fill;
                    endcase
                    if(transfer) begin
                        expected<=expected+{42'd0,step};
                        remaining<=remaining-{29'd0,step};
                        if(remaining=={29'd0,step}) state<=Idle;
                    end
                    if((received && (|rresp || rlast!=end_burst)) ||
                       (request && mismatch)) state<=Failed;
                end
                // Preserve any stalled AR and drain already issued reads.
                default: state<=Failed;
            endcase
            if(abort_stream && state!=Idle) state<=Failed;
        end
    end
endmodule
