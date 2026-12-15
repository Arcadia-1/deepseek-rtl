module stack_ram_test;
    logic clk=0, rst_n=0, look_read=0, valid=0;
    logic [10:0] index, look_index;
    logic [3:0] strb=0;
    logic [31:0] wdata;
    wire ready;
    wire [31:0] rdata;
    ds_stack_ram dut(.*);
    always #5 clk=~clk;

    task automatic restart;
        begin
            rst_n=0;
            @(negedge clk);
            rst_n=1;
            valid=1; strb=0; index=2047; look_read=1; look_index=2047;
            repeat(2048) begin
                #1;
                if (ready!==0) $fatal(1,"exposed stack during sweep");
                @(negedge clk);
            end
            #1;
            if (ready!==0) $fatal(1,"probe survived reset");
            @(negedge clk);
            if (ready!==1 || rdata!==0) $fatal(1,"last row not cleared");
            @(negedge clk);
            valid=0; look_read=0;
        end
    endtask
    task automatic check_read(input [10:0] row, hint, input [31:0] expected);
        begin
            valid=0; look_read=1; look_index=hint;
            @(negedge clk);
            valid=1; index=row; strb=0; look_index=~row;
            #1;
            if (ready!==(row==hint)) $fatal(1,"unexpected hint latency");
            if (!ready) @(negedge clk);
            if (ready!==1 || rdata!==expected) $fatal(1,"stack read %d",row);
            @(negedge clk);
            valid=0; look_read=0;
        end
    endtask
    task automatic write_word(input [10:0] row, input [3:0] mask, input [31:0] data);
        begin
            valid=1; index=row; strb=mask; wdata=data;
            look_read=1; look_index=row;
            #1;
            if (ready!==1) $fatal(1,"masked store stalled");
            @(negedge clk);
            valid=0; look_read=0;
        end
    endtask

    initial begin
        @(negedge clk);
        restart();
        write_word(0,4'b0100,32'hfdaabbcc);
        check_read(0,2047,32'h00aa0000);
        write_word(2047,4'hf,32'h11223344);
        write_word(2047,4'b0011,32'h8765cdef);
        check_read(2047,2047,32'h1122cdef);
        check_read(0,0,32'h00aa0000);
        valid=1; index=2047; strb=0;
        @(negedge clk);
        restart();
        check_read(0,0,0);
        $display("PASS stack sweep, store masks, look-ahead mismatch and restart");
        $finish;
    end
    initial #100000 $fatal(1,"stack timeout");
endmodule
