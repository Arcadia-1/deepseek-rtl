package ds_pkg;
    /* verilator lint_off UNUSEDPARAM */
    // Exclusive end of linker-allocated data. Both DMA controllers reject
    // spans entering the CPU stack, including its external overflow region.
    localparam logic [32:0] DmaRamEnd = 33'h03e00000;
    localparam integer CacheIndexBits = 12;
    localparam integer DenseLanes = 8;
    localparam integer WeightBits = 64;
    localparam logic [5:0] TokenPort = 1, HaltPort = 2, DensePush = 4, DenseStart = 5,
        DenseResult = 8, MoeStart = 9, MoePush = 10, GateStart = 11,
        ExpertId = 12, ExpertStart = 13, MoeResult = 14, EngineStatus = 15,
        FirstBase = 16, LastBase = 27, GateHigh = 28, GateScale = 29, GateTable = 31,
        ProjectionSrc = 32, ProjectionLaunch = 40,
        MixCoeff = 41, DotStart = 45, DotCapacity = 46;
    localparam logic [31:0] AccessFault = 32'h126;
    // Outside the 0..384 expert space. This response consumes no matrix.
    localparam logic [8:0] RetryGate = 9'd511;

    /* verilator lint_on UNUSEDPARAM */
    // Static direction and feature checks. Capacity reads remain legal
    // without the corresponding engine so firmware can probe at boot.
    function automatic logic valid_mmio_port(input logic [5:0] port,
                                              input logic store, wide, tile);
        if (store) begin
            valid_mmio_port = port < DenseResult ||
                              (port >= MoeStart && port <= GateStart) ||
                              port == ExpertStart ||
                              (port > EngineStatus && port < GateTable) ||
                              (wide && port == GateTable) ||
                              (tile && port >= ProjectionSrc && port <= DotStart);
        end else begin
            case (port)
                TokenPort, DenseResult, ExpertId, MoeResult, EngineStatus,
                GateTable, ProjectionLaunch, MixCoeff, DotCapacity: valid_mmio_port = 1;
                DotStart: valid_mmio_port = tile;
                default: valid_mmio_port = 0;
            endcase
        end
    endfunction

    function automatic logic valid_moe_shape(input logic [7:0] hidden_blocks,
                                              input logic [7:0] ffn_blocks);
        valid_moe_shape = hidden_blocks >= 1 && hidden_blocks <= 160 &&
                          ffn_blocks >= 1 && ffn_blocks <= 72;
    endfunction

    // Negate each half independently. The low half alone selects whether
    // the upper half receives the carry from adding one to the complement.
    function automatic [63:0] negate64(input logic [63:0] value);
        logic [31:0] high;
        begin
            high = |value[31:0] ? ~value[63:32] : -value[63:32];
            negate64 = {high, -value[31:0]};
        end
    endfunction

    // Each 32-bit slice of ~value + 1 receives a carry exactly when all
    // less significant input bits are zero. No serial carry between slices.
    function automatic [95:0] negate96(input logic [95:0] value);
        logic [31:0] middle, high;
        begin
            middle = |value[31:0] ? ~value[63:32] : -value[63:32];
            high = |value[63:0] ? ~value[95:64] : -value[95:64];
            negate96 = {high, middle, -value[31:0]};
        end
    endfunction

    // Return the low 34 bits of floor(value / 2^31) and an increment.
    // A half tie increments only for positive inputs. The arithmetic
    // floor already rounds a negative half tie away from zero.
    function automatic [34:0] split_q24(input logic [66:0] value);
        split_q24 = {34'(value >> 31), value[30] && (!value[66] || (|value[29:0]))};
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
