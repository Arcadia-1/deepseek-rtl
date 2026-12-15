// No fairness, backpressure, mapping or response assumptions. Only the
// address checks depend on a bounded walk from a programmed shard base.
module stream_contract #(
    parameter integer Outstanding = 16,
    parameter integer CheckBounds = 1
) (
    input wire clk, stop_issue, request, arready, rvalid, rlast,
    input wire clear, abort_stream, mapped,
    input wire [1:0] rresp,
    input wire [15:0] offset, bytes,
    input wire wide,
    output wire recovered, saturated
);
    logic rst_n=0, past_valid=0;
    wire [39:0] araddr;
    wire [7:0] arlen;
    wire [2:0] arsize;
    wire [1:0] arburst;
    wire arvalid, rready, fault, idle, ready;
    wire [255:0] data;
    localparam logic [39:0] Base=40'h0812340000;
    ds_axi_stream #(.Outstanding(Outstanding)) dut(
        .clk(clk),.rst_n(rst_n),.clear(clear),.abort_stream(abort_stream),.stop_issue(stop_issue),
        .request(request),.address({8'd1,24'd0,offset}),.size(wide?6'd32:6'd8),
        .span({19'd0,bytes}),.mapped(mapped),.base(Base),.length(40'd65528),
        .ready(ready),.data(data),.fault(fault),.idle(idle),
        .araddr(araddr),.arlen(arlen),.arsize(arsize),.arburst(arburst),
        .arvalid(arvalid),.arready(arready),.rvalid(rvalid),.rready(rready),
        .rdata(256'd0),.rresp(rresp),.rlast(rlast));
    wire [12:0] burst_bytes=({5'd0,arlen}+1'b1)<<arsize;
    wire accepted = arvalid && arready;
    wire retired = rvalid && rready && rlast;

    // Independent reachability queries. Neither restricts the safety runs.
    logic [5:0] in_flight=0;
    logic [2:0] phase=0;
    assign saturated = in_flight==Outstanding && !arvalid && rready && !fault && !idle;
    assign recovered = phase==6 && !fault && request && ready;
    always @(posedge clk) begin
        rst_n<=1;
        past_valid<=rst_n;
        if (rst_n) begin
            in_flight <= in_flight + accepted - retired;
            if (CheckBounds) begin
                assert(in_flight + arvalid <= Outstanding);
                if (rready) assert(in_flight != 0);
                if (idle) assert(in_flight == 0);
            end
            case (phase)
                0: if (arvalid && !arready && !fault && clear && abort_stream) phase<=1;
                1: if (fault && accepted) phase<=2;
                2: if (fault && retired && clear) phase<=3;
                3: if (fault && idle && clear) phase<=4;
                4: if (!fault && accepted) phase<=5;
                5: if (!fault && retired && rresp==0) phase<=6;
                default: phase<=phase;
            endcase
            if (stop_issue || abort_stream || fault || idle) assert(!ready);
            if (idle) assert(!arvalid && !rready);
            if (CheckBounds && arvalid) begin
                assert(arburst==1 && arlen<16);
                assert(arsize==5 || arsize==3);
                assert(araddr[4:0]==0 && araddr>=Base);
                assert({1'b0,araddr[11:0]}+burst_bytes<=4096);
                assert(araddr+burst_bytes<=Base+65528);
            end
        end
        if(past_valid) begin
            if($past(arvalid && !arready)) begin
                assert(arvalid && $stable(araddr));
                assert($stable(arlen) && $stable(arsize) && $stable(arburst));
            end
            if($past(clear && idle)) assert(!fault && idle && !ready);
            if($past(fault && !(clear && idle))) assert(fault && !ready);
            if($past(stop_issue || abort_stream) && arvalid)
                assert($past(arvalid && !arready));
            if($past(rvalid && rready && (|rresp))) assert(fault);
        end
    end
endmodule
