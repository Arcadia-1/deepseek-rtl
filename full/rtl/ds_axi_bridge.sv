// AXI4-Lite master. One registered transaction at a time, fair arbitration.
// Local requests are held to completion. Two aligned reads serve an unaligned
// weight word. Never read past the end of a pinned shard, even across 4 KiB.
module ds_axi_bridge (
    input logic clk,
    input logic rst_n,
    input logic clear, stop_issue,
    input logic mapped,
    input logic [39:0] base,
    input logic [39:0] length,
    output logic quiescent,
    input logic ram_valid, ram_instr,
    output logic ram_ready,
    input logic [34:0] ram_addr,
    input logic [31:0] ram_wdata,
    input logic [3:0] ram_strb,
    output logic [63:0] ram_rdata,
    input logic weight_valid,
    output logic weight_ready,
    input logic [3:0] weight_bytes,
    input logic [47:0] weight_addr,
    output logic [63:0] weight_data,
    output logic [2:0] fault,
    output logic [39:0] m_axi_awaddr,
    output logic [2:0] m_axi_awprot,
    output logic m_axi_awvalid,
    input logic m_axi_awready,
    output logic [63:0] m_axi_wdata,
    output logic [7:0] m_axi_wstrb,
    output logic m_axi_wvalid,
    input logic m_axi_wready,
    input logic [1:0] m_axi_bresp,
    input logic m_axi_bvalid,
    output logic m_axi_bready,
    output logic [39:0] m_axi_araddr,
    output logic [2:0] m_axi_arprot,
    output logic m_axi_arvalid,
    input logic m_axi_arready,
    input logic [63:0] m_axi_rdata,
    input logic [1:0] m_axi_rresp,
    input logic m_axi_rvalid,
    output logic m_axi_rready
);
    typedef enum logic [2:0] {
        IDLE = 0,
        AR = 1,
        RX = 2,
        TX = 3,
        RESP = 4,
        ACK = 5,
        FAILED = 6,
        XLATE = 7
    } state_t;
    logic [2:0] offset;
    state_t state;
    logic weight, second, need_high, aw_pending, w_pending;
    logic [39:0] addr;
    logic [63:0] lo, value;
    wire [7:0] unused_slot = weight_addr[47:40];  // decoded by ds_weight_map
    logic [39:0] logical_addr;
    logic [3:0] count;
    wire [39:0] aligned = {logical_addr[39:3], 3'b0};
    wire [40:0] end_byte = {1'b0, logical_addr} + {37'd0, count};
    wire split = {1'b0, logical_addr[2:0]} + count > 4'd8;
    // A one-cycle stop can precede acceptance of a stalled AXI channel.
    // Finish the posted transfer, discard the local completion and still
    // report any bus error. Never issue the unposted half of a split read.
    logic cancelled;
    wire discard = stop_issue || cancelled;
    always_ff @(posedge clk) begin
        if (!rst_n || state == IDLE || (clear && quiescent)) cancelled <= 0;
        else if (stop_issue) cancelled <= 1;
    end
    assign quiescent = state == IDLE || state == FAILED;
    wire choose_weight = weight_valid && (!ram_valid || !weight);
    assign ram_ready = state == ACK && !weight && !discard;
    assign weight_ready = state == ACK && weight && !discard;
    assign weight_data = value;
    assign ram_rdata = value;
    assign m_axi_araddr = addr;
    assign m_axi_awaddr = addr;
    assign m_axi_awprot = 3'b000;
    assign m_axi_arvalid = state == AR;
    assign m_axi_rready = state == RX;
    assign m_axi_awvalid = state == TX && aw_pending;
    assign m_axi_wvalid = state == TX && w_pending;
    assign m_axi_bready = state == RESP;
    wire [  5:0] shift_bits = {offset, 3'd0};
    wire [127:0] joined = second ? {m_axi_rdata, lo} : {64'd0, m_axi_rdata};
    always_ff @(posedge clk) begin
        if (!rst_n || (clear && quiescent)) begin
            state <= IDLE;
            weight <= 0;
            fault <= 0;
            aw_pending <= 0;
            w_pending <= 0;
            addr <= 0;
            offset <= 0;
            second <= 0;
            need_high <= 0;
            count <= 0;
            logical_addr <= 0;
            m_axi_arprot <= 0;
            m_axi_wstrb <= 0;
            m_axi_wdata <= 0;
        end else
            case (state)
                IDLE:
                if (!stop_issue && (ram_valid || weight_valid)) begin
                    weight <= choose_weight;
                    m_axi_arprot <= {!choose_weight && ram_instr,2'b00};
                    second <= 0;
                    if (choose_weight) begin
                        offset <= weight_addr[2:0];
                        logical_addr <= weight_addr[39:0];
                        count <= weight_bytes;
                        state <= XLATE;
                    end else begin
                        addr <= {5'd0, ram_addr[34:3], 3'd0};
                        offset <= ram_addr[2:0];
                        need_high <= 0;
                        if (|ram_addr[1:0]) begin
                            fault <= 2;
                            state <= FAILED;
                        end else if (|ram_strb) begin
                            aw_pending <= 1;
                            w_pending <= 1;
                            state <= TX;
                            m_axi_wdata <= {2{ram_wdata}};
                            m_axi_wstrb <= ram_addr[2] ? {ram_strb, 4'd0} : {4'd0, ram_strb};
                        end else state <= AR;
                    end
                end
                XLATE: if (stop_issue) state <= IDLE;
                else begin
                    addr <= base + aligned;
                    need_high <= split;
                    if (!mapped || count == 0 || count > 8 || end_byte > {1'b0, length}) begin
                        fault <= 1;
                        state <= FAILED;
                    end else state <= AR;
                end
                AR: if (m_axi_arready) state <= RX;
                RX:
                if (m_axi_rvalid) begin
                    if (|m_axi_rresp) begin
                        fault <= 3;
                        state <= FAILED;
                    end else if (discard) state <= IDLE;
                    else if (need_high && !second) begin
                        lo <= m_axi_rdata;
                        second <= 1;
                        addr <= addr + 8;
                        state <= AR;
                    end else begin
                        value <= weight ? 64'(joined >> shift_bits) : m_axi_rdata;
                        state <= ACK;
                    end
                end
                TX: begin
                    if (m_axi_awready) aw_pending <= 0;
                    if (m_axi_wready) w_pending <= 0;
                    if ((!aw_pending || m_axi_awready) && (!w_pending || m_axi_wready))
                        state <= RESP;
                end
                RESP:
                if (m_axi_bvalid) begin
                    if (|m_axi_bresp) begin
                        fault <= 4;
                        state <= FAILED;
                    end else if (discard) state <= IDLE;
                    else state <= ACK;
                end
                ACK: state <= IDLE;
                FAILED: state <= FAILED;
                default: begin
                    fault <= 5;
                    state <= FAILED;
                end
            endcase
    end
endmodule
