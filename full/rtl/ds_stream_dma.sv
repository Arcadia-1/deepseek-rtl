// Expand packed AXI words into the MoE core's original beat order.
// One 64-bit beat holds four BF16 gate entries, two routed FP4 groups
// of eight, or one shared FP8 group of eight. Only consume on sink_ready.
module ds_stream_dma(
    input wire clk, resetn,
    input wire [15:0] h, f,
    input wire gate_start, expert_start, shared,
    input wire [31:0] bias,
    input wire [47:0] w1,s1,w3,s3,w2,s2,
    output wire busy, request,
    output wire [47:0] address,
    output wire [3:0] read_bytes,
    input wire ready,
    input wire [63:0] data,
    output wire send,
    input wire sink_ready,
    output wire [63:0] word,
    output wire [7:0] scale
);
    localparam IDLE=0,GATE=1,SCALE=2,DATA=3;
    reg [1:0] state, matrix;
    reg [15:0] row, col;
    reg [31:0] saved_bias;
    reg [47:0] gate_ptr;
    reg [47:0] gate_tail;
    reg [31:0] routed_tail;
    reg [63:0] scales;
    wire [15:0] k=matrix==2 ? f : h;
    wire [31:0] offset=(row*k)+{16'b0,col};
    wire [31:0] scale_offset=((shared ? {21'd0,row[15:5]} : {16'b0,row})*k+{16'b0,col})>>5;
    wire [47:0] wbase=matrix==0 ? w1 : matrix==1 ? w3 : w2;
    wire [47:0] sbase=matrix==0 ? s1 : matrix==1 ? s3 : s2;
    // Narrow test graphs have fewer than eight scales per row. Never
    // read a partial scale group as a full word at a tensor boundary.
    wire pack_scales=k[7:0]==0;
    wire cached_gate=state==GATE && (|col[1:0]);
    wire cached_fp4=state==DATA && !shared && col[3];
    wire cached=cached_gate || cached_fp4;
    wire payload=state==GATE || state==DATA;
    assign read_bytes=state==SCALE && !pack_scales ? 4'd1 : 4'd8;
    assign busy=state!=IDLE;
    assign request=state==SCALE || (payload && !cached && sink_ready);
    assign address=state==GATE ? gate_ptr :
        state==SCALE ? sbase+{16'b0,scale_offset} :
        wbase+{16'b0,(shared ? offset : (offset>>1))};
    assign send=payload && sink_ready && (cached || ready);
    assign word=state==GATE ? {saved_bias,16'b0,cached_gate ? gate_tail[15:0] : data[15:0]} :
        shared ? data : {32'd0,cached_fp4 ? routed_tail : data[31:0]};
    assign scale=scales[7:0];
    always @(posedge clk) begin
        if(!resetn) begin state<=IDLE; scales<=0; end
        else case(state)
            IDLE: begin
                col<=0; row<=0; matrix<=0;
                if(gate_start) begin gate_ptr<=w1; saved_bias<=bias; state<=GATE; end
                else if(expert_start) state<=SCALE;
            end
            GATE: if(send) begin
                if(!cached_gate) begin
                    gate_tail<=data[63:16]; gate_ptr<=gate_ptr+8;
                end else gate_tail<={16'd0,gate_tail[47:16]};
                col<=col+1'b1;
                if(col+1'b1==h) state<=IDLE;
            end
            SCALE: if(ready) begin scales<=data; state<=DATA; end
            DATA: if(send) begin
                if(!shared && !cached_fp4) routed_tail<=data[63:32];
                col<=col+8;
                if(col[4:0]==24) begin
                    if(!pack_scales || col[7:5]==7) state<=SCALE;
                    else scales<={8'd0,scales[63:8]};
                end
                if(col+8==k) begin
                    col<=0;
                    if(matrix==0) matrix<=1;
                    else if(matrix==1) begin
                        if(row+1'b1==f) begin matrix<=2; row<=0; end
                        else begin matrix<=0; row<=row+1'b1; end
                    end else if(row+1'b1==h) state<=IDLE;
                    else row<=row+1'b1;
                end
            end
        endcase
    end
endmodule
