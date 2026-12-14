// No assumptions on AXI backpressure. Model a programmed 64KiB shard.
module stream_contract (
    input wire clk, stop_issue, request, arready, rvalid, rlast,
    input wire [1:0] rresp,
    input wire [15:0] offset, bytes,
    input wire wide
);
    logic rst_n=0, past_valid=0;
    wire [39:0] araddr;
    wire [7:0] arlen;
    wire [2:0] arsize;
    wire [1:0] arburst;
    wire arvalid, rready, fault, idle, ready;
    wire [255:0] data;
    localparam logic [39:0] Base=40'h0812340000;
    ds_axi_stream #(.Outstanding(4)) dut(
        .clk(clk),.rst_n(rst_n),.clear(1'b0),.abort_stream(1'b0),.stop_issue(stop_issue),
        .request(request),.address({8'd1,24'd0,offset}),.size(wide?6'd32:6'd8),
        .span({19'd0,bytes}),.mapped(1'b1),.base(Base),.length(40'd65528),
        .ready(ready),.data(data),.fault(fault),.idle(idle),
        .araddr(araddr),.arlen(arlen),.arsize(arsize),.arburst(arburst),
        .arvalid(arvalid),.arready(arready),.rvalid(rvalid),.rready(rready),
        .rdata(256'd0),.rresp(rresp),.rlast(rlast));
    wire [12:0] burst_bytes=({5'd0,arlen}+1'b1)<<arsize;
    always @(posedge clk) begin
        rst_n<=1;
        past_valid<=rst_n;
        if(rst_n && arvalid) begin
            assert(arburst==1 && arlen<16);
            assert(arsize==5 || arsize==3);
            assert(araddr[4:0]==0 && araddr>=Base);
            assert({1'b0,araddr[11:0]}+burst_bytes<=4096);
            assert(araddr+burst_bytes<=Base+65528);
        end
        if(past_valid) begin
            if($past(arvalid && !arready)) begin
                assert(arvalid && $stable(araddr));
                assert($stable(arlen) && $stable(arsize));
            end
            if($past(fault)) assert(fault && !ready);
            if($past(stop_issue) && arvalid) assert($past(arvalid && !arready));
            // The active-stream response, FIFO and credit invariants live
            // in ds_axi_stream, where the drain state is directly visible.
        end
    end
endmodule
