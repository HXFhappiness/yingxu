// yx_a_credit_cdc.v — 板 A：credit 更新跨时钟域（P7-c）
//
// 为什么需要：credit 包由 A 的 PHY 收回，`yx_a_credit_rx` 跑在 **gmii_rx_clk**
// （PHY 的 RXC 125M）；发送器 `yx_a_vq_sender` 跑在 **A 自有 PLL 的 125M**。
// 两域同频不同源 —— 16 bit 的 room 直接跨域采样会撕裂（采到一半新一半旧）。
//
// 做法：与 B 侧 `yx_b_credit_tx` 完全同构的**两相握手**（toggle/ack）：
//
//   src 域（RX）                          dst 域（发送器）
//   ─────────────                         ─────────────────
//   src_update ─┬─► 锁存 room/seq 到 hold    tgl ─2FF► 检测跳变
//               └─► 翻转 tgl  ══════════════════════► 采 hold（此刻稳定）
//                                                    └► dst_update（单拍）
//        ack_sync ◄─2FF── ack ◄────────────────────────┘
//   （tgl 只有在 ack 追上后才允许再次翻转 → hold 在传送期间不会被改写）
//
// 安全性：
//   · 撕裂：不可能 —— hold 只在"无传送在途"时改写，dst 采样时它恒定。
//   · 顺序：只有一条传送通道，dst 看到的永远是**按时间先后**的子序列。
//   · 偏旧：传送在途时新的更新被丢弃（`ovf_drops`），dst 只会看到更旧的 room。
//     **旧 room 对发送器是安全方向**：窗口记账是 `(WIN − room_old) + launched`，
//     而 launched 一直在累加，所以估计占用只会偏大 → 少发，不会多发
//     （见 P7-b 文档 §2.4b）。
//   · 旧包：dst 比较 seq，与上一次相同则只回 ack、不发脉冲（`dup_drops`）。
//
// 时延：src 锁存 → dst 看到 ≈ 2~4 个 dst 拍 + 2 个 src 拍（约 40 ns），
//       相对 32 µs 的上报周期可忽略。
module yx_a_credit_cdc (
    // ---- src：credit 接收域 ----
    input  wire        src_clk,
    input  wire        src_rst_p,      // 高有效
    input  wire        src_update,     // 单拍：收到一个合法 credit
    input  wire [15:0] src_room,
    input  wire [7:0]  src_seq,

    // ---- dst：发送器域 ----
    input  wire        dst_clk,
    input  wire        dst_rst_p,      // 高有效
    output reg         dst_update,     // 单拍
    output reg  [15:0] dst_room,
    output reg  [7:0]  dst_seq,

    // ---- 观测 ----
    output reg  [15:0] ovf_drops,      // src：上一次传送未确认，本次更新被丢弃
    output reg  [15:0] dup_drops       // dst：seq 未前进（旧包），不发脉冲
);
    // 所有寄存器先声明（Verilog-2001 要求先声明后使用）
    reg  [15:0] hold_room;             // src 域：room 快照
    reg  [7:0]  hold_seq;              // src 域：seq 快照
    reg         tgl;                   // src 域：传送请求（翻转）
    reg  [1:0]  ack_sync;              // src 域：ack 两级同步
    reg  [1:0]  tgl_sync;              // dst 域：tgl 两级同步
    reg         ack;                   // dst 域：回执（= 已采样的 tgl）

    wire        ack_s = ack_sync[1];
    wire        tgl_d = tgl_sync[1];

    // ================= src 域 =================
    always @(posedge src_clk or posedge src_rst_p) begin
        if (src_rst_p) begin
            hold_room <= 16'd16384;      // 上电按"B 完全空"起步（与 credit_tx 一致）
            hold_seq  <= 8'd0;
            tgl       <= 1'b0;
            ack_sync  <= 2'b00;
            ovf_drops <= 16'd0;
        end else begin
            ack_sync <= {ack_sync[0], ack};
            if (src_update) begin
                if (ack_s != tgl) begin
                    // 上一份还没被 dst 取走：丢弃本次（保守：dst 继续用更旧的 room）
                    ovf_drops <= ovf_drops + 16'd1;
                end else begin
                    hold_room <= src_room;
                    hold_seq  <= src_seq;
                    tgl       <= ~tgl;
                end
            end
        end
    end

    // ================= dst 域 =================
    always @(posedge dst_clk or posedge dst_rst_p) begin
        if (dst_rst_p) begin
            tgl_sync   <= 2'b00;
            ack        <= 1'b0;
            dst_update <= 1'b0;
            dst_room   <= 16'd16384;
            dst_seq    <= 8'd0;
            dup_drops  <= 16'd0;
        end else begin
            tgl_sync   <= {tgl_sync[0], tgl};
            dst_update <= 1'b0;
            if (tgl_d != ack) begin
                if (hold_seq == dst_seq) begin
                    dup_drops <= dup_drops + 16'd1;   // 旧包：只回 ack
                end else begin
                    dst_room   <= hold_room;
                    dst_seq    <= hold_seq;
                    dst_update <= 1'b1;
                end
                ack <= tgl_d;
            end
        end
    end
endmodule
