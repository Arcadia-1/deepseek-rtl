// Hold total work fixed at eight distinct activation rows. Replay the
// same weight row with T=1/4/8. Count actual accepted weight packets.
module tile_case #(parameter integer T = 1) (input logic clk, output logic done);
    logic rst_n=0, take=0, shared=0, paired=0, row_end=0;
    logic [T*512-1:0] x;
    logic [T*16-1:0] sx;
    logic [255:0] w;
    logic [15:0] sw;
    wire invalid, range_err, valid;
    wire [T*64-1:0] projection;
    ds_token_tile #(.Tokens(T)) dut(.*);
    integer packets=0, rows=0;
    always @(posedge clk) begin
        if(take) begin
            if(invalid || range_err) $fatal(1,"invalid operands");
            packets<=packets+1;
        end
        if(valid) rows<=rows+T;
    end
    task automatic run(input integer mode);
        integer before_count, before_rows, lanes;
        logic signed [63:0] want;
        begin
            before_count=packets;
            before_rows=rows;
            shared=mode==0; paired=mode==1;
            lanes=paired ? 64 : 32;
            sw={8'd126,8'd127};
            for(integer base=0;base<8;base=base+T) begin
                for(integer t=0;t<T;t=t+1) begin
                    // E4M3 +/-1, independent UE8M0 exponents for each row.
                    x[512*t+:512]={64{(base+t)%2 ? 8'hb8 : 8'h38}};
                    sx[16*t+:8]=124+base+t;
                    sx[16*t+8+:8]=125+base+t;
                end
                for(integer b=0;b<13;b=b+1) begin
                    take=1; row_end=b==12;
                    // Alternating +/-1 leaves one positive contribution.
                    w=shared ? {32{b%2 ? 8'hb8 : 8'h38}} : {64{b%2 ? 4'ha : 4'h2}};
                    @(negedge clk);
                    if(b%3==0) begin
                        take=0; @(negedge clk);
                    end
                end
                take=0;
                while(!valid) @(negedge clk);
                for(integer t=0;t<T;t=t+1) begin
                    want=64'sd1 <<< (21+base+t);
                    want=want*lanes;
                    if((base+t)%2) want=-want;
                    if(projection[64*t+:64]!==want)
                        $fatal(1,"T=%0d mode=%0d row=%0d projection mismatch",T,mode,base+t);
                end
                @(negedge clk);
            end
            if(rows-before_rows!=8 || packets-before_count!=13*8/T)
                $fatal(1,"work or traffic mismatch");
            $display("PASS T=%0d mode=%0d rows=8 weight_packets=%0d",T,mode,packets-before_count);
        end
    endtask
    initial begin
        done=0; repeat(3) @(negedge clk); rst_n=1;
        run(0); run(1); run(2); done=1;
    end
endmodule
module token_tile_test;
    logic clk=0;
    wire a,b,c;
    always #5 clk=~clk;
    tile_case #(.T(1)) one(clk,a);
    tile_case #(.T(4)) four(clk,b);
    tile_case #(.T(8)) eight(clk,c);
    initial begin
        wait(a && b && c);
        $finish;
    end
    initial #50000 $fatal(1,"timeout");
endmodule
