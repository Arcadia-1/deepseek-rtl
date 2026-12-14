// Streaming row engine. Inputs stored as BF16, already block-rounded for FP8.
// F32=0, BF16=1, E4M3/32x32 UE8M0=2. Addresses are byte addresses.
module ds_dense(
    input wire clk, resetn, push, start,
    input wire [15:0] x,
    input wire [1:0] fmt,
    input wire [47:0] weights, scales,
    input wire [17:0] nrows,
    input wire [15:0] width_k,
    output wire busy, request,
    output wire [47:0] address,
    output wire [3:0] read_bytes,
    input wire ready,
    input wire [31:0] data,
    output wire valid,
    input wire consume,
    output wire [31:0] result,
    output reg fault
);
    localparam IDLE=0, SCALE=1, WEIGHT=2, OUTPUT_ROW=3;
    reg [1:0] state;
    reg [15:0] vec [0:32767];
    reg [14:0] wr,col;
    reg [17:0] row;
    reg [47:0] ptr, srow;
    reg [7:0] scale;
    reg signed [95:0] acc;
    assign read_bytes=state==SCALE || fmt==2 ? 4'd1 : fmt==1 ? 4'd2 : 4'd4;
    assign busy=state!=IDLE;
    assign valid=state==OUTPUT_ROW;
    assign request=state==WEIGHT || state==SCALE;
    assign address=state==SCALE ? srow+{38'd0,col[14:5]} : ptr;
    wire [15:0] a=vec[col];
    wire fp8=fmt==2;
    wire [31:0] b=fmt==1 ? {data[15:0],16'b0} : data[31:0];
    wire [7:0] ma={1'b1,a[6:0]};
    wire [23:0] mb=fp8 ? {20'd0,|data[6:3],data[2:0]} : {1'b1,b[22:0]};
    wire [31:0] prod=ma*mb;
    wire [10:0] ex={3'b0,a[14:7]};
    // BF: (ea-134)+(eb-150)+56. FP8: (ea-134)+(ew-10)+(s-127)+56.
    wire [10:0] ew=data[6:3]==0 ? 11'd1 : {7'd0,data[6:3]};
    wire signed [10:0] shift=fp8 ? $signed(ex+ew+{3'b0,scale}-11'd215)
                                 : $signed(ex+{3'b0,b[30:23]}-11'd228);
    wire nz=|a[14:7] && (fp8 ? (|data[6:0]) : (|b[30:23]));
    wire [95:0] mag=!nz || shift < -31 ? 96'd0 :
        (shift<0 ? {64'd0,prod}>>(-shift[4:0]) : {64'd0,prod}<<shift[6:0]);
    wire sign_prod=a[15]^(fp8 ? data[7] : b[31]);
    wire signed [96:0] add=$signed({acc[95],acc})+
        (sign_prod ? -$signed({1'b0,mag}) : $signed({1'b0,mag}));
    // Q40.56 to binary32 with round-to-nearest-even.
    wire [95:0] m=acc[95] ? -acc : acc;
    reg [6:0] lead;
    always @* begin
        lead=0;
        for(integer i=0;i<96;i=i+1) if(m[i]) lead=i[6:0];
    end
    wire [6:0] cut=lead>23 ? lead-7'd23 : 7'd0;
    wire [95:0] residue=m & ((96'd1<<cut)-1'b1);
    wire [95:0] half=96'd1<<(cut-1'b1);
    wire [22:0] mant=lead>23 ? 23'(m>>cut) : 23'(m<<(7'd23-lead));
    wire bump=cut!=0 && (residue>half || (residue==half && mant[0]));
    wire [30:0] enc={8'd71+{1'b0,lead},mant[22:0]}+{30'd0,bump};
    assign result=m==0 ? 32'd0 : {acc[95],enc};
    always @(posedge clk) begin
        if(!resetn) begin state<=IDLE; wr<=0; fault<=0; end
        else begin
            if(push) begin vec[wr]<=x; wr<=wr+1'b1; end
            case(state)
                IDLE: if(start) begin
                    wr<=0; row<=0; col<=0; acc<=0; ptr<=weights; srow<=scales;
                    state<=fp8 ? SCALE : WEIGHT;
                end
                SCALE: if(ready) begin
                    scale<=data[7:0]; state<=WEIGHT;
                    if(data[7:0]==255) fault<=1;
                end
                WEIGHT: if(ready) begin
                    acc<=add[95:0];
                    ptr<=ptr+(fp8 ? 48'd1 : fmt==1 ? 48'd2 : 48'd4);
                    if((&a[14:7]) || (fp8 ? (&data[6:0]) : (&b[30:23])) ||
                       (nz && shift>(fp8 ? 83 : 63)) || add[96]!=add[95]) fault<=1;
                    if({1'b0,col}+16'd1==width_k) state<=OUTPUT_ROW;
                    else begin
                        col<=col+1'b1;
                        if(fp8 && (&col[4:0])) state<=SCALE;
                    end
                end
                OUTPUT_ROW: if(consume) begin
                    acc<=0; col<=0; row<=row+1'b1;
                    if(&row[4:0]) srow<=srow+{37'd0,width_k[15:5]};
                    state<=row+1'b1==nrows ? IDLE : fp8 ? SCALE : WEIGHT;
                end
            endcase
        end
    end
endmodule
