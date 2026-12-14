// The host interface outlives the core's synchronous fault reset. A token
// already offered to the receiver remains owned by that transaction through
// acceptance. Software must discard the output of a failed invocation.
module ds_host_output (
    input logic clk, rst_n, clear, core_rst_n, issue,
    input logic [31:0] core_progress, core_id,
    input logic core_valid, token_ready,
    output logic core_ready, token_valid, held,
    output logic [31:0] token_id, progress
);
    logic [31:0] saved_id, last_progress;
    assign token_valid = held || (issue && core_valid);
    assign token_id = held ? saved_id : core_id;
    assign core_ready = issue && token_ready;
    assign progress = core_rst_n ? core_progress : last_progress;
    always_ff @(posedge clk) begin
        if (!rst_n || clear) begin
            held <= 0;
            last_progress <= 0;
        end else begin
            if (core_rst_n) last_progress <= core_progress;
            if (held) begin
                if (token_ready) held <= 0;
            end else if (issue && core_valid && !token_ready) begin
                saved_id <= core_id;
                held <= 1;
            end
        end
    end
endmodule
