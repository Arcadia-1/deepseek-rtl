// Firmware-driven token-to-token SoC. Both buses complete when valid && ready.
// ram is 32-bit little-endian with byte strobes. weights is a 64-bit unaligned
// read port, address = {safetensors shard ordinal [7:0], byte offset [39:0]}.
module ds_soc(
    input wire clk, resetn,
    output wire ram_valid, input wire ram_ready,
    output wire [34:0] ram_addr, output wire [31:0] ram_wdata,
    output wire [3:0] ram_strb, input wire [31:0] ram_rdata,
    output wire weight_valid, input wire weight_ready,
    output wire [3:0] weight_bytes,
    output wire [47:0] weight_addr, input wire [63:0] weight_data,
    output wire token_valid, input wire token_ready, output wire [31:0] token_id,
    output reg halted, output reg [31:0] status,
    output reg [31:0] progress, output wire trap
);
    wire v,ack,look_read,mem_ack;
    wire [31:0] look_addr, mem_data;
    wire [31:0] a,d,r;
    wire [3:0] st;
    picorv32 #(.PROGADDR_RESET(32'h10000),.STACKADDR(32'h03fffff0),
        .ENABLE_FAST_MUL(1),.ENABLE_DIV(1),.BARREL_SHIFTER(1),.ENABLE_COUNTERS(0),
        .ENABLE_COUNTERS64(0),.REGS_INIT_ZERO(1)) cpu(
        .clk(clk),.resetn(resetn),.trap(trap),.mem_valid(v),.mem_ready(ack),
        .mem_addr(a),.mem_wdata(d),.mem_wstrb(st),.mem_rdata(r),
        .mem_la_read(look_read),.mem_la_addr(look_addr),
        .irq(32'b0),.pcpi_wr(1'b0),.pcpi_rd(32'b0),.pcpi_wait(1'b0),.pcpi_ready(1'b0));
    wire io=v && a[31:30]==2'b01;
    wire [5:0] port=a[7:2];
    wire wr=io && (|st);
    wire rd=io && !(|st);
    ds_cpu_cache cache(.clk(clk),.resetn(resetn),
        .look_read(look_read),.look_index(look_addr[13:2]),
        .cpu_valid(v && a[31:30]==0),.physical_word(ram_addr[34:2]),
        .strb(st),.wdata(d),.cpu_ready(mem_ack),.cpu_data(mem_data),
        .ram_valid(ram_valid),.ram_ready(ram_ready),.ram_rdata(ram_rdata));
    // 256 MiB CPU aperture for the per-source compressed KV and index-key cache.
    reg [6:0] bank;
    assign ram_addr=a[31:28]==4'h1 ? {bank,a[27:0]} : {3'd0,a}; assign ram_wdata=d; assign ram_strb=st;
    assign token_valid=wr && port==1;
    assign token_id=d;
    reg [16:0] page;
    reg [47:0] base[0:5];
    reg [15:0] k;
    reg [17:0] n;
    reg [1:0] fmt;
    reg [15:0] h,f;
    reg is_shared;
    reg [31:0] head_word;
    reg [7:0] host_scale;
    wire mbusy, dbusy, mreq, dreq, dvalid, dfault;
    wire [47:0] ma,da;
    wire [3:0] mbytes,dbytes;
    assign weight_bytes=mbusy ? mbytes : dbusy ? dbytes : 4'd4;
    wire [31:0] dense_result;
    wire free_bus=!mbusy && !dbusy;
    wire scalar=v && a[31] && free_bus;
    assign weight_valid=mreq || dreq || scalar;
    assign weight_addr=mbusy ? ma : dbusy ? da : {page,a[30:0]};
    ds_dense dense(.clk(clk),.resetn(resetn),.push(wr && port==4 && free_bus),
        .start(wr && port==5 && free_bus),.x(d[15:0]),.fmt(fmt),
        .weights(base[0]),.scales(base[1]),.nrows(n),.width_k(k),
        .busy(dbusy),.request(dreq),.address(da),.read_bytes(dbytes),.ready(weight_ready),
        .data(weight_data),.valid(dvalid),.consume(rd && port==8),
        .result(dense_result),.fault(dfault));

    wire msend, mready, req, oval, cre;
    wire [63:0] mword;
    wire [7:0] mscale;
    wire [8:0] eid;
    wire [15:0] alpha, obf;
    wire [4:0] err;
    wire [63:0] unused_fixed;
    wire unused_done;
    ds_stream_dma dma(.clk(clk),.resetn(resetn),.h(h),.f(f),
        .gate_start(wr && port==11 && free_bus),.expert_start(wr && port==13 && free_bus),
        .shared(is_shared),.bias(d),.w1(base[0]),.s1(base[1]),.w3(base[2]),
        .s3(base[3]),.w2(base[4]),.s2(base[5]),.busy(mbusy),.request(mreq),
        .address(ma),.read_bytes(mbytes),.ready(weight_ready),.data(weight_data),.send(msend),
        .sink_ready(mready),.word(mword),.scale(mscale));
    ds_chip moe(.clk(clk),.rst_n(resetn),.cmd_valid(wr && port==9 && free_bus),
        .cmd_ready(cre),.host_gate(d[16]),.hidden_blocks(d[7:0]),.ffn_blocks(d[15:8]),
        .in_valid(mbusy ? msend : wr && port==10),.in_ready(mready),
        .in_data(mbusy ? mword : {head_word,d}),.in_scale(mbusy ? mscale : host_scale),
        .req_valid(req),.req_ready(rd && port==12),.req_id(eid),.req_alpha(alpha),
        .out_valid(oval),.out_ready(rd && port==14),.out_data(unused_fixed),
        .out_bf16(obf),.done(unused_done),.error(err));
    reg io_ready;
    always @* begin
        case(port)
            1: io_ready=token_ready;
            8: io_ready=dvalid;
            9: io_ready=free_bus && cre;
            10: io_ready=free_bus && mready;
            12: io_ready=req;
            14: io_ready=oval;
            default: io_ready=free_bus;
        endcase
    end
    assign ack=(io && io_ready) || (scalar && weight_ready) || mem_ack;
    assign r=a[31] ? weight_data[31:0] : !io ? mem_data :
        port==8 ? dense_result : port==12 ? {alpha,7'b0,eid} :
        port==14 ? {16'd0,obf} : {26'd0,dfault,err};
    always @(posedge clk) begin
        if(!resetn) begin
            halted<=0; status<=0; progress<=0; is_shared<=0; page<=0; head_word<=0; host_scale<=0; bank<=0;
        end else if(dfault && !dbusy) begin
            // A rejected shape issues no memory access and no row response.
            // Terminate even if the driver is waiting for that first row.
            halted<=1; status<=32'h120;
        end else begin
            if(rd && port==12 && req) is_shared<=eid==384;
            if(wr && ack) case(port)
                0: page<=d[16:0];
                2: begin halted<=1; status<=d; end
                3: progress<=d;
                6: k<=d[15:0];
                7: begin fmt<=d[25:24]; n<=d[17:0]; end
                9: begin h<={3'b0,d[7:0],5'd0}; f<={3'b0,d[15:8],5'd0}; end
                28: head_word<=d;
                29: host_scale<=d[7:0];
                30: bank<=d[6:0];
                default: if(port>=16 && port<28) begin
                    if(port[0]) base[port[3:1]][47:32]<=d[15:0];
                    else base[port[3:1]][31:0]<=d;
                end
            endcase
        end
    end
endmodule
