// The CPU may wait for a DMA drain or an engine handshake on any step.
// Exercise actual production limits without instantiating a model image.
module moe_mmio_test;
    logic clk, rst_n, idle, store, commit, shared_id, fp8;
    logic [5:0] port;
    logic [31:0] wdata;
    logic [9:0] packed_words;
    wire shared, bad_order, bad_matrix, bad_payload;
    ds_moe_mmio dut (.*);

    task automatic tick;
        begin #1; clk = 1; #1; clk = 0; #1; end
    endtask

    // Hold the address for two clocks before committing. Rejected
    // accesses do not commit. A real CPU must reset after one.
    task automatic access(input [5:0] index, input bit write_op, input bit reject);
        begin
            port = index;
            store = write_op;
            commit = 0;
            repeat (2) begin
                tick();
                if (bad_order !== reject || bad_matrix !== 0 || bad_payload !== 0)
                    $fatal(1, "port %0d store %0d expected reject %0d", index, write_op, reject);
            end
            commit = !reject;
            tick();
            commit = 0;
        end
    endtask

    task automatic launch(input [5:0] index, input bit reject);
        begin
            port = index;
            store = 1;
            commit = 0;
            repeat (3) begin
                tick();
                if (bad_order !== 0 || bad_matrix !== reject || bad_payload !== 0)
                    $fatal(1,"matrix port %0d expected reject %0d",index,reject);
            end
            commit = !reject;
            tick();
            commit = 0;
        end
    endtask

    // Keep commit low while a malformed field is presented. The immediately
    // following legal transaction must still see the original transfer count.
    task automatic malformed(input [5:0] index, input [31:0] word);
        begin
            port=index;
            store=1;
            wdata=word;
            commit=0;
            repeat (3) begin
                tick();
                if (bad_payload !== 1 || bad_order !== 0 || bad_matrix !== 0)
                    $fatal(1,"missing field rejection port %0d word %h",index,word);
            end
            wdata=0;
        end
    endtask

    task automatic matrix_case;
        begin
            // A noncommitted pointer half cannot finish a descriptor.
            access(7,1,0);
            access(6,1,0);
            access(17,1,0);
            port = 16;
            repeat (3) tick();
            launch(5,1);
            access(16,1,0);
            access(40,0,0); // capability probe cannot consume a pointer
            launch(5,0);    // no scales required for BF16
            launch(5,1);

            fp8 = 1;
            access(6,1,0);
            access(7,1,0);
            access(16,1,0);
            access(17,1,0);
            access(19,1,0);
            launch(5,1);
            launch(40,1);
            access(18,1,0);
            access(4,1,0); // manual activation still in the shared bank
            launch(40,1);
            launch(5,0);
            for (integer j=16; j<20; j=j+1) access(j,1,0);
            access(6,1,0);
            launch(40,1);
            access(7,1,0);
            launch(40,0);
            launch(5,1);
            launch(40,1);

            // Reset during programming must discard shape and base validity.
            for (integer j=16; j<20; j=j+1) access(j,1,0);
            access(6,1,0);
            access(7,1,0);
            rst_n=0;
            tick();
            rst_n=1;
            launch(40,1);
            fp8=0;
        end
    endtask

    task automatic start(input [7:0] blocks, input bit bypass);
        begin
            idle = 1;
            wdata = {15'd0,bypass,8'd1,blocks};
            access(9,1,0);
            wdata = 0;
            idle = 0;
            packed_words = {blocks,2'b00};
            access(9,1,1);
            access(1,1,1);
            access(1,0,0);
            access(11,1,1);
            access(12,0,1);
            access(13,1,1);
            access(14,0,1);
            access(31,1,1);
        end
    endtask

    task automatic dispatch;
        integer n, p;
        begin
            access(10,1,1);
            access(11,1,1);
            for (n=0; n<7; n=n+1) begin
                access(13,1,1);
                access(14,0,1);
                // Stale halves written before the ID must not authorize DMA.
                for (p=16; p<=27; p=p+1) access(p,1,0);
                shared_id = n == 6;
                access(12,0,0);
                shared_id = !shared_id;
                if (shared !== (n == 6)) $fatal(1, "expert type lost");
                access(12,0,1);
                access(13,1,1);
                for (p=27; p>16; p=p-1) access(p,1,0);
                access(13,1,1);
                access(16,1,0);
                access(13,1,0);
                access(6,1,0);
                access(7,1,0);
                launch(5,1); // expert consumed both halves of the shared base
                access(13,1,1);
            end
            access(12,0,1);
            access(14,0,0);
            access(14,0,0);
            idle = 1;
        end
    endtask

    task automatic native_case(input [7:0] blocks, input bit use_table);
        integer n;
        begin
            start(blocks,0);
            for (n=16; n<32; n=n+1) malformed(10,(32'd1<<n)|32'h3f80);
            for (n=0; n<blocks*32; n=n+1) access(10,1,0);
            access(10,1,1);
            access(31,0,0);
            access(11,1,1);
            access(16,1,0);
            access(11,1,1);
            access(17,1,0);
            if (use_table) begin
                for (n=0; n<384; n=n+1) begin
                    access(31,1,0);
                    access(31,0,0);
                    if (n<383) access(11,1,1);
                end
                access(31,1,1);
                access(12,0,1);
                access(11,1,0);
            end else begin
                access(11,1,0);
                access(31,1,1);
                for (n=1; n<384; n=n+1) begin
                    access(12,0,1);
                    access(11,1,1);
                    access(17,1,0);
                    access(16,1,0);
                    access(11,1,0);
                end
            end
            dispatch();
        end
    endtask

    task automatic bypass_case(input [7:0] blocks);
        integer n;
        begin
            start(blocks,1);
            for (n=0; n<384; n=n+1) begin
                access(10,1,1);
                wdata=32'hffffffff;
                access(28,1,0);
                wdata=32'h80010000;
                access(10,1,0);
                wdata=0;
            end
            for (n=0; n<blocks*4; n=n+1) begin
                access(12,0,1);
                access(10,1,1);
                access(28,1,0);
                if (n%4==0) begin
                    access(10,1,1);
                    if (n==0)
                        for (integer b=8; b<32; b=b+1) malformed(29,32'd1<<b);
                    wdata=32'hfe;
                    access(29,1,0);
                end else access(29,1,1);
                wdata=32'h81828384;
                access(10,1,0);
                wdata=0;
            end
            dispatch();
        end
    endtask

    initial begin
        clk=0; rst_n=0; commit=0; idle=1; store=0; port=0;
        shared_id=0; wdata=0; packed_words=0; fp8=0;
        tick();
        rst_n=1;
        matrix_case();
        native_case(1,0);
        native_case(160,1);
        bypass_case(1);
        bypass_case(160);
        // Reset with a pending upper half. It cannot authorize a new push.
        start(1,1);
        access(28,1,0);
        rst_n=0;
        tick();
        rst_n=1;
        start(1,1);
        access(10,1,1);
        if (shared !== 0) $fatal(1, "stale shared expert");
        $display("PASS MMIO field widths, native BF16 and full-width bypass words");
        $display("PASS matrix descriptor freshness, manual input exclusion and reset");
        $display("PASS MoE MMIO sequencing, stalled commits, fresh descriptors and restart");
        $finish;
    end
endmodule
