// Gather an entire expert directly from a raw safetensors layout.
// Each weight block has one scale fetch followed by four accepted beats.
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
    output reg [7:0] scale
);
    localparam IDLE=0,GATE=1,SCALE=2,DATA=3;
    reg [1:0] state, matrix;
    reg [15:0] row, col;
    reg [31:0] saved_bias;
    reg [47:0] gate_ptr;
    wire [15:0] k=matrix==2 ? f : h;
    wire [31:0] offset=(row*k)+{16'b0,col};
    wire [31:0] scale_offset=((shared ? {21'd0,row[15:5]} : {16'b0,row})*k+{16'b0,col})>>5;
    wire [47:0] wbase=matrix==0 ? w1 : matrix==1 ? w3 : w2;
    wire [47:0] sbase=matrix==0 ? s1 : matrix==1 ? s3 : s2;
    assign read_bytes=state==SCALE ? 4'd1 : state==GATE ? 4'd2 : shared ? 4'd8 : 4'd4;
    assign busy=state!=IDLE;
    assign request=state==SCALE || ((state==GATE || state==DATA) && sink_ready);
    assign address=state==GATE ? gate_ptr :
        state==SCALE ? sbase+{16'b0,scale_offset} :
        wbase+{16'b0,(shared ? offset : (offset>>1))};
    assign send=request && ready && state!=SCALE;
    assign word=state==GATE ? {saved_bias,16'b0,data[15:0]} : data;
    always @(posedge clk) begin
        if(!resetn) begin state<=IDLE; scale<=0; end
        else case(state)
            IDLE: begin
                col<=0; row<=0; matrix<=0;
                if(gate_start) begin gate_ptr<=w1; saved_bias<=bias; state<=GATE; end
                else if(expert_start) state<=SCALE;
            end
            GATE: if(send) begin
                gate_ptr<=gate_ptr+2; col<=col+1'b1;
                if(col+1'b1==h) state<=IDLE;
            end
            SCALE: if(ready) begin scale<=data[7:0]; state<=DATA; end
            DATA: if(send) begin
                col<=col+8;
                if(col[4:0]==24) state<=SCALE;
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
