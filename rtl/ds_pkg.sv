package ds_pkg;
    /* verilator lint_off UNUSEDPARAM */
    localparam integer CacheIndexBits = 12;
    localparam integer DenseLanes = 8;
    localparam integer WeightBits = 64;
    localparam logic [5:0] TokenPort = 1, DensePush = 4, DenseStart = 5,
        DenseResult = 8, MoeStart = 9, MoePush = 10, GateStart = 11,
        ExpertId = 12, ExpertStart = 13, MoeResult = 14;

    /* verilator lint_on UNUSEDPARAM */
    // Negate each half independently. The low half alone selects whether
    // the upper half receives the carry from adding one to the complement.
    function automatic [63:0] negate64(input logic [63:0] value);
        logic [31:0] high;
        begin
            high = |value[31:0] ? ~value[63:32] : -value[63:32];
            negate64 = {high, -value[31:0]};
        end
    endfunction

    // Binary reduction, no priority chain. Zero maps to zero.
    function automatic [5:0] msb64(input logic [63:0] value);
        logic [31:0] half;
        logic [15:0] quarter;
        logic [ 7:0] octet;
        logic [ 3:0] unused_lsb_nibble;
        begin
            msb64[5] = |value[63:32];
            half = msb64[5] ? value[63:32] : value[31:0];
            msb64[4] = |half[31:16];
            quarter = msb64[4] ? half[31:16] : half[15:0];
            msb64[3] = |quarter[15:8];
            octet = msb64[3] ? quarter[15:8] : quarter[7:0];
            msb64[2] = |octet[7:4];
            unused_lsb_nibble = msb64[2] ? octet[7:4] : octet[3:0];
            msb64[1] = |unused_lsb_nibble[3:2];
            msb64[0] = msb64[1] ? unused_lsb_nibble[3] : unused_lsb_nibble[1];
        end
    endfunction
endpackage
