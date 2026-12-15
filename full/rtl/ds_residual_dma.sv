// Shared residual transform for the four streams. Coefficients arrive in
// input-major order. Each column finishes reading all old values before
// overwriting any of them. The SoC fences stores and grants exclusive RAM.
module ds_residual_dma (
    input logic clk, rst_n, active, write_reg, full_word,
    input logic [2:0] reg_id,
    input logic [31:0] arg,
    output logic busy, fault,
    output logic ram_valid,
    output logic [34:0] ram_addr,
    output logic [31:0] ram_wdata,
    output logic [3:0] ram_strb,
    input logic ram_ready,
    input logic [63:0] ram_rdata
);
    typedef enum logic [2:0] {Idle, Check, Fetch, Issue, Collect, Store, Failed} state_t;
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
    wire malformed = programmed!=3 || count!=(expand ? 20 : 4) ||
                     streams<32'h10000 || vector_ptr<32'h10000 ||
                     |streams[1:0] || |vector_ptr[1:0] ||
                     streams_end>33'h04000000 || vector_end>33'h04000000 ||
                     ({1'b0,streams}<vector_end && {1'b0,vector_ptr}<streams_end);
    wire [31:0] word_in = cursor[2] ? ram_rdata[63:32] : ram_rdata[31:0];
    wire last_lane = !expand || lane==3;
    wire [31:0] result;
    wire valid, arithmetic_fault;
    wire [15:0] rounded = result[31:16] +
        {15'd0,result[15] && (result[16] || (|result[14:0]))};
    // Up to four consecutive issues, all retired in order before the next
    // input term. Collapse starts from +0. Expand starts from post * y.
    ds_mix_mac mac (
        .clk(clk), .rst_n(rst_n), .issue(active && state==Issue),
        .multiply_only(term==0), .coefficient(coeff[coefficient]),
        .sample(sample), .accumulator(term==1 && !expand ? 32'd0 : sums[lane]),
        .valid(valid), .result(result), .fault(arithmetic_fault)
    );
    assign busy = state!=Idle;
    assign fault = state==Failed;
    assign ram_valid = active && (state==Fetch || state==Store);
    assign ram_addr = {3'd0,cursor};
    assign ram_strb = state==Store ? 4'hf : 4'h0;
    assign ram_wdata = sums[lane];
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= Idle;
            programmed <= 0;
            count <= 0;
            coefficient <= 0;
            lane <= 0;
            cursor <= 0;
        end else if (active) begin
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
                            expand <= arg[16];
                            stride <= {arg[15:0],2'b00};
                            remaining <= arg[15:0];
                            if (|arg[31:17] || arg[15:0]==0 || arg[15:0]>5120 || |arg[4:0])
                                state <= Failed;
                            else state <= Check;
                        end
                        default: state <= Failed;
                    endcase
                end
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
        end
    end
endmodule
