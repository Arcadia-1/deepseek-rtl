// Round a finite FP32 sum divided by a softmax denominator to FP32,
// then to BF16, both nearest-even. One quotient bit per Divide cycle.
// Hold a completed response through a pause. Reset cancels any operation.
module ds_value_normalize (
    input logic clk, rst_n, active, start,
    input logic [31:0] numerator, denominator,
    output logic valid, fault,
    output logic [15:0] result
);
    typedef enum logic [2:0] {Idle, Divide, Compare, Round, Done} state_t;
    state_t state;
    logic [24:0] remainder, lower, upper;
    logic [23:0] divisor;
    logic [7:0] quotient, exponent;
    logic [3:0] digits;
    logic negative, increment, invalid;

    wire [7:0] num_exp = numerator[30:23];
    wire [23:0] a = {|num_exp,numerator[22:0]};
    wire [23:0] b = {1'b1,denominator[22:0]};
    wire signed [9:0] biased = $signed({2'b00,(|num_exp ? num_exp : 8'd1)}) -
                               $signed({2'b00,denominator[30:23]}) + 10'sd127;
    wire shift = biased>1 && a<b;
    // At every step remainder < 2*divisor. The difference fits signed
    // 25 bits, so its top bit selects the unmodified remainder on borrow.
    wire [24:0] difference = remainder - {1'b0,divisor};
    wire [14:0] truncated = {quotient[7] ? exponent : 8'd0,quotient[6:0]};
    wire [14:0] rounded = truncated + {14'd0,increment};

    assign valid = state==Done;
    assign fault = valid && invalid;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= Idle;
        end else if (active) begin
            case (state)
                Idle: if (start) begin
                    result <= {numerator[31],15'd0};
                    invalid <= 0;
                    if ((&num_exp) || denominator<32'h3f800000 || denominator>32'h44204000) begin
                        invalid <= 1;
                        state <= Done;
                    end else if (a==0 || biased < -10'sd7) begin
                        state <= Done;
                    end else begin
                        negative <= numerator[31];
                        exponent <= (biased<=1) ? 8'd1 : biased[7:0]-{7'd0,shift};
                        divisor <= b;
                        lower <= {1'b0,b}-{17'd0,b[23:16]};
                        upper <= {1'b0,b}+{17'd0,b[23:16]};
                        remainder <= shift ? {a,1'b0} : {1'b0,a};
                        quotient <= 0;
                        // Subnormals have a fixed unit. Skip leading zero
                        // digits. At -7, a already equals twice the residue.
                        digits <= (biased>=1) ? 4'd8 : 4'(biased+10'sd7);
                        state <= biased == -10'sd7 ? Compare : Divide;
                    end
                end
                Divide: begin
                    quotient <= {quotient[6:0],!difference[24]};
                    remainder <= {difference[24] ? remainder[23:0] : difference[23:0],1'b0};
                    digits <= digits-1'b1;
                    if (digits==1) state <= Compare;
                end
                Compare: begin
                    // remainder is twice the final residue. Every BF16
                    // midpoint has an even FP32 low bit. FP32 division
                    // rounds to that midpoint throughout the closed band
                    // |remainder - divisor| <= floor(divisor / 65536).
                    increment <= quotient[0] ? remainder>=lower : remainder>upper;
                    state <= Round;
                end
                Round: begin
                    result <= {negative,rounded};
                    invalid <= &rounded[14:7];
                    state <= Done;
                end
                default: state <= Idle;
            endcase
        end
    end
endmodule
