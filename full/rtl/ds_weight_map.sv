// While stopped, program one or more 11-byte records, MSB first:
// slot (1..63), base (5 bytes), length (5 bytes). cfg_run locks the table.
// Physical ranges must be disjoint and in ascending address order.
// Slot numbers remain independent of physical order.
// Reset invalidates all entries; no RAM power-up contents are trusted.
module ds_weight_map (
    input logic clk,
    input logic rst_n,
    input logic clear,
    input logic cfg_valid,
    input logic cfg_run,
    input logic [7:0] cfg_data,
    output logic cfg_ready,
    output logic running,
    output logic cfg_error,
    input logic [7:0] slot,
    output logic mapped,
    output logic [39:0] base,
    output logic [39:0] length,
    input logic [7:0] stream_slot,
    output logic stream_mapped,
    output logic [39:0] stream_base,
    output logic [39:0] stream_length
);
    logic [63:0] present;
    logic [3:0] count;
    logic [79:0] buffer;
    // Exclusive end in units of eight bytes. Keep bit 40 so the last
    // legal end cannot wrap to zero and admit a following range.
    logic [40:3] last_end;
    logic ordered;
    wire [39:0] new_base = buffer[71:32];
    wire [39:0] new_length = {buffer[31:0], cfg_data};
    wire [40:0] limit = {1'b0, new_base} + {1'b0, new_length};
    wire legal=ordered && buffer[79:72]!=0 && buffer[79:78]==0 && !present[buffer[77:72]] &&
        new_base>=40'h0800000000 && new_base[4:0]==0 &&
        new_length!=0 && new_length[2:0]==0 && limit<=(41'd1<<40);
    assign cfg_ready = rst_n && !running && !cfg_error;
    wire write_entry = cfg_ready && cfg_valid && !cfg_run && !clear && count == 10 && legal;
    ds_rf #(
        .Width(80),
        .Depth(64)
    ) entries (
        .clk(clk),
        .we (write_entry),
        .wa (buffer[77:72]),
        .wd ({new_base, new_length}),
        .re (running),
        .ra (slot[5:0]),
        .rd ({base, length})
    );
    // One configuration transaction commits identically to both copies.
    // The optional burst client can look up a different slot every clock.
    ds_rf #(
        .Width(80),
        .Depth(64)
    ) stream_entries (
        .clk(clk),
        .we (write_entry),
        .wa (buffer[77:72]),
        .wd ({new_base, new_length}),
        .re (running),
        .ra (stream_slot[5:0]),
        .rd ({stream_base, stream_length})
    );
    always_ff @(posedge clk) begin
        if (!rst_n || clear) begin
            present <= 0;
            last_end <= 0;
            ordered <= 0;
            count <= 0;
            running <= 0;
            cfg_error <= 0;
            mapped <= 0;
            stream_mapped <= 0;
        end else begin
            mapped <= running && slot[7:6] == 0 && present[slot[5:0]];
            stream_mapped <= running && stream_slot[7:6] == 0 && present[stream_slot[5:0]];
            if (cfg_ready && cfg_run) begin
                if (count != 0 || cfg_valid || present == 0) cfg_error <= 1;
                else running <= 1;
            end else if (cfg_ready && cfg_valid) begin
                buffer <= {buffer[71:0], cfg_data};
                count  <= count + 1'b1;
                // At the first length byte the five base bytes are in
                // buffer[39:0]. Compare here, before the length adder
                // and the two RF write enables are needed on byte 11.
                if (count == 6) ordered <= {1'b0, buffer[39:3]} >= last_end;
                if (count == 10) begin
                    count <= 0;
                    if (!legal) cfg_error <= 1;
                    else begin
                        present[buffer[77:72]] <= 1;
                        last_end <= limit[40:3];
                    end
                end
            end
        end
    end
endmodule
