// Arbitrary 40-bit mapping, offset and 35-bit transfer. Check the very first
// AR against a separate 42-bit oracle, including invalid commands that wrap
// both the physical address and the physical end. Hold ARREADY low.
module stream_bounds(
    input logic clk, mapped_in, wide_in,
    input logic [39:0] base_in, length_in, offset_in,
    input logic [34:0] bytes_in
);
    logic [2:0] cycle=0;
    logic mapped, wide;
    logic [39:0] base, length, offset;
    logic [34:0] bytes;
    wire fault, arvalid;
    wire [39:0] araddr;
    wire [7:0] arlen;
    wire [2:0] arsize;
    wire [41:0] start_addr={2'b0,base}+{2'b0,offset};
    wire [41:0] stop_addr=start_addr+{7'b0,bytes};
    wire [41:0] limit={2'b0,base}+{2'b0,length};
    wire [41:0] burst_end={2'b0,araddr}+(({34'b0,arlen}+42'd1)<<arsize);
    wire legal=mapped && base[4:0]==0 && length[2:0]==0 &&
               bytes!=0 && (wide ? bytes[4:0]==0 : bytes[2:0]==0) &&
               stop_addr<=limit && limit<=(42'd1<<40);

    ds_axi_stream dut (
        .clk(clk), .rst_n(cycle!=0), .clear(1'b0), .abort_stream(1'b0), .stop_issue(1'b0),
        .request(1'b1), .address({8'd1,offset}), .size(wide ? 6'd32 : 6'd8),
        .span(bytes), .mapped(mapped), .base(base), .length(length),
        .arready(1'b0), .rdata(256'd0), .rvalid(1'b0), .rlast(1'b0), .rresp(2'd0),
        .arvalid(arvalid), .araddr(araddr), .arsize(arsize), .arlen(arlen), .fault(fault)
    );
    always @(posedge clk) begin
        if(cycle==0) begin
            base<=base_in;
            length<=length_in;
            offset<=offset_in;
            bytes<=bytes_in;
            mapped<=mapped_in;
            wide<=wide_in;
        end
        if(cycle<6) cycle<=cycle+1'b1;
        if(cycle>=1 && cycle<5) assert(!arvalid);
        if(cycle>=5) begin
            assert(arvalid==legal);
            assert(fault==!legal);
            if(legal) begin
                assert(araddr=={start_addr[39:5],5'd0} && araddr>=base);
                assert(burst_end<=limit && burst_end>start_addr);
            end
        end
    end
endmodule
