// Four rows keep the proof small. The production CPU can supply a stale
// or absent probe, but must hold a demand until completion or reset.
module stack_contract (
    input wire clk, valid, look_read, restart,
    input wire [1:0] index, look_index, watched,
    input wire [3:0] strb,
    input wire [31:0] wdata,
    output wire exercised
);
    reg started=0;
    wire rst_n=started && !restart;
    wire ready;
    wire [31:0] rdata;
    ds_stack_ram #(.IndexBits(2)) dut(.*);
    reg [2:0] age=0;
    reg [31:0] model=0;
    reg modified=0, restarted=0;
    wire read_done=valid && ready && !(|strb) && index==watched;
    assign exercised=restarted && read_done && rdata==0;
    always @(posedge clk) begin
        started <= 1;
        if (started) assume($stable(watched));
        if (!rst_n) begin
            if (modified) restarted <= 1;
            age <= 0;
            model <= 0;
            modified <= 0;
            assert(!ready);
        end else begin
            if (age<4) begin
                age <= age+1'b1;
                assert(!ready);
            end
            if ($past(rst_n && valid && !ready)) begin
                assume(valid);
                assume($stable(index));
                assume($stable(strb));
                assume($stable(wdata));
                if ($past(age==4)) assert(ready);
            end
            if (ready) assert(valid);
            if (valid && age==4 && |strb) assert(ready);
            if (read_done) assert(rdata==model);
            if (valid && ready && index==watched && |strb) begin
                modified <= strb==4'b0100 && (|wdata[23:16]);
                restarted <= 0;
                for (integer i=0;i<4;i=i+1)
                    if (strb[i]) model[8*i+:8] <= wdata[8*i+:8];
            end
        end
    end
endmodule
