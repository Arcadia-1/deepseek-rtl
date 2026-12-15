module host_output_test;
    logic clk=0, rst_n=0, clear=0, core_rst_n=0, issue=0, core_valid=0, token_ready=0;
    logic [31:0] core_progress=0, core_id=0;
    wire token_valid, core_ready, held;
    wire [31:0] token_id, progress;
    ds_host_output dut(.*);
    always #5 clk=~clk;
    initial begin
        @(negedge clk);
        rst_n=1; core_rst_n=1; issue=1; core_valid=1;
        core_progress='h12307; core_id=42;
        @(negedge clk);
        if (!held || !token_valid || core_ready) $fatal(1,"missing offer");
        issue=0;
        @(negedge clk);
        core_rst_n=0; core_id=0; core_progress=0; core_valid=0;
        repeat (8) begin
            @(negedge clk);
            if (!held || !token_valid || token_id!==42 || progress!=='h12307)
                $fatal(1,"lost stalled token or progress on core reset");
        end
        token_ready=1; #1;
        if (core_ready) $fatal(1,"false internal acknowledgement");
        @(negedge clk);
        if (token_valid || held || progress!=='h12307) $fatal(1,"drain failed");
        clear=1; @(negedge clk); clear=0;
        if (progress!==0) $fatal(1,"failed to clear progress");
        core_rst_n=1; issue=1; core_valid=1; core_id=43; #1;
        if (!token_valid || !core_ready || token_id!==43) $fatal(1,"restart");
        @(negedge clk);
        if (held) $fatal(1,"duplicated accepted token");
        $display("PASS token backpressure across core fault, progress retention and restart");
        $finish;
    end
endmodule
