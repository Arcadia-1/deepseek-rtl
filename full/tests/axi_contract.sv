// Safety under arbitrary bus stalls and responses. No fairness assumptions.
module axi_contract(input wire clk, stop_issue,
    input wire ram_valid, ram_instr, weight_valid, mapped,
    input wire [39:0] base, length,
    input wire [34:0] ram_addr, input wire [31:0] ram_wdata, input wire [3:0] ram_strb,
    input wire [47:0] weight_addr, input wire [3:0] weight_bytes,
    input wire m_axi_arready,m_axi_awready,m_axi_wready,m_axi_rvalid,m_axi_bvalid,
    input wire [1:0] m_axi_rresp,m_axi_bresp,input wire [63:0] m_axi_rdata);
    reg rst_n=0;
    wire [39:0] m_axi_awaddr,m_axi_araddr;
    wire [2:0] m_axi_awprot,m_axi_arprot,fault;
    wire m_axi_awvalid,m_axi_wvalid,m_axi_bready,m_axi_arvalid,m_axi_rready;
    wire [63:0] m_axi_wdata,weight_data;
    wire [7:0] m_axi_wstrb;
    wire ram_ready,weight_ready;
    wire [63:0] ram_rdata;
    wire clear=0, quiescent;
    ds_axi_bridge dut(.base({base[39:3],3'd0}),.*);
    reg prev=0;
    always @(posedge clk) begin
        rst_n<=1; prev<=rst_n;
        if(rst_n) begin
            assert(!(weight_ready && ram_ready));
            if(stop_issue) assert(!ram_ready && !weight_ready);
            assert(!m_axi_arvalid || m_axi_araddr[2:0]==0);
            assert(m_axi_arprot[1:0]==0);
            if (m_axi_arvalid && (|m_axi_araddr[39:35])) assert(m_axi_arprot==0);
            assert(!m_axi_awvalid || (m_axi_awaddr[2:0]==0 && m_axi_awaddr[39:35]==0));
            assert(!m_axi_wvalid || ((|m_axi_wstrb[7:4]) ^ (|m_axi_wstrb[3:0])));
            assert(!(m_axi_arvalid && (m_axi_awvalid || m_axi_wvalid)));
            if(fault) assert(!(m_axi_arvalid || m_axi_awvalid || m_axi_wvalid ||
                               m_axi_rready || m_axi_bready || weight_ready || ram_ready));
        end
        if(prev) begin
            if($past(stop_issue)) begin
                assert(!ram_ready && !weight_ready);
                if($past((m_axi_rready && m_axi_rvalid) || (m_axi_bready && m_axi_bvalid)))
                    assert(quiescent);
                if(m_axi_arvalid)assert($past(m_axi_arvalid && !m_axi_arready));
                if(m_axi_awvalid)assert($past(m_axi_awvalid && !m_axi_awready));
                if(m_axi_wvalid)assert($past(m_axi_wvalid && !m_axi_wready));
            end
            if($past(m_axi_arvalid && !m_axi_arready))
                assert(m_axi_arvalid && $stable(m_axi_araddr) && $stable(m_axi_arprot));
            if($past(m_axi_awvalid && !m_axi_awready))
                assert(m_axi_awvalid && $stable(m_axi_awaddr));
            if($past(m_axi_wvalid && !m_axi_wready))
                assert(m_axi_wvalid && $stable(m_axi_wdata) && $stable(m_axi_wstrb));
            if($past(|fault)) assert($stable(fault));
            if($past(m_axi_rvalid && m_axi_rready && |m_axi_rresp))assert(fault==3);
            if($past(m_axi_bvalid && m_axi_bready && |m_axi_bresp))assert(fault==4);
            if($past(ram_ready || weight_ready))assert(!ram_ready && !weight_ready);
        end
    end
endmodule
