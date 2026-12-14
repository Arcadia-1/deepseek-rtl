// One 64-bit weight beat per accepted transfer. The 1214 graph uses K
// divisible by 32. Each lane forms an exact product before Q40.56 alignment.
module ds_dense(
    input wire clk, resetn, push, start,
    input wire [15:0] x,
    input wire [1:0] fmt, // 0: F32 x2, 1: BF16 x4, 2: E4M3FN x8
    input wire [47:0] weights, scales,
    input wire [17:0] nrows,
    input wire [15:0] width_k,
    output wire busy, request,
    output wire [47:0] address,
    output wire [3:0] read_bytes,
    input wire ready,
    input wire [63:0] data,
    output wire valid,
    input wire consume,
    output wire [31:0] result,
    output reg fault
);
    localparam [2:0] IDLE=0, SCALE=1, WEIGHT=2, DRAIN=3, OUTPUT_ROW=4;
    reg [2:0] state;
    reg [15:0] wr;
    reg [14:0] col;
    reg [17:0] row;
    reg [47:0] ptr, srow;
    reg signed [95:0] acc;
    wire fp8=fmt==2;
    wire [3:0] lanes=fp8 ? 4'd8 : fmt==1 ? 4'd4 : 4'd2;
    wire [15:0] next_col={1'b0,col}+{12'd0,lanes};
    wire last=next_col==width_k;
    wire take=state==WEIGHT && ready;
    assign read_bytes=state==SCALE ? 4'd1 : 4'd8;
    assign busy=state!=IDLE;
    assign valid=state==OUTPUT_ROW;
    assign request=state==WEIGHT || state==SCALE;
    assign address=state==SCALE ? srow+{38'd0,col[14:5]} : ptr;

    // Eight independent synchronous SRAM banks. Prefetch only on acceptance.
    wire [14:3] rd_col=take ? (last ? 12'd0 : next_col[14:3]) : col[14:3];
    wire [127:0] vec;
    for(genvar b=0;b<8;b=b+1) begin: bank
        reg [15:0] ram[0:4095];
        reg [15:0] q;
        always @(posedge clk) begin
            if(push && wr[2:0]==b[2:0]) ram[wr[14:3]]<=x;
            q<=ram[rd_col[14:3]];
        end
        assign vec[16*b+:16]=q;
    end

    // One scale per 32x32 tile. Row zero of each tile fills the local
    // scale row. All subsequent rows read that buffer, never stale SRAM.
    reg [7:0] scale_ram[0:1023];
    reg [7:0] fetched_scale, cached_scale;
    wire fill=row[4:0]==0;
    wire [7:0] scale=fill ? fetched_scale : cached_scale;
    always @(posedge clk) begin
        if(state==SCALE && ready) begin
            scale_ram[col[14:5]]<=data[7:0];
            fetched_scale<=data[7:0];
        end
        cached_scale<=scale_ram[rd_col[14:5]];
    end

    reg signed [95:0] term[0:7];
    reg signed [96:0] pair_sum[0:3];
    reg signed [97:0] quad_sum[0:1];
    reg signed [98:0] beat_sum;
    reg [4:0] pipe;
    wire [7:0] invalid;
    for(genvar i=0;i<8;i=i+1) begin: lane
        // Each 8-element bank group supplies 1, 2, or 4 consecutive beats.
        wire active=lanes>i;
        wire [2:0] index=col[2:0]+i[2:0];
        wire [15:0] a=vec[{index,4'b0}+:16];
        wire [7:0] code=data[8*i+:8];
        wire [31:0] w=fmt==1 ? {data[16*(i%4)+:16],16'd0} : data[32*(i%2)+:32];
        wire [7:0] ma={1'b1,a[6:0]};
        wire [23:0] mb=fp8 ? {20'd0,|code[6:3],code[2:0]} : {1'b1,w[22:0]};
        wire [10:0] ex={3'b0,a[14:7]};
        wire [10:0] ew=code[6:3]==0 ? 11'd1 : {7'd0,code[6:3]};
        wire signed [10:0] s=fp8 ? $signed(ex+ew+{3'b0,scale}-11'd215)
                                 : $signed(ex+{3'b0,w[30:23]}-11'd228);
        wire nz=|a[14:7] && (fp8 ? (|code[6:0]) : (|w[30:23]));
        assign invalid[i]=active && ((&a[14:7]) || (fp8 ? (&code[6:0]) : (&w[30:23])) ||
                                      (nz && s>(fp8 ? 83 : 63)));
        reg [31:0] prod;
        reg signed [10:0] shift;
        reg neg;
        wire [95:0] mag=shift < -31 ? 96'd0 :
            (shift<0 ? {64'd0,prod}>>(-shift[4:0]) : {64'd0,prod}<<shift[6:0]);
        always @(posedge clk) begin
            if(take) begin
                prod<=(active && nz) ? ma*mb : 32'd0;
                shift<=s;
                neg<=a[15]^(fp8 ? code[7] : w[31]);
            end
            if(pipe[0]) term[i]<=neg ? -$signed(mag) : $signed(mag);
        end
    end
    // Sign-extend at each tree level. The pipeline drains on every row;
    // bubbles in the memory response stream never advance the column twice.
    always @(posedge clk) begin
        if(pipe[1]) for(integer j=0;j<4;j=j+1)
            pair_sum[j]<=term[2*j]+term[2*j+1];
        if(pipe[2]) for(integer j=0;j<2;j=j+1)
            quad_sum[j]<=pair_sum[2*j]+pair_sum[2*j+1];
        if(pipe[3]) beat_sum<=quad_sum[0]+quad_sum[1];
    end
    wire signed [99:0] total=beat_sum+$signed({{4{acc[95]}},acc});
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
        if(!resetn) begin
            state<=IDLE; wr<=0; col<=0; fault<=0; pipe<=0;
        end else begin
            pipe<={pipe[3:0],take};
            if(push) wr<=wr+1'b1;
            if(pipe[4]) begin
                acc<=total[95:0];
                if(total[99:96]!={4{total[95]}}) fault<=1;
            end
            case(state)
                IDLE: if(start) begin
                    wr<=0; row<=0; col<=0; acc<=0; ptr<=weights; srow<=scales;
                    if(fmt==3 || nrows==0 || width_k==0 || width_k>32768 ||
                       width_k[4:0]!=0 || wr!=width_k) begin
                        fault<=1; state<=IDLE;
                    end else state<=fp8 ? SCALE : WEIGHT;
                end
                SCALE: if(ready) begin
                    state<=WEIGHT;
                    if(data[7:0]==255) fault<=1;
                end
                WEIGHT: if(ready) begin
                    if(|invalid) fault<=1;
                    ptr<=ptr+48'd8;
                    col<=last ? 15'd0 : next_col[14:0];
                    if(last) state<=DRAIN;
                    else if(fp8 && fill && next_col[4:0]==0) state<=SCALE;
                end
                DRAIN: if(pipe==5'b10000) state<=OUTPUT_ROW;
                OUTPUT_ROW: if(consume) begin
                    acc<=0; col<=0; row<=row+1'b1;
                    if(&row[4:0]) srow<=srow+{37'd0,width_k[15:5]};
                    if(row+1'b1>=nrows) state<=IDLE;
                    else state<=fp8 && (&row[4:0]) ? SCALE : WEIGHT;
                end
                default: begin state<=IDLE; fault<=1; end
            endcase
        end
    end
endmodule
