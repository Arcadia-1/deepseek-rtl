// Input is signed Q10.24. Alternate banks let the next 32 activations
// accumulate while the previous group drains. Wide W3 can deliver 32 consecutive samples,
// with the next W1 tile separating complete W3 groups. The native front end waits for finished.
module ds_quant (
    input logic clk,
    input logic rst_n,
    input logic push,
    input logic [4:0] pos,
    input logic signed [33:0] sample,
    output logic emit,
    output logic finished,
    output logic [71:0] word
);
    function automatic [33:0] rne(input logic [33:0] a, input logic [5:0] cut);
        logic [33:0] trunc, low, half;
        begin
            trunc = a >> cut;
            low   = a & ((34'd1 << cut) - 1'b1);
            half  = 34'd1 << (cut - 1'b1);
            rne   = trunc + {33'd0, cut != 0 && (low > half || (low == half && trunc[0]))};
        end
    endfunction
    logic [33:0] mag, value, bf, peak;
    logic [5:0] cut, scale;
    logic [4:0] p0, p1, p2, read_pos, pack_pos;
    logic [2:0] pipe, signs;
    logic writing, reading, drain, scan, pack_valid;
    logic [55:0] packed_low;
    wire  [ 5:0] lead = ds_pkg::msb64({30'd0, mag});
    wire  [ 5:0] high = ds_pkg::msb64({30'd0, peak});
    wire  [ 5:0] base = high > 10 ? high - 6'd8 : 6'd2;
    wire  [34:0] element;
    ds_rf #(
        .Width(35),
        .Depth(64)
    ) samples (
        .clk(clk),
        .we (pipe[2]),
        .wa ({writing, p2}),
        .wd ({signs[2], bf}),
        .re (scan),
        .ra ({reading, read_pos}),
        .rd (element)
    );

    // E4M3FN. Subnormals and exponent field one have identical spacing.
    wire [5:0] pos_plus_six = ds_pkg::msb64({30'd0, element[33:0]}) + 6'd6;
    logic [5:0] spacing;
    logic [34:0] sample_q;
    logic [33:0] mant;
    logic [5:0] biased_exp;
    logic nonzero, negative, convert_valid, round_valid;
    logic [4:0] convert_pos, round_pos;
    wire [33:0] code = ({28'b0, biased_exp} << 3) + mant;
    wire [7:0] encoded = {negative, !nonzero ? 7'd0 : code > 126 ? 7'd126 : code[6:0]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pipe <= 0;
            peak <= 0;
            writing <= 0;
            reading <= 0;
            scan <= 0;
            drain <= 0;
            read_pos <= 0;
            pack_valid <= 0;
            convert_valid <= 0;
            round_valid <= 0;
            emit <= 0;
            finished <= 0;
        end else begin
            pipe <= {pipe[1:0], push};
            signs <= {signs[1:0], sample[33]};
            p0 <= pos;
            p1 <= p0;
            p2 <= p1;
            // -512 and RNE to +512 require bit 33 even for positive magnitudes.
            if (push) mag <= sample[33] ? -$unsigned(sample) : $unsigned(sample);
            if (pipe[0]) begin
                value <= mag;
                cut   <= lead > 7 ? lead - 6'd7 : 0;
            end
            if (pipe[1]) bf <= rne(value, cut) << cut;
            if (pipe[2] && (p2 == 0 || bf > peak)) peak <= bf;
            drain <= pipe[2] && (&p2);
            if (pipe[2] && (&p2)) begin
                reading <= writing;
                writing <= !writing;
            end
            if (drain) begin
                scale <= base + {5'd0, peak > (34'd448 << base)};
                scan <= 1;
                read_pos <= 0;
            end else if (scan) begin
                read_pos <= read_pos + 1'b1;
                if (&read_pos) scan <= 0;
            end
            pack_valid <= scan;
            pack_pos <= read_pos;
            convert_valid <= pack_valid;
            convert_pos <= pack_pos;
            sample_q <= element;
            spacing <= pos_plus_six > scale ? pos_plus_six : scale;
            round_valid <= convert_valid;
            round_pos <= convert_pos;
            biased_exp <= spacing-scale;
            mant <= spacing < 9 ? sample_q[33:0] << (6'd9-spacing) :
                    rne(sample_q[33:0],spacing-6'd9);
            nonzero <= |sample_q[33:0];
            negative <= sample_q[34];
            emit <= round_valid && (&round_pos[2:0]);
            finished <= round_valid && (&round_pos);
            if (round_valid) begin
                packed_low <= {encoded, packed_low[55:8]};
                word <= {8'd103 + {2'd0, scale}, encoded, packed_low};
            end
        end
    end
endmodule
