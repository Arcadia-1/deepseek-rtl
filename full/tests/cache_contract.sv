// Two cache rows, both word lanes and arbitrary 35-bit physical aliases.
// Model one symbolic RAM word. All other read data is unconstrained. The
// issuer holds stalled transactions, and DMA invalidates with the CPU idle.
module cache_contract (
    input wire clk, cpu_valid, look_read, look_store, ram_ready, invalidate,
    input wire [1:0] look_index, invalidate_index,
    input wire [34:2] physical_word, watched,
    input wire [3:0] strb,
    input wire [31:0] wdata, dma_value,
    input wire [63:0] unrelated,
    output wire exercised
);
    reg rst_n=0, past_valid=0;
    reg [31:0] model;
    wire cpu_ready, ram_valid;
    wire [31:0] cpu_data;
    wire same_line = physical_word[34:3]==watched[34:3];
    wire same_word = physical_word==watched;
    wire [63:0] ram_rdata = !same_line ? unrelated :
        watched[2] ? {model,unrelated[31:0]} : {unrelated[63:32],model};
    ds_cpu_cache #(.IndexBits(2), .Line64(1'b1)) dut(.*);
    wire commit = ram_valid && ram_ready;
    wire store = |strb;
    wire read_done = cpu_valid && cpu_ready && !store && same_word;
    reg loaded=0, peer_stored=0, response=0;
    // A separate SAT query must reach a fill, full store to the sibling
    // and immediate cache hit on the watched word without another refill.
    assign exercised = rst_n && peer_stored && read_done && !response;
    always @(posedge clk) begin
        rst_n <= 1;
        past_valid <= rst_n;
        response <= rst_n && commit;
        if (past_valid) begin
            assume($stable(watched));
            if ($past(cpu_valid && !cpu_ready)) begin
                assume(cpu_valid);
                assume($stable(physical_word));
                assume($stable(strb));
                assume($stable(wdata));
            end
        end
        if (rst_n) begin
            assume(!(invalidate && cpu_valid));
            if (invalidate && invalidate_index[1]==watched[3]) model <= dma_value;
            if (commit && store && same_word)
                for (integer i=0; i<4; i=i+1)
                    if (strb[i]) model[8*i+:8] <= wdata[8*i+:8];
            if (read_done) assert(cpu_data==model);
            if (invalidate) begin
                assert(!ram_valid && !cpu_ready);
                loaded <= 0;
                peer_stored <= 0;
            end else if (commit) begin
                loaded <= same_line && !store;
                peer_stored <= loaded && same_line && !same_word && (&strb);
            end
        end
    end
endmodule
