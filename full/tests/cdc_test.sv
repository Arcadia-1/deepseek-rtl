// Dual-clock verification for ds_icg and ds_axi_cdc across skewed clock ratios.
module cdc_test #(parameter integer AddrBits = 3);
    // 1. ICG glitch-free gating and DFT scan bypass checks.
    logic icg_clk = 0;
    logic icg_en = 0;
    logic icg_test_en = 0;
    wire  icg_out;
    integer icg_edges = 0;

    ds_icg u_icg (
        .clk_i    (icg_clk),
        .en_i     (icg_en),
        .test_en_i(icg_test_en),
        .clk_o    (icg_out)
    );

    always @(posedge icg_out) icg_edges = icg_edges + 1;

    // 2. Dual-clock AXI4-Read CDC bridge under randomized backpressure.
    logic core_clk = 0;
    logic mem_clk = 0;
    logic hard_rst_n = 0;
    wire core_rst_n, mem_rst_n;
    integer mem_half = 3; // Swept between fast-mem (3) and slow-mem (7) vs core_half=5.

    always #5 core_clk = ~core_clk;
    always #(mem_half) mem_clk = ~mem_clk;

    logic         s_arvalid = 0;
    wire          s_arready;
    logic [ 39:0] s_araddr = 0;
    logic [  7:0] s_arlen = 0;
    logic [  2:0] s_arsize = 3'd5;
    logic [  1:0] s_arburst = 2'd1;
    wire          s_rvalid;
    logic         s_rready = 0;
    wire  [255:0] s_rdata;
    wire  [  1:0] s_rresp;
    wire          s_rlast;

    wire          m_arvalid;
    logic         m_arready = 0;
    wire  [ 39:0] m_araddr;
    wire  [  7:0] m_arlen;
    wire  [  2:0] m_arsize;
    wire  [  1:0] m_arburst;
    logic         m_rvalid = 0;
    wire          m_rready;
    logic [255:0] m_rdata = 0;
    logic [  1:0] m_rresp = 0;
    logic         m_rlast = 0;

    ds_axi_cdc #(.AddrBits(AddrBits)) dut (
        .hard_rst_n   (hard_rst_n),
        .core_clk     (core_clk),
        .core_rst_n   (core_rst_n),
        .s_axi_arvalid(s_arvalid),
        .s_axi_arready(s_arready),
        .s_axi_araddr (s_araddr),
        .s_axi_arlen  (s_arlen),
        .s_axi_arsize (s_arsize),
        .s_axi_arburst(s_arburst),
        .s_axi_rvalid (s_rvalid),
        .s_axi_rready (s_rready),
        .s_axi_rdata  (s_rdata),
        .s_axi_rresp  (s_rresp),
        .s_axi_rlast  (s_rlast),
        .mem_clk      (mem_clk),
        .mem_rst_n    (mem_rst_n),
        .m_axi_arvalid(m_arvalid),
        .m_axi_arready(m_arready),
        .m_axi_araddr (m_araddr),
        .m_axi_arlen  (m_arlen),
        .m_axi_arsize (m_arsize),
        .m_axi_arburst(m_arburst),
        .m_axi_rvalid (m_rvalid),
        .m_axi_rready (m_rready),
        .m_axi_rdata  (m_rdata),
        .m_axi_rresp  (m_rresp),
        .m_axi_rlast  (m_rlast)
    );

    // Protocol stability monitors on both clock domains.
    logic m_ar_held = 0;
    logic [52:0] m_ar_saved = 0;
    always @(posedge mem_clk or negedge mem_rst_n) begin
        if (!mem_rst_n) begin
            m_ar_held <= 0;
        end else begin
            if (m_ar_held) begin
                if (!m_arvalid || {m_araddr, m_arlen, m_arsize, m_arburst} !== m_ar_saved) begin
                    $display("FAIL mem-domain AR stability violation");
                    $fatal(1);
                end
            end
            m_ar_held <= m_arvalid && !m_arready;
            m_ar_saved <= {m_araddr, m_arlen, m_arsize, m_arburst};
        end
    end

    logic s_r_held = 0;
    logic [258:0] s_r_saved = 0;
    always @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            s_r_held <= 0;
        end else begin
            if (s_r_held) begin
                if (!s_rvalid || {s_rdata, s_rresp, s_rlast} !== s_r_saved) begin
                    $display("FAIL core-domain R stability violation");
                    $fatal(1);
                end
            end
            s_r_held <= s_rvalid && !s_rready;
            s_r_saved <= {s_rdata, s_rresp, s_rlast};
        end
    end

    // Memory-side responder queue.
    localparam integer NumBursts = 128;
    logic [39:0] exp_addr[0:NumBursts-1];
    logic [ 7:0] exp_len[0:NumBursts-1];
    integer accepted;
    always @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) accepted <= 0;
        else if (s_arvalid && s_arready) begin
            if (accepted>=NumBursts) $fatal(1,"extra input request");
            exp_addr[accepted] <= s_araddr;
            exp_len[accepted] <= s_arlen;
            accepted <= accepted+1;
        end
    end
    function automatic [255:0] payload(input logic [39:0] address, input integer beat);
        for (integer lane=0; lane<8; lane=lane+1)
            payload[32*lane+:32] = address[31:0] ^ {address[39:32],lane[7:0],beat[15:0]};
    endfunction
    logic [39:0] q_addr[0:NumBursts-1];
    logic [ 7:0] q_len[0:NumBursts-1];
    integer q_wr = 0, q_rd = 0;
    integer beat_idx = 0;
    integer mem_seed = 32'h1214_cafe;

    always @(posedge mem_clk or negedge mem_rst_n) begin
        if (!mem_rst_n) begin
            m_arready <= 0;
            m_rvalid <= 0;
            m_rdata <= 0;
            m_rresp <= 0;
            m_rlast <= 0;
            q_wr <= 0;
            q_rd <= 0;
            beat_idx <= 0;
        end else begin
            mem_seed <= mem_seed * 1103515245 + 12345;
            if (m_arvalid && m_arready) begin
                if (q_wr>=accepted || m_araddr !== exp_addr[q_wr] ||
                    m_arlen !== exp_len[q_wr] || m_arsize !== 3'd5 || m_arburst !== 2'd1)
                    $fatal(1,"wrong address transaction %0d",q_wr);
                q_addr[q_wr] <= m_araddr;
                q_len[q_wr] <= m_arlen;
                q_wr <= q_wr + 1;
            end
            m_arready <= (mem_seed[17:16] != 2'b00);

            if (m_rvalid && m_rready) begin
                if (beat_idx == q_len[q_rd]) begin
                    beat_idx <= 0;
                    q_rd <= q_rd + 1;
                    m_rvalid <= 0;
                end else begin
                    beat_idx <= beat_idx + 1;
                    m_rvalid <= 0;
                end
            end else if (!m_rvalid && q_rd < q_wr && mem_seed[19:18] != 2'b00) begin
                m_rvalid <= 1;
                m_rdata <= payload(q_addr[q_rd],beat_idx);
                m_rresp <= (q_rd[3:0] == 4'hf && beat_idx == q_len[q_rd]) ? 2'b10 : 2'b00;
                m_rlast <= (beat_idx == q_len[q_rd]);
            end
        end
    end

    task automatic run_ratio(input integer half_period);
        integer sent, recvd_bursts, recvd_beat, core_seed, timeout;
        begin
            @(negedge core_clk);
            mem_half = half_period;
            hard_rst_n = 0;
            s_arvalid = 0;
            s_rready = 0;
            repeat (6) @(posedge core_clk);
            repeat (6) @(posedge mem_clk);
            #1 hard_rst_n = 1;
            wait(core_rst_n && mem_rst_n);

            sent = 0;
            recvd_bursts = 0;
            recvd_beat = 0;
            core_seed = 32'h55aa_0001 ^ half_period;
            timeout = 0;

            while (recvd_bursts < NumBursts) begin
                @(posedge core_clk);
                timeout = timeout + 1;
                if (timeout > 200000) begin
                    $display("FAIL CDC timeout half_period=%0d sent=%0d recvd=%0d",
                             half_period, sent, recvd_bursts);
                    $fatal(1);
                end
                core_seed = core_seed * 1103515245 + 12345;

                // Issue AR bursts with randomized idle bubbles.
                if (s_arvalid && s_arready) begin
                    s_arvalid <= 0;
                end
                if (!s_arvalid && sent < NumBursts && core_seed[17:16] != 2'b00) begin
                    s_araddr <= {core_seed[15:8],4'd0,sent[15:0],12'd0};
                    s_arlen <= {4'd0, core_seed[23:20]};
                    s_arsize <= 3'd5;
                    s_arburst <= 2'd1;
                    s_arvalid <= 1;
                    sent = sent + 1;
                end

                // Check received R beats with randomized backpressure.
                if (s_rvalid && s_rready) begin
                    if (s_rdata !== payload(exp_addr[recvd_bursts],recvd_beat)) begin
                        $display("FAIL RDATA mismatch burst=%0d beat=%0d", recvd_bursts, recvd_beat);
                        $fatal(1);
                    end
                    if (s_rlast !== (recvd_beat == exp_len[recvd_bursts])) begin
                        $display("FAIL RLAST mismatch burst=%0d beat=%0d", recvd_bursts, recvd_beat);
                        $fatal(1);
                    end
                    if (s_rresp !== ((recvd_bursts[3:0] == 4'hf && recvd_beat == exp_len[recvd_bursts]) ? 2'b10 : 2'b00)) begin
                        $display("FAIL RRESP mismatch burst=%0d beat=%0d", recvd_bursts, recvd_beat);
                        $fatal(1);
                    end
                    if (s_rlast) begin
                        recvd_bursts = recvd_bursts + 1;
                        recvd_beat = 0;
                    end else begin
                        recvd_beat = recvd_beat + 1;
                    end
                end
                s_rready <= (core_seed[25:24] != 2'b00);
            end
            @(negedge core_clk);
            s_rready = 1;
            repeat (12) begin
                @(posedge core_clk);
                if (s_rvalid || m_arvalid || m_rvalid) $fatal(1,"trailing transaction");
            end
            if (accepted!=NumBursts || q_wr!=NumBursts || q_rd!=NumBursts)
                $fatal(1,"transaction count mismatch");
        end
    endtask

    initial begin
        // Initialize the transparent-low latch before counting.
        icg_en = 0; icg_test_en = 0;
        #5 icg_clk = 1; #5 icg_clk = 0;
        #1 icg_edges = 0;
        // Exercise ICG: disabled cycles must produce 0 edges; mid-high enable
        // toggle must not glitch; enabled + test_en cycles must match exactly.
        repeat (4) begin #5 icg_clk = 1; #5 icg_clk = 0; end
        if (icg_edges !== 0) begin $display("FAIL ICG leaked edge while disabled"); $fatal(1); end

        // Toggle en_i during high phase of clk_i -> must NOT cause an extra rising edge.
        #5 icg_clk = 1;
        #2 icg_en = 1;
        #3 icg_clk = 0; // negedge latches en_q=1
        if (icg_edges !== 0) begin $display("FAIL ICG glitched during high phase"); $fatal(1); end

        // Next 3 clock pulses must pass cleanly.
        repeat (3) begin #5 icg_clk = 1; #5 icg_clk = 0; end
        #1;
        if (icg_edges !== 3) begin $display("FAIL ICG enabled edges=%0d", icg_edges); $fatal(1); end

        // A change during the low phase affects the very next rising edge.
        icg_en = 0; icg_test_en = 0;
        #5 icg_clk = 1; #5 icg_clk = 0; #1;
        repeat (2) begin #5 icg_clk = 1; #5 icg_clk = 0; end
        #1;
        if (icg_edges !== 3) begin $display("FAIL ICG disable edges=%0d", icg_edges); $fatal(1); end

        // Test bypass can open during low, but must never truncate a pulse.
        icg_test_en = 1;
        #5 icg_clk = 1; #2 icg_test_en = 0;
        #1 if (icg_out !== 1) $fatal(1,"truncated clock pulse");
        #2 icg_clk = 0; #1 icg_test_en = 1;
        repeat (2) begin #5 icg_clk = 1; #5 icg_clk = 0; end
        #1;
        if (icg_edges !== 6) begin $display("FAIL ICG test_en edges=%0d", icg_edges); $fatal(1); end

        // Exercise AXI4-Read CDC under fast-mem (3 vs 5) and slow-mem (7 vs 5).
        run_ratio(3);
        run_ratio(7);

        $display("PASS ICG and CDC 256-burst stress, AddrBits=%0d",AddrBits);
        $finish;
    end
endmodule
