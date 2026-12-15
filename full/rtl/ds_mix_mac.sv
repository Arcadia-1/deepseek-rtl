// One FP32 coefficient times one BF16 activation followed by an FP32 add.
// Both operations round separately to nearest even. A multiply-only input
// seeds an expansion row. The pipeline accepts one independent term per cycle.
module ds_mix_mac (
    input logic clk, rst_n, issue, multiply_only, ordered,
    input logic [31:0] coefficient, accumulator,
    input logic [15:0] sample,
    output logic valid, fault, ordered_ready, last_valid,
    output logic [31:0] result
);
    function automatic [7:0] effective(input logic [7:0] e);
        effective = e==0 ? 8'd1 : e;
    endfunction
    function automatic [30:0] significand(input logic [30:0] a);
        significand = {|a[30:23],a[22:0],7'd0};
    endfunction
    wire [23:0] ca = {|coefficient[30:23],coefficient[22:0]};
    wire [7:0] sb = {|sample[14:7],sample[6:0]};
    wire sign_product = coefficient[31] ^ sample[15];
    logic [31:0] product;
    logic signed [9:0] product_base;
    logic [31:0] prior[0:2];
    logic [31:0] addend;
    logic [3:0] negative, invalid;
    logic [9:0] accepted;
    // An ordered term enters the adder four clocks after issue. Its
    // predecessor writes the feedback register ten clocks after issue,
    // so launches seven clocks apart see the rounded sum on the next edge.
    // Keep ordered asserted through stalls and the final retirement.
    assign ordered_ready = !(|accepted[5:0]);
    assign last_valid = valid && !(|accepted[8:0]);
    always_ff @(posedge clk) begin
        if (!rst_n) accepted <= 0;
        else accepted <= {accepted[8:0],issue};
        if (issue) begin
            product <= ca * sb;
            product_base <= $signed({2'b0,effective(coefficient[30:23])}) +
                            $signed({2'b0,effective(sample[14:7])}) - 10'sd127;
            // Adding a zero of matching sign preserves either signed zero.
            if (!ordered) prior[0] <= multiply_only ? {sign_product,31'd0} : accumulator;
        end
        negative <= {negative[2:0],sign_product};
        invalid <= {invalid[2:0],(&coefficient[30:23]) || (&sample[14:7]) ||
                                   (!ordered && !multiply_only && (&accumulator[30:23]))};
        for (integer i=1; i<3; i=i+1)
            if (accepted[i-1] && !ordered) prior[i] <= prior[i-1];
        // Reuse the last addend register. An empty non-ordered cycle
        // before a reduction seeds +0. A bubble within it holds the sum.
        if (!rst_n) addend <= 0;
        else if (!ordered) addend <= accepted[2] ? prior[2] : 32'd0;
        else if (valid) addend <= result;
    end

    wire [30:0] rounded_product;
    ds_mix_round mul_pack (
        .clk(clk), .magnitude(product), .base(product_base), .result(rounded_product)
    );
    wire [31:0] a = {negative[3],rounded_product};
    wire [31:0] b = addend;
    wire [31:0] hi = a[30:0]>=b[30:0] ? a : b;
    wire [31:0] lo = a[30:0]>=b[30:0] ? b : a;
    wire [7:0] hi_e = effective(hi[30:23]);
    wire [7:0] diff = hi_e - effective(lo[30:23]);

    logic [30:0] large_sig, small_sig, left, right;
    logic [7:0] align_e, add_e;
    logic [4:0] distance;
    logic sub, sub_q;
    logic [5:0] signs, errors;
    logic [31:0] sum;
    logic signed [9:0] sum_base;
    // Shift at most 31 positions. Beyond this point every nonzero bit
    // of the smaller operand contributes only to sticky. Seven low bits
    // remain until subtraction has resolved any cancellation.
    wire [61:0] shifted = {small_sig,31'd0} >> distance;
    always_ff @(posedge clk) begin
        if (accepted[3]) begin
            large_sig <= significand(hi[30:0]);
            small_sig <= significand(lo[30:0]);
            align_e <= hi_e;
            distance <= diff>31 ? 5'd31 : diff[4:0];
            sub <= hi[31]^lo[31];
        end
        // Equal and opposite operands cancel to +0. Only -0 + -0 gives -0.
        signs <= {signs[4:0],hi[31] && (lo[31] || hi[30:0]!=lo[30:0])};
        errors <= {errors[4:0],invalid[3] || (&rounded_product[30:23])};
        if (accepted[4]) begin
            left <= large_sig;
            right <= {shifted[61:32],|shifted[31:0]};
            add_e <= align_e;
            sub_q <= sub;
        end
        if (accepted[5]) begin
            sum <= sub_q ? {1'b0,left}-{1'b0,right} : {1'b0,left}+{1'b0,right};
            sum_base <= $signed({2'b0,add_e});
        end
    end
    wire [30:0] rounded_sum;
    ds_mix_round add_pack (
        .clk(clk), .magnitude(sum), .base(sum_base), .result(rounded_sum)
    );
    assign valid = accepted[9];
    assign result = {signs[5],rounded_sum};
    assign fault = valid && (errors[5] || (&rounded_sum[30:23]));
endmodule
