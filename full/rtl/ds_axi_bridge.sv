// AXI4-Lite master. One registered transaction at a time, fair arbitration.
// Local requests are held to completion. Two aligned reads serve an unaligned
// weight word. Never read past the end of a pinned shard, even across 4 KiB.
module ds_axi_bridge (
    input wire clk, resetn,
    input wire ram_valid, output wire ram_ready,
    input wire [34:0] ram_addr, input wire [31:0] ram_wdata,
    input wire [3:0] ram_strb, output wire [31:0] ram_rdata,
    input wire weight_valid, output wire weight_ready,
    input wire [3:0] weight_bytes,
    input wire [47:0] weight_addr, output wire [63:0] weight_data,
    output reg [2:0] fault,
    output wire [39:0] m_axi_awaddr, output wire [2:0] m_axi_awprot,
    output wire m_axi_awvalid, input wire m_axi_awready,
    output reg [63:0] m_axi_wdata, output reg [7:0] m_axi_wstrb,
    output wire m_axi_wvalid, input wire m_axi_wready,
    input wire [1:0] m_axi_bresp, input wire m_axi_bvalid, output wire m_axi_bready,
    output wire [39:0] m_axi_araddr, output wire [2:0] m_axi_arprot,
    output wire m_axi_arvalid, input wire m_axi_arready,
    input wire [63:0] m_axi_rdata, input wire [1:0] m_axi_rresp,
    input wire m_axi_rvalid, output wire m_axi_rready
);
    localparam [2:0] IDLE=0, AR=1, RX=2, TX=3, RESP=4, ACK=5, FAILED=6;
    reg [2:0] state, offset;
    reg weight, second, need_high, aw_pending, w_pending;
    reg [39:0] addr;
    reg [63:0] lo, value;
    wire [39:0] base,length;
    ds_weight_map translation(.slot(weight_addr[47:40]),.base(base),.length(length));
    wire [39:0] aligned={weight_addr[39:3],3'b0};
    wire split={1'b0,weight_addr[2:0]}+weight_bytes>4'd8;
    wire choose_weight=weight_valid && (!ram_valid || !weight);
    assign ram_ready=state==ACK && !weight;
    assign weight_ready=state==ACK && weight;
    assign weight_data=value;
    assign ram_rdata=value[31:0];
    assign m_axi_araddr=addr;
    assign m_axi_awaddr=addr;
    assign m_axi_arprot=3'b000;
    assign m_axi_awprot=3'b000;
    assign m_axi_arvalid=state==AR;
    assign m_axi_rready=state==RX;
    assign m_axi_awvalid=state==TX && aw_pending;
    assign m_axi_wvalid=state==TX && w_pending;
    assign m_axi_bready=state==RESP;
    wire [5:0] shift_bits={offset,3'd0};
    wire [127:0] joined=second ? {m_axi_rdata,lo} : {64'd0,m_axi_rdata};
    always @(posedge clk) begin
        if(!resetn) begin
            state<=IDLE; weight<=0; fault<=0;
            aw_pending<=0; w_pending<=0;
        end else case(state)
            IDLE: if(ram_valid || weight_valid) begin
                weight<=choose_weight;
                second<=0;
                if(choose_weight) begin
                    offset<=weight_addr[2:0];
                    addr<=base+aligned;
                    need_high<=split && (aligned+40'd8<length);
                    if(weight_addr[39:0]>=length || weight_bytes==0 || weight_bytes>8) begin fault<=1; state<=FAILED; end
                    else state<=AR;
                end else begin
                    addr<={5'd0,ram_addr[34:3],3'd0};
                    offset<=ram_addr[2:0]; need_high<=0;
                    if(|ram_addr[1:0]) begin fault<=2; state<=FAILED; end
                    else if(|ram_strb) begin
                        aw_pending<=1; w_pending<=1; state<=TX;
                        m_axi_wdata<={2{ram_wdata}};
                        m_axi_wstrb<=ram_addr[2] ? {ram_strb,4'd0} : {4'd0,ram_strb};
                    end else state<=AR;
                end
            end
            AR: if(m_axi_arready) state<=RX;
            RX: if(m_axi_rvalid) begin
                if(|m_axi_rresp) begin fault<=3; state<=FAILED; end
                else if(need_high && !second) begin
                    lo<=m_axi_rdata; second<=1; addr<=addr+8; state<=AR;
                end else begin
                    value<=64'(joined>>shift_bits); state<=ACK;
                end
            end
            TX: begin
                if(m_axi_awready) aw_pending<=0;
                if(m_axi_wready) w_pending<=0;
                if((!aw_pending || m_axi_awready) && (!w_pending || m_axi_wready)) state<=RESP;
            end
            RESP: if(m_axi_bvalid) begin
                if(|m_axi_bresp) begin fault<=4; state<=FAILED; end
                else state<=ACK;
            end
            ACK: state<=IDLE;
            FAILED: state<=FAILED;
            default: begin fault<=5; state<=FAILED; end
        endcase
    end
endmodule
