// =============================================================================
// yx_a_prefetch.v — A 板：BRAM FIFO → sender 之间的 LUTRAM 预取缓冲（R8）
//
// 【为什么存在】
//   R6/R7 的关键路径是「u_afifo 的 BRAM 输出 → sender 的组合逻辑」：
//       EMB32K clk2q        3.970 ns
//       clk125 网络 (fo=628) 2.201 ns
//       BRAM→LUT 单根线      1.692 ns
//       LUT3                0.431 ns   = 7.740 / 8.000 ns（R6 实测）
//   8 ns 里 6.17 ns 是硬核 + 时钟网络，逻辑只有 1 级。R7 试过给 rd_data
//   加寄存器，但那会破坏 sender 的「src_data 必须与 src_valid && src_ready
//   同拍」契约（实测 a_loop 的 hdr_ok 3→1、golden 0→3371）。
//
// 【本模块的做法】
//   把 BRAM 读出来的一级数据先落进 32 深 × 8 bit 的**分布式 RAM（LUTRAM）**，
//   sender 从 LUTRAM 组合读。原路径被切成两段：
//       P1：BRAM clk2q → 预取写口     ≈ 3.97 + 短走线 ≈ 5.2 ns
//       P2：LUTRAM 组合读 → sender    ≈ 0.6 + 走线 + src_data_q ≈ 2.0 ns
//   sender 一行不改，契约原样保持（src_valid/src_data/src_ready 仍同拍）。
//
// 【必须用 LUTRAM 不能用 BRAM】
//   用 BRAM 会把 3.97 ns 的 clk2q 又带回 P2，前功尽弃。
//   32×8 = 256 bit，推断成 LUTRAM 约占 100~200 LUT。
//   ★ 写法必须是「异步读」：assign src_data = mem[rp]（组合）。
//     若写成 always @(posedge clk) 同步读，TD 会推成 BRAM 或加一级寄存器，
//     两者都会把路径拉长——这正是本模块唯一不能写错的地方。
//
// 【吸收 afifo 的 0,0,1 三分频】
//   u_afifo 的 rd_valid 实测是 0,0,1 的节奏（rd_more 格雷比较链留的气泡）。
//   本模块写侧按 rd_valid 写，读侧只要非空就给出 src_valid，
//   于是 sender 看到的是「连续可用」，而不是三分频的稀疏脉冲。
//
// 【时序】
//   跨时钟：写 @clk125（afifo 读口），读 @clk125（sender）。同域，无 CDC。
// =============================================================================
module yx_a_prefetch #(
    parameter integer AW = 5          // 32 深
)(
    input  wire        clk,           // 125 MHz（afifo 读口与 sender 同域）
    input  wire        rst_n,

    // ---- 上游：u_afifo 读口 ----
    input  wire [7:0]  in_data,
    input  wire        in_valid,
    output wire        in_ready,      // = 预取未满

    // ---- 下游：yx_a_vq_sender ----
    output wire [7:0]  out_data,      // LUTRAM 组合读
    output wire        out_valid,     // = 非空
    input  wire        out_ready,     // sender 的 src_ready

    // ---- 观测 ----
    output wire [AW:0] level,         // 当前占用（字节）
    output reg  [15:0] overflow_cnt   // 上游有数但预取满 → 丢弃计数（应恒 0）
);

    localparam DEPTH = (1 << AW);

    reg  [7:0]    mem [0:DEPTH-1];    // ★ 组合读 → 分布式 RAM
    reg  [AW-1:0] wp, rp;
    reg  [AW:0]   occ;                // 0..DEPTH

    wire full  = (occ == DEPTH[AW:0]);
    wire empty = (occ == {(AW+1){1'b0}});

    assign in_ready = !full;
    assign out_valid = !empty;
    assign out_data  = mem[rp];       // ★ 异步读：不加拍，这正是路径切分的关键
    assign level     = occ;

    wire wr = in_valid  && in_ready;
    wire rd = out_valid && out_ready;

    integer i;
    always @(posedge clk) begin
        if (wr) mem[wp] <= in_data;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wp <= {AW{1'b0}};
            rp <= {AW{1'b0}};
            occ <= {(AW+1){1'b0}};
            overflow_cnt <= 16'd0;
        end else begin
            if (wr) wp <= wp + 1'b1;
            if (rd) rp <= rp + 1'b1;
            // ★ occ 单点更新，避免 wr/rd 同拍时两条赋值互相覆盖
            case ({wr, rd})
                2'b10:   occ <= occ + 1'b1;
                2'b01:   occ <= occ - 1'b1;
                default: occ <= occ;
            endcase
            // 上游 valid 但满（本设计 in_ready=!full，理论上不会发生）
            if (in_valid && full) overflow_cnt <= overflow_cnt + 16'd1;
        end
    end

endmodule