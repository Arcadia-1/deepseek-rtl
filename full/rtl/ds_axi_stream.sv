// Read-only AXI4 master, single ordered ID. Transactions stop at 512-byte
// boundaries (and thus at every 4 KiB boundary). The local source may pause
// for scale loads. Never speculate outside the programmed shard.
module ds_axi_stream #(
    parameter integer Outstanding = 16
) (
    input logic clk, rst_n, clear, abort_stream, stop_issue,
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
    typedef enum logic [2:0] {Idle, Translate, Bounds, Stream, Failed, Drain} state_t;
    state_t state;
    logic [47:0] expected;
    logic [34:0] remaining;
    logic [5:0] step;
    logic [39:0] issue_ptr;
    logic [30:0] issue_left, receive_left;
    logic [3:0] receive_index;
    logic [$clog2(Outstanding+1)-1:0] pending;
    // Two visible words support unaligned reads. Spill up to 30 more
    // into a synchronous 1R1W memory, with no read/write collisions.
    logic [4:0] head, tail;
    logic [5:0] fill;
    logic [255:0] first, second;
    wire [255:0] fetched;
    logic fetched_valid;
    wire [255:0] lookahead = fetched_valid ? fetched : second;
    wire [39:0] physical=base+expected[39:0];
    // Check the offset before relocation. base+offset+span can need 42 bits
    // on an invalid command, whereas offset+span always fits in 41.
    wire [40:0] logical_end={1'b0,expected[39:0]}+{6'd0,remaining};
    wire [40:0] limit={1'b0,base}+{1'b0,length};
    logic [40:0] end_q;
    logic [39:0] length_q;
    logic illegal_q;
    wire bad_bounds = illegal_q || end_q>{1'b0,length_q};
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
    wire [511:0] pair={lookahead,first};
    wire [255:0] incoming=narrow_rx ? assembled : rdata;
    wire spill=state==Stream && push && (pop ? fill>=3 : fill>=2);
    wire refill=pop && fill>=3;
    ds_sram_dp #(.Width(256),.Depth(32)) backlog (
        .clk(clk),.we(spill),.wa(tail),.wd(incoming),
        .re(refill),.ra(head),.rd(fetched));
    wire failed_rx=received && (|rresp || rlast!=end_burst);
    wire bad_command=request && mismatch;
    // Reserve the credit for an AR accepted this cycle as well.
    wire credit=int'(pending)+int'(accepted)<Outstanding;
    assign data=256'(pair>>{expected[4:0],3'd0});
    assign ready=state==Stream && available && !mismatch && !stop_issue && !abort_stream;
    assign arburst=2'b01;
    assign rready=pending!=0 && (state==Failed || state==Drain || fill<32);
    assign idle=(state==Idle || state==Failed || state==Drain) && pending==0 && !arvalid;
    assign fault=state==Failed;

`ifdef FORMAL
    // Only a stop during an active command can turn a response into a
    // drain. A stop in Idle must never suppress checks on the next command.
    logic past_active = 0;
    // The head pair is outside the SRAM ring. The distance is modulo
    // 32 and never exceeds 30, even on a simultaneous pop and refill.
    wire [4:0] stored_words = fill > 2 ? 5'(fill - 6'd2) : 5'd0;
    always @(posedge clk) begin
        past_active <= rst_n;
        if (rst_n) begin
            assert(int'(pending) + int'(arvalid) <= Outstanding);
            assert(fill <= 32);
            assert(tail == 5'(head + stored_words));
            assert(!fetched_valid || fill >= 2);
            assert(!(refill && spill && head == tail));
            assert(!rready || pending != 0);
            if (past_active) begin
                // Stop, abort and premature clear preserve all outstanding
                // requests. Only an accepted RLAST retires a read.
                assert(int'(pending) == int'($past(pending)) +
                       {31'd0,$past(accepted)} - {31'd0,$past(retire)});
                if ($past(failed_rx || (state==Stream && bad_command)))
                    assert(fault);
                if ($past(abort_stream && state!=Idle && !(clear && idle)))
                    assert(fault);
                if ($past(state==Stream && stop_issue && !abort_stream &&
                          !failed_rx && !bad_command)) assert(state==Drain);
            end
        end
    end
`endif

    always_ff @(posedge clk) begin
        if(!rst_n || (clear && idle)) begin
            state<=Idle;
            fetched_valid<=0;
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
                Idle: if(request && !stop_issue && !abort_stream) begin
                    expected<=address;
                    remaining<=span;
                    step<=size;
                    state<=Translate;
                end
                Translate: begin
                    // Capture the synchronous map result once. The map port
                    // may subsequently be used for a different scale read.
                    illegal_q<=!mapped || base[4:0]!=0 || length[2:0]!=0 ||
                        (step!=8 && step!=32) || remaining==0 || remaining[2:0]!=0 ||
                        (step==32 && remaining[4:0]!=0) || limit>(41'd1<<40);
                    end_q<=logical_end;
                    length_q<=length;
                    issue_ptr<={physical[39:5],5'b0};
                    issue_left<=unused_low_extent[35:5];
                    receive_left<=unused_low_extent[35:5];
                    receive_index<=physical[8:5];
                    state<=Bounds;
                end
                Bounds: begin
                    if(bad_bounds) state<=Failed;
                    else begin
                        // Base is 32-byte aligned. Only an end in the final
                        // partial word requires a narrow transaction.
                        tail_words<=end_q>{1'b0,length_q[39:5],5'b0} ? length_q[4:3] : 0;
                        lane<=0;
                        partial<=0;
                        fill<=0; head<=0; tail<=0; fetched_valid<=0;
                        state<=Stream;
                    end
                end
                Stream: begin
                    // No dependency from ARREADY to ARVALID or RREADY.
                    if((!arvalid || arready) && issue_left!=0 && credit &&
                       !stop_issue && !abort_stream && !failed_rx && !bad_command) begin
                        arvalid<=1;
                        araddr<=issue_ptr;
                        arsize<=narrow_issue ? 3'd3 : 3'd5;
                        arlen<=narrow_issue ? {6'd0,tail_words}-1'b1 : {3'd0,beats}-1'b1;
                        issue_ptr<=issue_ptr+{30'd0,beats,5'd0};
                        issue_left<=issue_left-{26'd0,beats};
                    end
                    if(spill) tail<=tail+1'b1;
                    if(refill) head<=head+1'b1;
                    fetched_valid<=refill;
                    if(fetched_valid) second<=fetched;
                    if(pop && fill>=2) first<=lookahead;
                    if(push && !spill) begin
                        if(fill==0 || (pop && fill==1)) first<=incoming;
                        else second<=incoming;
                    end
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
                end
                // Preserve any stalled AR and drain already issued reads.
                Drain: begin
                    // Discard payloads but advance the same response geometry.
                    // pending tracks actual RLAST, independent of expected length.
                    if (push) begin
                        receive_left<=receive_left-1'b1;
                        receive_index<=receive_index+1'b1;
                    end
                end
                default: state<=Failed;
            endcase
            // A cancellation can never overwrite a response or command error.
            if ((abort_stream && state!=Idle) || failed_rx ||
                (state==Stream && bad_command)) state<=Failed;
            else if (stop_issue && (state==Translate || state==Stream ||
                     (state==Bounds && !bad_bounds)))
                state<=Drain;
        end
    end
endmodule
