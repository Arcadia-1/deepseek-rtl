// Shared residual transform, ordered dot, RMS scale and value sum. Coefficients arrive in
// input-major order. Each column finishes reading all old values before
// overwriting any of them. The SoC fences stores and grants exclusive RAM.
module ds_residual_dma (
    input logic clk, rst_n, active, write_reg, full_word,
    input logic [2:0] reg_id,
    input logic [31:0] arg,
    output logic busy, fault,
    output logic [31:0] dot_result,
    // Four consecutive BF16 gains per logical weight read.
    output logic gain_valid,
    output logic [47:0] gain_addr,
    input logic gain_ready,
    input logic [63:0] gain_data,
    // Synchronous 512 x 32 1R1W partial sums, instantiated at the SoC boundary.
    output logic sum_re, sum_we,
    output logic [8:0] sum_ra, sum_wa,
    output logic [31:0] sum_wdata,
    input logic [31:0] sum_rdata,
    output logic ram_valid,
    output logic [34:0] ram_addr,
    output logic [31:0] ram_wdata,
    output logic [3:0] ram_strb,
    input logic ram_ready,
    input logic [63:0] ram_rdata
);
    typedef enum logic [4:0] {
        Idle, Check, Fetch, Issue, Collect, Store, Failed,
        DotCheck, DotA, DotB, DotIssue, DotWait,
        ValueCheck, Descriptor, SourceCheck, ValueRead, Upper, ValueDrain,
        NormRead, NormStart, NormWait, LoadSum, WriteSum,
        ScaleCheck, GainFetch, GainIssue, GainDrain, RamDiscard, GainDiscard
    } state_t;
    state_t state;
    logic [31:0] coeff[0:19];
    logic [31:0] sums[0:3];
    logic [4:0] count, coefficient;
    logic [1:0] programmed, lane;
    logic [2:0] term;
    logic expand;
    logic [15:0] sample;
    logic [31:0] streams, vector_ptr, cursor;
    logic [15:0] remaining;
    logic [17:0] stride;
    wire [32:0] streams_end = {1'b0,streams}+{13'd0,stride,2'b00};
    wire [32:0] vector_end = {1'b0,vector_ptr}+{15'd0,stride};
    wire [32:0] dot_end = {1'b0,streams}+{15'd0,stride};
    wire bad_pointers = programmed!=3 || streams<32'h10000 || vector_ptr<32'h10000 ||
                        |streams[1:0] || |vector_ptr[1:0] || vector_end>ds_pkg::DmaRamEnd;
    wire malformed = bad_pointers || count!=(expand ? 20 : 4) ||
                     streams_end>ds_pkg::DmaRamEnd ||
                     ({1'b0,streams}<vector_end && {1'b0,vector_ptr}<streams_end);
    wire [31:0] word_in = cursor[2] ? ram_rdata[63:32] : ram_rdata[31:0];
    // Each operand consumes a line independently. Never inspect padding
    // outside the requested span, including a one-word prefix or suffix.
    logic same_vector, b_ready;
    logic [31:0] dot_a, dot_b, upper_a, upper_b;
    wire ordered_ready, last_valid;
    wire ordered = state==DotA || state==DotB || state==DotIssue || state==DotWait;
    wire dot_issue = state==DotIssue && ordered_ready;
    wire bad_dot = |dot_a[15:0] || |dot_b[15:0] || (&dot_a[30:23]) || (&dot_b[30:23]);
    wire last_lane = !expand || lane==3;
    wire [31:0] result;
    wire valid, arithmetic_fault;
    // A descriptor contains a byte address followed by the padded BF16
    // probability. Retire a whole slot before reading the next descriptor.
    logic [9:0] slots, slot_index;
    logic [8:0] column, retired;
    logic value_issue, normalize, scale;
    logic [63:0] gains;
    // Check the exclusive end in the original logical shard, before
    // touching work RAM. The bridge checks each read against mapped length.
    wire [40:0] gain_end = {1'b0,gain_addr[39:0]}+{24'd0,stride[17:1]};
    wire bad_scale = programmed!=3 || count!=1 || coeff[0][31] || !(|coeff[0][30:0]) ||
                     vector_ptr<32'h10000 || |vector_ptr[1:0] || vector_end>ds_pkg::DmaRamEnd ||
                     gain_addr[47:40]==0 || |gain_addr[47:46] || gain_addr[0] ||
                     gain_end>41'h10000000000;
    wire gain_pass = state==GainFetch || state==GainIssue || state==GainDrain;
    assign gain_valid = active && (state==GainFetch || state==GainDiscard);
    logic [31:0] denominator;
    wire norm_valid, norm_fault;
    wire [15:0] normalized;
    wire [32:0] list_end = {1'b0,streams}+{20'd0,slots,3'b0};
    wire [32:0] source_end = {1'b0,cursor}+{15'd0,stride};
    wire [31:0] descriptor_addr = streams+{19'd0,slot_index,3'b0};
    wire bad_list = bad_pointers || streams[2] || count!={4'd0,normalize} ||
                    (normalize && (coeff[0]<32'h3f800000 || coeff[0]>32'h44204000)) ||
                    list_end>ds_pkg::DmaRamEnd ||
                    ({1'b0,streams}<vector_end && {1'b0,vector_ptr}<list_end);
    wire bad_source = cursor<32'h10000 || |cursor[1:0] || source_end>ds_pkg::DmaRamEnd ||
                      ({1'b0,cursor}<vector_end && {1'b0,vector_ptr}<source_end) ||
                      ({1'b0,cursor}<list_end && {1'b0,streams}<source_end);
    wire feeding = state==ValueRead || state==Upper;
    wire take_value = (state==ValueRead && ram_ready) || state==Upper;
    wire [31:0] value_word = state==Upper ? upper_a : word_in;
    wire bad_value = |value_word[15:0] || (&value_word[30:23]);
    wire retire_value = (feeding || state==ValueDrain || gain_pass) && valid;
    wire [15:0] rounded = result[31:16] +
        {15'd0,result[15] && (result[16] || (|result[14:0]))};
    wire result_fault = arithmetic_fault || (gain_pass && (&rounded[14:7]));
    wire last_sum = {1'b0,retired}+10'd1 == stride[11:2];
    wire read_retired = state==LoadSum || state==NormRead;
    assign sum_re = rst_n && active && (read_retired || state==GainIssue ||
                    (take_value && !bad_value && slot_index!=0));
    assign sum_ra = read_retired ? retired : column;
    assign sum_we = rst_n && active && ((retire_value && !result_fault) ||
                    (state==NormWait && norm_valid && !norm_fault));
    assign sum_wa = retired;
    assign sum_wdata = state==NormWait ? {normalized,16'd0} :
                       gain_pass ? {rounded,16'd0} : result;
    ds_value_normalize normalizer (
        .clk(clk), .rst_n(rst_n), .active(active), .start(state==NormStart),
        .numerator(sum_rdata), .denominator(denominator),
        .valid(norm_valid), .fault(norm_fault), .result(normalized)
    );
    // Up to four consecutive issues, all retired in order before the next
    // input term. Collapse starts from +0. Expand starts from post * y.
    ds_mix_mac mac (
        .clk(clk), .rst_n(rst_n),
        .issue(active && (state==Issue || (dot_issue && !bad_dot && !arithmetic_fault) || value_issue)),
        .ordered(ordered), .ordered_ready(ordered_ready), .last_valid(last_valid),
        .multiply_only((state==Issue && term==0) || (value_issue && scale)),
        .coefficient(gain_pass ? sum_rdata : ordered ? dot_a : coeff[coefficient]),
        .sample(ordered ? dot_b[31:16] : sample),
        .accumulator(value_issue ? (slot_index==0 ? 32'd0 : sum_rdata) :
                     (term==1 && !expand ? 32'd0 : sums[lane])),
        .valid(valid), .result(result), .fault(arithmetic_fault)
    );
    assign busy = state!=Idle;
    assign fault = state==Failed;
    assign ram_valid = active && (state==Fetch || state==Store || state==DotA || state==DotB ||
                                  state==RamDiscard || state==Descriptor ||
                                  state==ValueRead || state==WriteSum);
    assign ram_addr = {3'd0,state==Descriptor ? descriptor_addr : cursor};
    assign ram_strb = (state==Store || state==WriteSum) ? 4'hf : 4'h0;
    assign ram_wdata = state==WriteSum ? sum_rdata : sums[lane];
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= Idle;
            programmed <= 0;
            count <= 0;
            coefficient <= 0;
            lane <= 0;
            cursor <= 0;
            dot_result <= 0;
            value_issue <= 0;
            scale <= 0;
            gain_addr <= 0;
            slot_index <= 0;
            column <= 0;
            retired <= 0;
        end else if (active) begin
            value_issue <= ((take_value && !bad_value) || state==GainIssue) &&
                           !(retire_value && result_fault);
            if (retire_value) retired <= retired+1'b1;
            case (state)
                Idle: if (write_reg) begin
                    if (!full_word) state <= Failed;
                    else case (reg_id)
                        1: begin
                            if (count>=20 || (&arg[30:23])) state <= Failed;
                            else begin
                                coeff[count] <= arg;
                                count <= count+1'b1;
                            end
                        end
                        2: begin streams <= arg; programmed[0] <= 1; end
                        3: begin vector_ptr <= arg; programmed[1] <= 1; end
                        4: begin
                            scale <= arg[31];
                            expand <= arg[16];
                            stride <= {arg[15:0],2'b00};
                            remaining <= arg[15:0];
                            if (arg[31]) begin
                                // One to sixteen blocks of 32 columns. Keep
                                // mode bits 17 and 16 reserved in this form.
                                gain_addr <= {arg[15:0],streams};
                                stride <= {6'd0,arg[28:24],7'd0};
                                remaining <= {6'd0,arg[28:24],5'd0};
                                if (|arg[30:29] || |arg[23:16] ||
                                    arg[28:24]==0 || arg[28:24]>16) state <= Failed;
                                else state <= ScaleCheck;
                            end else if (arg[17]) begin
                                slots <= arg[27:18];
                                normalize <= arg[28];
                                if (|arg[31:29] || arg[16] || arg[27:18]==0 || arg[27:18]>640 ||
                                    arg[15:0]==0 || arg[15:0]>512 || |arg[4:0]) state <= Failed;
                                else state <= ValueCheck;
                            end else if (|arg[31:17] || arg[15:0]==0 || arg[15:0]>5120 || |arg[4:0])
                                state <= Failed;
                            else state <= Check;
                        end
                        5: begin
                            stride <= {arg[15:0],2'b00};
                            remaining <= arg[15:0];
                            if (arg==0 || arg>32'd20480 || |arg[4:0]) state <= Failed;
                            else state <= DotCheck;
                        end
                        default: state <= Failed;
                    endcase
                end
                ScaleCheck: begin
                    if (bad_scale) state <= Failed;
                    else begin
                        programmed <= 0;
                        count <= 0;
                        coefficient <= 0;
                        slot_index <= 0;
                        column <= 0;
                        retired <= 0;
                        cursor <= vector_ptr;
                        state <= ValueRead;
                    end
                end
                ValueCheck: begin
                    if (bad_list) state <= Failed;
                    else begin
                        programmed <= 0;
                        count <= 0;
                        // Descriptor reads replace coeff[0] with the slot weight.
                        if (normalize) denominator <= coeff[0];
                        coefficient <= 0;
                        slot_index <= 0;
                        state <= Descriptor;
                    end
                end
                Descriptor: if (ram_ready) begin
                    if (ram_rdata[63:32]>32'h3f800000 || |ram_rdata[47:32]) state <= Failed;
                    else begin
                        cursor <= ram_rdata[31:0];
                        coeff[0] <= ram_rdata[63:32];
                        state <= SourceCheck;
                    end
                end
                SourceCheck: begin
                    column <= 0;
                    retired <= 0;
                    remaining <= stride[17:2];
                    state <= bad_source ? Failed : ValueRead;
                end
                ValueRead, Upper: begin
                    // Issue one column per cycle when both halves are available.
                    // The SRAM read and the sample register have equal latency.
                    if (take_value) begin
                        if (bad_value) state <= Failed;
                        else begin
                            sample <= value_word[31:16];
                            if (state==ValueRead) upper_a <= ram_rdata[63:32];
                            column <= column+1'b1;
                            cursor <= cursor+4;
                            remaining <= remaining-1'b1;
                            if (remaining==1) state <= ValueDrain;
                            else state <= cursor[2] ? ValueRead : Upper;
                        end
                    end
                end
                ValueDrain: if (valid && last_sum) begin
                    if (scale) begin
                        // The entire first product is now in the local bank.
                        // Do not narrow it to BF16 before applying the gain.
                        retired <= 0;
                        column <= 0;
                        remaining <= stride[17:2];
                        cursor <= vector_ptr;
                        state <= GainFetch;
                    end else if (slot_index+1'b1==slots) begin
                        retired <= 0;
                        cursor <= vector_ptr;
                        state <= normalize ? NormRead : LoadSum;
                    end else begin
                        slot_index <= slot_index+1'b1;
                        state <= Descriptor;
                    end
                end
                GainFetch: if (gain_ready) begin
                    gains <= gain_data;
                    gain_addr[39:0] <= gain_addr[39:0]+40'd8;
                    state <= GainIssue;
                end
                // Align the gain register with the synchronous SRAM output.
                // Retire older columns even during a stalled weight read.
                GainIssue: begin
                    sample <= gains[{column[1:0],4'b0} +: 16];
                    column <= column+1'b1;
                    remaining <= remaining-1'b1;
                    if (remaining==1) state <= GainDrain;
                    else if (&column[1:0]) state <= GainFetch;
                end
                GainDrain: if (valid && last_sum) begin
                    retired <= 0;
                    state <= LoadSum;
                end
                // Reuse the partial sums in place. Even a rounding overflow
                // in the last column must precede the first external write.
                NormRead: state <= NormStart;
                NormStart: state <= NormWait;
                NormWait: if (norm_valid) begin
                    if (norm_fault) state <= Failed;
                    else if (last_sum) begin
                        retired <= 0;
                        state <= LoadSum;
                    end else begin
                        retired <= retired+1'b1;
                        state <= NormRead;
                    end
                end
                LoadSum: state <= WriteSum;
                WriteSum: if (ram_ready) begin
                    if (last_sum) state <= Idle;
                    else begin
                        retired <= retired+1'b1;
                        cursor <= cursor+4;
                        state <= LoadSum;
                    end
                end
                DotCheck: begin
                    if (bad_pointers || count!=0 || dot_end>ds_pkg::DmaRamEnd) state <= Failed;
                    else begin
                        programmed <= 0;
                        same_vector <= streams==vector_ptr;
                        b_ready <= 0;
                        cursor <= streams;
                        dot_result <= 0;
                        state <= DotA;
                    end
                end
                DotA: if (ram_ready) begin
                    dot_a <= word_in;
                    upper_a <= ram_rdata[63:32];
                    if (same_vector) begin
                        dot_b <= word_in;
                        state <= DotIssue;
                    end else if (b_ready) state <= DotIssue;
                    else begin
                        cursor <= vector_ptr;
                        state <= DotB;
                    end
                end
                DotB: if (ram_ready) begin
                    dot_b <= word_in;
                    upper_b <= ram_rdata[63:32];
                    state <= DotIssue;
                end
                // After issue the two operand registers can collect the next
                // pair while the MAC finishes the preceding product and sum.
                DotIssue: begin
                    if (bad_dot) state <= Failed;
                    else if (ordered_ready) begin
                        if (remaining==1) state <= DotWait;
                        else begin
                            remaining <= remaining-1'b1;
                            streams <= streams+4;
                            vector_ptr <= vector_ptr+4;
                            b_ready <= !vector_ptr[2];
                            if (!streams[2]) dot_a <= upper_a;
                            if (!vector_ptr[2]) dot_b <= same_vector ? upper_a : upper_b;
                            if (streams[2]) begin
                                cursor <= streams+4;
                                state <= DotA;
                            end else if (vector_ptr[2]) begin
                                cursor <= vector_ptr+4;
                                state <= DotB;
                            end
                        end
                    end
                end
                DotWait: if (last_valid && !arithmetic_fault) begin
                    dot_result <= result;
                    state <= Idle;
                end
                RamDiscard: if (ram_ready) state <= Failed;
                GainDiscard: if (gain_ready) state <= Failed;
                Check: begin
                    if (malformed) state <= Failed;
                    else begin
                        programmed <= 0;
                        count <= 0;
                        cursor <= expand ? vector_ptr : streams;
                        term <= expand ? 0 : 1;
                        lane <= 0;
                        coefficient <= 0;
                        state <= Fetch;
                    end
                end
                Fetch: if (ram_ready) begin
                    if (|word_in[15:0] || (&word_in[30:23])) state <= Failed;
                    else begin
                        sample <= word_in[31:16];
                        state <= Issue;
                    end
                end
                Issue: begin
                    if (term!=4 || !last_lane) coefficient <= coefficient+1'b1;
                    if (last_lane) begin
                        lane <= 0;
                        state <= Collect;
                    end else lane <= lane+1'b1;
                end
                Collect: if (valid) begin
                    if (arithmetic_fault || (term==4 && (&rounded[14:7]))) state <= Failed;
                    else begin
                        sums[lane] <= term==4 ? {rounded,16'd0} : result;
                        if (last_lane) begin
                            lane <= 0;
                            if (term==4) begin
                                cursor <= expand ? streams : vector_ptr;
                                state <= Store;
                            end else begin
                                cursor <= term==0 ? streams : cursor+{14'd0,stride};
                                term <= term+1'b1;
                                state <= Fetch;
                            end
                        end else lane <= lane+1'b1;
                    end
                end
                Store: if (ram_ready) begin
                    if (!last_lane) begin
                        lane <= lane+1'b1;
                        cursor <= cursor+{14'd0,stride};
                    end else if (remaining==1) state <= Idle;
                    else begin
                        streams <= streams+4;
                        vector_ptr <= vector_ptr+4;
                        cursor <= (expand ? vector_ptr : streams)+4;
                        remaining <= remaining-1'b1;
                        term <= expand ? 0 : 1;
                        coefficient <= 0;
                        lane <= 0;
                        state <= Fetch;
                    end
                end
                default: state <= Failed;
            endcase
            // An older result can fail during a later RAM or logical gain
            // read. Preserve that offer through ACK (including both halves
            // of a split gain) so a bridge error wins before the first halt.
            // A simultaneous ACK has already closed the request.
            if ((ordered && arithmetic_fault) || (retire_value && result_fault)) begin
                if ((state==DotA || state==DotB || state==ValueRead) && !ram_ready)
                    state <= RamDiscard;
                else if (state==GainFetch && !gain_ready) state <= GainDiscard;
                else state <= Failed;
            end
        end
    end
endmodule
