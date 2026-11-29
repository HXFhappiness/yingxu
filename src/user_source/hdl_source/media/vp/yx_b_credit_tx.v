// yx_b_credit_tx.v — 板 B：credit 回传通道（P7-b）
//
// ============================ 协议 ============================
// 周期性把 B 侧入口字节 FIFO 的剩余空间（room）以极小 UDP 包回传给板 A：
//   UDP payload 24 B = {8'hA5, 8'h5A, room[15:8], room[7:0], seq[7:0], 19×8'h00}
//     · magic = 16'hA55A（A 侧据此识别 credit 包）
//     · room  = yx_b_eth_rx 字节 FIFO 的剩余字节数（DEPTH − occ，125M RX 域现成）
//     · seq   = credit 包序号（8 位回绕；A 侧检测丢失——credit 丢失只会让 A
//               保守（少发），不会多发，故只计数不重传）
//   ★ payload 取 24 B（≥18 B）：厂商 RX 核对 payload<18B 的包会在
//     RX_DATA→RX_DRP_DATA 分支空转 64K 拍（yx_b_eth_rx.v 头注释），
//     8 字节的 credit 包会把这个坑踩满，故填充到 24 B。
//   发送时机（取先到）：
//     · room < 6,144（低水位，死窗逼近）→ 每 256 拍（2 µs）报一次；
//     · room 自上次上报变化 ≥1,472 B（一个分片）→ 立即报；
//     · 常规周期 256 µs。
//     带宽核算：24+42=66 B / 256 µs = 258 KB/s = GMII 线速的 0.2%；
//     低水位时 66B/2µs = 33 MB/s = 线速 26%（仅死窗期间，且此时 A 已停发，
//     不争抢链路；实测数据流本身只占 ~5%）。
//   目的：A 的 MAC/IP、**UDP 目的端口 5001**（与数据流 5000 区分）。
//
// ============================ 跨时钟域 ============================
// fifo_room 是 **RX 125M 域**（yx_b_eth_rx 的 wr 域）信号；本模块跑在
// **TX 125M 域**（板 B 自己的 PLL，RGMII TXC 必须由 FPGA 输出）。两域同频
// 不同源，多位总线直接采样会撕裂 → 用**两相握手**：
//   RX 域：每 64 拍（512 ns）、且上次传送已被确认（room_ack==room_toggle）时，
//          把 fifo_room 锁进 room_hold 并翻转 room_toggle；
//   TX 域：room_toggle 两级同步，变化即采样 room_hold（此刻它稳定不变）
//          并把 room_ack 翻回去。
// room_hold 在传送期间保持不变 → TX 采样不会撕裂。
// ============================================================
module yx_b_credit_tx #(
    parameter [47:0] DST_MAC  = 48'h00_0a_35_01_fe_c0,   // 板 A MAC（数据流 SRC）
    parameter [31:0] DST_IP   = 32'hc0_a8_00_02,         // 板 A IP
    parameter [15:0] DST_PORT = 16'd5001,                // credit 专用端口
    parameter [47:0] SRC_MAC  = 48'h00_0a_35_02_00_01,   // 板 B MAC（数据流 LOCAL）
    parameter [31:0] SRC_IP   = 32'hc0_a8_00_64,         // 板 B IP
    parameter [15:0] SRC_PORT = 16'd5001,
    // ★ 上报周期：32 µs（4k 拍 @125M）。带宽 66B/32µs = 2.06 MB/s = 线速 1.6%。
    //   P7-b 实测演进：2 ms → A 两次上报间可灌 14 KB（恰好 16 KB FIFO 容量）→ 溢出；
    //   256 µs 配合"credit 模式快速节拍 12.5 MB/s" → 两次上报间最多 3.2 KB，
    //   仍大于 2 KB 余量 → 溢出；32 µs 下 12.5 MB/s × 32 µs = 400 B ≪ 2 KB ✓。
    parameter integer REPORT_CYC   = 4000,               // 32 µs @125M
    // 低水位上报：room < LOW_ROOM 时改每 LOW_CYC 拍上报一次（死窗逼近时加密）
    parameter [15:0]  LOW_ROOM     = 16'd6144,
    parameter integer LOW_CYC      = 256                 // 2 µs @125M
)(
    input  wire        rx_clk125,        // RX 125M 域（fifo_room 所在）
    input  wire        rx_rst_p,
    input  wire [15:0] fifo_room,        // 字节 FIFO 剩余（125M RX 域）
    input  wire        tx_clk125,        // TX 125M 域（板 B 自有 PLL）
    input  wire        tx_rst_p,

    output wire        gmii_tx_clk,
    output wire [7:0]  gmii_txd,
    output wire        gmii_txen,

    output reg  [15:0] cr_sent_cnt,       // 观测：已发 credit 包数
    output reg  [15:0] cr_room_last       // 观测：最后一次上报的 room
);
    // ================= RX 域：room 快照 + 两相握手 =================
    wire        tx_ack_s0;                 // TX 域回执（同步到 RX 域）
    reg [15:0]  room_hold;
    reg         room_toggle;
    reg [5:0]   snap_div;

    always @(posedge rx_clk125 or posedge rx_rst_p) begin
        if (rx_rst_p) begin
            room_hold   <= 16'd16384;
            room_toggle <= 1'b0;
            snap_div    <= 6'd0;
        end else begin
            if (snap_div != 6'd63) snap_div <= snap_div + 6'd1;
            // 上次传送完成（ack 追上 toggle）才允许更新快照并翻转
            if (snap_div == 6'd63 && (tx_ack_s0 == room_toggle)) begin
                room_hold   <= fifo_room;
                room_toggle <= ~room_toggle;
            end
        end
    end

    // ================= TX 域：同步 + 采样 + 触发 + 发送 =================
    reg        toggle_s1, toggle_s2;
    reg        room_ack;
    reg [15:0] cr_room;                    // 最新上报的 room（TX 域视角）
    reg [15:0] cr_room_sent;               // 上次发 credit 时的 room
    reg [7:0]  seq;
    reg [19:0] rep_timer;
    reg        cr_busy;                    // 一次 credit 包发送中
    reg        cr_done_pend;               // 已 tx_done，正在等包间隔
    reg [7:0]  cr_gap;                     // 包间隔计数（≥70 拍）
    reg        cr_pend;                    // 触发挂起（等 TX 空闲）
    reg [4:0]  p_cnt;                      // payload 字节计数（FWFT 喂出）
    reg        tx_en_pulse;
    wire       tx_done;
    wire       payload_req_o;

    always @(posedge tx_clk125 or posedge tx_rst_p) begin
        if (tx_rst_p) begin
            toggle_s1 <= 1'b0; toggle_s2 <= 1'b0;
            room_ack  <= 1'b0;
            cr_room   <= 16'd16384;
            cr_room_sent <= 16'd16384;
            seq       <= 8'd0;
            rep_timer <= 20'd0;
            cr_busy   <= 1'b0;
            cr_done_pend <= 1'b0;
            cr_gap    <= 8'd0;
            cr_pend   <= 1'b0;
            p_cnt     <= 5'd0;
            tx_en_pulse <= 1'b0;
            cr_sent_cnt <= 16'd0;
            cr_room_last <= 16'd16384;
        end else begin
            tx_en_pulse <= 1'b0;

            // ---- 两相握手：toggle 变化 → 采样 room_hold → 回 ack ----
            toggle_s1 <= room_toggle;
            toggle_s2 <= toggle_s1;
            if (toggle_s2 != toggle_s1) begin          // RX 域翻转了
                cr_room  <= room_hold;                 // 此刻 room_hold 稳定
                // ★ 回执必须是**翻转后**的值（= toggle_s1），RX 侧等的是
                //   ack == room_toggle。回 toggle_s2（翻转前的值）会让 RX
                //   永远等不到确认 → 只采样一次（实测：cr_room 恒 16384，
                //   而 B 的 FIFO 已涨到 456 → A 以为 B 空 → 超发 drop=64）。
                room_ack <= toggle_s1;
            end

            // ---- 触发：低水位快报 > room 变化 ≥1472 > 周期，取先到 ----
            rep_timer <= (rep_timer >= REPORT_CYC-1) ? 20'd0 : rep_timer + 20'd1;
            if (!cr_busy && !cr_pend) begin
                if (cr_room < LOW_ROOM && rep_timer[7:0] == 8'd0)     // 低水位：每 256 拍
                    cr_pend <= 1'b1;
                else if (rep_timer == REPORT_CYC-1)                   // 常规周期
                    cr_pend <= 1'b1;
                else if ((cr_room > cr_room_sent && cr_room - cr_room_sent >= 16'd1472) ||
                         (cr_room_sent > cr_room && cr_room_sent - cr_room >= 16'd1472))
                    cr_pend <= 1'b1;                   // room 变化 ≥ 一个分片 → 立即上报
            end

            // ---- 发送（单发，等 tx_done；厂商核接口：脉冲启动 + FWFT 喂数）----
            if (cr_pend && !cr_busy) begin
                cr_pend      <= 1'b0;
                cr_busy      <= 1'b1;
                p_cnt        <= 5'd0;
                seq          <= seq + 8'd1;
                cr_room_sent <= cr_room;
                tx_en_pulse  <= 1'b1;
            end
            // ★ 厂商核只在 curr_state==IDLE 接受 tx_en_pulse（同 P6 数据通路的坑）：
            //   tx_done 在 TX_CRC 就置位，之后还有 64 拍包间隔。若 tx_done 后立刻
            //   清 busy 并发下一包，脉冲会落在间隔里被丢弃 → cr_busy 永远为 1 →
            //   credit 停发 → A 超时（实测：cr_pkts 冻在 38、to=1）。
            //   ⇒ tx_done 后等 70 拍再清 busy。
            if (tx_done) begin
                cr_done_pend <= 1'b1;
                cr_gap       <= 8'd0;
                cr_sent_cnt  <= cr_sent_cnt + 16'd1;
                cr_room_last <= cr_room;
            end else if (cr_done_pend) begin
                cr_gap <= cr_gap + 8'd1;
                if (cr_gap >= 8'd70) begin
                    cr_done_pend <= 1'b0;
                    cr_busy      <= 1'b0;
                end
            end

            // ---- FWFT 喂 payload（24 字节定长）----
            if (payload_req_o) p_cnt <= p_cnt + 5'd1;
        end
    end

    // payload 组合：A5 5A room_hi room_lo seq + 19 字节填充（≥18B 避开厂商核坑）
    wire [7:0] pay0 = (p_cnt == 5'd0) ? 8'hA5   :
                      (p_cnt == 5'd1) ? 8'h5A   :
                      (p_cnt == 5'd2) ? cr_room[15:8] :
                      (p_cnt == 5'd3) ? cr_room[7:0]  :
                      (p_cnt == 5'd4) ? seq           : 8'h00;

    // ================= 厂商 UDP/GMII 发送核 =================
    eth_udp_tx_gmii u_tx (
        .clk125m      (tx_clk125),
        .reset_p      (tx_rst_p),
        .tx_en_pulse  (tx_en_pulse),
        .tx_done      (tx_done),
        .dst_mac      (DST_MAC),
        .src_mac      (SRC_MAC),
        .dst_ip       (DST_IP),
        .src_ip       (SRC_IP),
        .dst_port     (DST_PORT),
        .src_port     (SRC_PORT),
        .data_length  (16'd24),
        .payload_req_o(payload_req_o),
        .payload_dat_i(pay0),
        .gmii_tx_clk  (gmii_tx_clk),
        .gmii_txen    (gmii_txen),
        .gmii_txd     (gmii_txd)
    );

    // ================= RX 域回执同步（两级）=================
    reg [1:0] ack_s;
    always @(posedge rx_clk125 or posedge rx_rst_p) begin
        if (rx_rst_p) ack_s <= 2'b00;
        else          ack_s <= {ack_s[0], room_ack};
    end
    assign tx_ack_s0 = ack_s[1];

endmodule
