// Quantize 32 finite BF16 samples to scaled E4M3FN and return the
// reconstructed BF16 operands consumed by ds_dense. The consumer must
// accept every valid cycle. Gaps are allowed on the input only.
module ds_fp8_block (
    input logic clk, rst_n, take, end_vector,
    input logic [15:0] sample,
    output logic valid, last, fault,
    output logic [15:0] result
);
    logic [5:0] wr, rd;
    logic scanning, final_group;
    logic [14:0] peak;
    wire [14:0] max_mag = wr[4:0]==0 || sample[14:0]>peak ? sample[14:0] : peak;
    wire [15:0] operand;
    ds_rf #(.Width(16),.Depth(64)) samples (
        .clk(clk),.we(rst_n && take),.wa(wr),.wd(sample),
        .re(rst_n && scanning),.ra(rd),.rd(operand)
    );

    // threshold = 135 + ceil(log2(max(peak, 1e-4)/448)).
    // 448 = 1.75 * 2^8. Increment only ABOVE the exact 1.75 boundary.
    // The firmware floor gives delta=-22, so threshold is at least 113.
    logic [7:0] threshold, threshold_q;
    wire [7:0] scale_top = max_mag[14:7] + {7'd0,max_mag[6:0]>96};
    logic fetched, fetched_last, rounding, round_last;
    wire [7:0] distance = threshold_q - operand[14:7];
    logic [15:0] value_q;
    logic [7:0] distance_q;

    // Keep four significant bits for normal E4M3 values. The subnormal
    // spacing is 2^-9 in scaled units. A 256 carry renormalizes BF16.
    function automatic [8:0] rounded(input logic [7:0] significand, input logic [7:0] gap);
        logic [8:0] aligned;
        logic increment;
        begin
            aligned = 0;
            increment = 0;
            case (gap)
                15: begin
                    aligned = {1'b0,significand[7:5],5'd0};
                    increment = significand[4] && (significand[5] || |significand[3:0]);
                    rounded = aligned + (increment ? 9'd32 : 0);
                end
                16: begin
                    aligned = {1'b0,significand[7:6],6'd0};
                    increment = significand[5] && (significand[6] || |significand[4:0]);
                    rounded = aligned + (increment ? 9'd64 : 0);
                end
                17: rounded = significand[6] ? 9'd256 : 9'd128;
                18: rounded = |significand[6:0] ? 9'd256 : 9'd0;
                default: begin
                    aligned = {1'b0,significand[7:4],4'd0};
                    increment = significand[3] && (significand[4] || |significand[2:0]);
                    rounded = gap>18 ? 9'd0 : aligned + (increment ? 9'd16 : 0);
                end
            endcase
        end
    endfunction
    wire [8:0] mant = rounded({1'b1,value_q[6:0]},distance_q);
    wire [7:0] exponent = value_q[14:7] + {7'd0,mant[8]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            wr <= 0;
            rd <= 0;
            scanning <= 0;
            fetched <= 0;
            rounding <= 0;
            valid <= 0;
            last <= 0;
            fault <= 0;
        end else begin
            if (take) begin
                wr <= wr + 1'b1;
                peak <= max_mag;
                if (&sample[14:7] || (end_vector && !(&wr[4:0]))) fault <= 1;
            end
            if (scanning) begin
                rd <= rd + 1'b1;
                if (&rd[4:0]) scanning <= 0;
            end
            if (take && &wr[4:0]) begin
                // On contiguous groups the previous bank's last read is
                // sampled on this edge, with its own threshold and last bit.
                scanning <= 1;
                final_group <= end_vector;
                threshold <= scale_top<113 ? 8'd113 : scale_top;
            end
            fetched <= scanning;
            if (scanning) begin
                threshold_q <= threshold;
                fetched_last <= final_group && &rd[4:0];
            end
            rounding <= fetched;
            if (fetched) begin
                value_q <= operand;
                distance_q <= distance;
                round_last <= fetched_last;
            end
            valid <= rounding;
            last <= rounding && round_last;
            if (rounding) begin
                result <= mant==0 ? 16'd0 : {value_q[15],exponent,mant[6:0]};
                if (&exponent) fault <= 1;
            end
        end
    end
endmodule
