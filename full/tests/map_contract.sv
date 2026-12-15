// Two consecutive records with unconstrained contents. Decode the complete
// byte stream independently of the RTL's shift count and early comparison.
// Data readback through both register files is covered by axi_bridge_test.
module map_contract (
    input wire clk,
    input wire [7:0] cfg_data,
    output wire adjacent_top, partial_overlap
);
    logic [4:0] step = 0;
    logic [175:0] records;
    wire rst_n = step != 0;
    wire cfg_valid = step >= 1 && step <= 22;
    wire cfg_run = step == 23;
    wire clear = step == 25;
    wire cfg_ready, running, cfg_error, mapped, stream_mapped;
    wire [7:0] first = records[175:168], second = records[87:80];
    wire [39:0] a = records[167:128], n = records[127:88];
    wire [39:0] b = records[79:40], m = records[39:0];
    wire [40:0] end_a = {1'b0,a} + {1'b0,n};
    wire [40:0] end_b = {1'b0,b} + {1'b0,m};
    localparam logic [40:0] Limit = 41'd1 << 40;
    wire valid_pair = first >= 1 && first <= 63 && second >= 1 && second <= 63 &&
                       first != second && a >= (40'd1 << 35) && b >= (40'd1 << 35) &&
                       a[4:0] == 0 && b[4:0] == 0 && n != 0 && m != 0 &&
                       n[2:0] == 0 && m[2:0] == 0 && end_a <= Limit && end_b <= Limit;
    wire accept = valid_pair && end_a <= {1'b0,b};

    ds_weight_map dut (
        .clk(clk), .rst_n(rst_n), .clear(clear), .cfg_valid(cfg_valid),
        .cfg_data(cfg_data), .cfg_run(cfg_run), .cfg_ready(cfg_ready),
        .running(running), .cfg_error(cfg_error),
        .slot(first), .mapped(mapped), .base(), .length(),
        .stream_slot(second), .stream_mapped(stream_mapped),
        .stream_base(), .stream_length()
    );

    assign adjacent_top = step == 25 && mapped && stream_mapped && first > second &&
                          end_a == {1'b0,b} && end_b == Limit;
    assign partial_overlap = step == 25 && cfg_error && valid_pair && b > a &&
                             end_a == {1'b0,b} + 41'd8;
    always @(posedge clk) begin
        step <= step + 1'b1;
        if (cfg_valid) records <= {records[167:0], cfg_data};
        if (rst_n && step < 24) assert(!running);
        if (rst_n && step < 25) assert(!mapped && !stream_mapped);
        if (step == 23) begin
            assert(cfg_ready == accept);
            assert(cfg_error == !accept);
        end
        if (step == 24 || step == 25) begin
            assert(!cfg_ready);
            assert(running == accept);
            assert(cfg_error == !accept);
        end
        if (step == 25) begin
            assert(mapped == accept);
            assert(stream_mapped == accept);
        end
        if (step == 26) begin
            assert(cfg_ready && !running && !cfg_error);
            assert(!mapped && !stream_mapped);
        end
    end
endmodule
