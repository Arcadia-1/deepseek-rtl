// Ordered, posted RV32 RAM writes. Acknowledging an enqueue also updates
// the CPU cache. A cache miss cannot pass a buffered byte or word store.
// The bridge owns a submitted AXI transfer through its response on stop.
module ds_store_queue (
    input logic clk, rst_n, active,
    input logic valid,
    input logic [34:0] addr,
    input logic [31:0] wdata,
    input logic [3:0] strb,
    output logic ready, empty,
    output logic ram_valid,
    output logic [34:0] ram_addr,
    output logic [31:0] ram_wdata,
    output logic [3:0] ram_strb,
    input logic ram_ready
);
    logic [70:0] entries[0:7];
    logic [2:0] head, tail;
    logic [3:0] count;
    wire store = |strb;
    assign empty = count == 0;
    wire pop = active && !empty && ram_ready;
    assign ready = active && (store ? (count < 8 || pop) : (empty && ram_ready));
    wire push = valid && store && ready;
    assign ram_valid = active && (!empty || (valid && !store));
    assign {ram_addr, ram_wdata, ram_strb} = empty ? {addr, 36'd0} : entries[head];

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            count <= 0;
            head <= 0;
            tail <= 0;
        end else begin
            if (push) begin
                entries[tail] <= {addr, wdata, strb};
                tail <= tail + 1'b1;
            end
            if (pop) head <= head + 1'b1;
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
        end
    end
endmodule
