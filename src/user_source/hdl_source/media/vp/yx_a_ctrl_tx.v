// yx_a_ctrl_tx.v — A 板：暂停/恢复控制包发送（P7-g2b，UDP 5002）
//
// ============================ 协议 ============================
// 目的端口 5002（视频 5000 / credit 5001 不变）。24 B payload（厂商 RX 对
// <18B 载荷会在 RX_DATA→RX_DRP_DATA 分支空转 64K 拍，故取 24 B）：
//
//   [0..3] magic "YXPC" (59 58 50 43)
//   [4]    ver   = 1
//   [5]    type  = 1 PAUSE / 2 RESUME / 3 HEARTBEAT
//   [6]    seq   （8 位回绕，每包 +1）
//   [7]    rsvd  = 0
//   [8..23]      0
//
// 发送时机：
//   · paused 上升沿 → 立即发 PAUSE；
//   · 保持 paused 期间每 REPEAT_CYC（默认 10 ms @125M）重发 PAUSE；
//   · paused 下降沿 → 发一次 RESUME（A 同时恢复数据）。
//   · 只在**数据发送器空闲**的间隙发：先置 armed（寄存器），等 data_busy
//     连续 4 拍为 0 才置 tx_en_pulse。armed 在 tx_en_pulse 之前至少 1 拍
//     已为 1，故 ctrl_busy 先于起包有效，数据侧不会同拍起包。
//   · 厂商核 tx_done 在 TX_CRC 末尾给出，之后还有 64 拍 TX_DELAY 才回 IDLE；
//     故 tx_done 后再等 CTL_GAP 拍才允许下一包（否则 tx_en_pulse 被吞）。
//
// 与数据通路的仲裁在 yx_a_vq_top 做整包 mux：
//   gmii_txen = ctrl_txen | data_txen;  gmii_txd = ctrl_txen ? ctrl_txd : data_txd
//   两个核各自独立，互斥由 ctrl_busy（接 sender）保证。
module yx_a_ctrl_tx #(
    parameter [47:0] DST_MAC  = 48'h00_0a_35_02_00_01,   // 板 B
    parameter [31:0] DST_IP   = 32'hc0_a8_00_64,
    parameter [15:0] DST_PORT = 16'd5002,
    parameter [47:0] SRC_MAC  = 48'h00_0a_35_01_fe_c0,   // 板 A
    parameter [31:0] SRC_IP   = 32'hc0_a8_00_02,
    parameter [15:0] SRC_PORT = 16'd5002,
    parameter integer REPEAT_CYC = 1_250_000,            // 10 ms @125 MHz
    parameter integer CTL_GAP    = 72,                   // > 厂商 64 拍 TX_DELAY
    // 起包前要求数据侧连续 quiet 的拍数。必须大于"分片之间的正常间隙"
    // （credit 模式 S_IDLE 只有 1~2 拍），这样 PAUSE 一定在 A 真正停发之后
    // 才上线路——否则 B 会在 PAUSE 之后又收到数据，把 hold 清掉。
    parameter integer ARM_QUIET  = 512,                  // PAUSE：排空后静默拍数
    parameter integer ARM_QUIET_R= 64                    // RESUME：静默拍数
)(
    input  wire        clk125,
    input  wire        rst_p,           // 高有效（与 eth_udp_tx_gmii 一致）

    input  wire        paused,          // 已同步到 125M 的用户暂停状态
    input  wire        enable,          // 0 = 不发控制包（+NO_CTRL 负对照）
    input  wire        data_busy,       // 数据发送器非空（含包间隔）
    input  wire        buf_empty,       // 分片 FIFO 已排空

    // ---- 控制核 GMII（由 top 与数据 GMII 整包 mux）----
    output wire        gmii_tx_clk,
    output wire [7:0]  gmii_txd,
    output wire        gmii_txen,
    output wire        ctrl_busy,       // 接 sender：1 = 控制包占用 GMII

    // ---- 观测 ----
    output reg  [15:0] ctrl_pkt_cnt,    // 已发控制包数
    output reg  [7:0]  ctrl_seq,        // 最后一包的 seq
    output reg  [15:0] pause_tx_cnt,    // PAUSE 包数（含重发）
    output reg  [15:0] resume_tx_cnt    // RESUME 包数
);
    localparam [1:0] T_PAUSE  = 2'd1,
                     T_RESUME = 2'd2,
                     T_HB     = 2'd3;

    localparam [2:0] C_IDLE  = 3'd0,   // 等 pending
                     C_ARM   = 3'd1,   // armed=1，等数据空闲
                     C_START = 3'd2,   // tx_en_pulse 当拍
                     C_FEED  = 3'd3,   // 按 payload_req 喂 24 B
                     C_GAP   = 3'd4;   // tx_done 后等核回 IDLE

    // ---- 暂停边沿（paused 已由 top 同步到 125M）----
    reg paused_d;
    always @(posedge clk125 or posedge rst_p)
        if (rst_p) paused_d <= 1'b0;
        else       paused_d <= paused;

    wire pause_rise =  paused & ~paused_d;
    wire pause_fall = ~paused &  paused_d;

    reg [2:0]  st;
    reg        armed;
    reg        tx_en_pulse;
    reg [1:0]  pkt_type;
    reg [1:0]  pending;                 // 0=无 1=PAUSE 2=RESUME
    reg [15:0] data_idle_cnt;           // PAUSE 用：排空 + 静默
    reg [15:0] resume_idle_cnt;         // RESUME 用：只要线上静默
    reg [7:0]  gap_cnt;
    reg [23:0] rep_cnt;
    reg [7:0]  pkt_seq;
    reg [5:0]  pay_idx;
    reg [1:0]  send_type;
    reg [7:0]  send_seq;
    wire       tx_done;
    wire       payload_req;

    // ---- payload 字节（只有 5/6 两个字节随包变化）----
    reg [7:0] pay_byte;
    always @(*) begin
        case (pay_idx[4:0])
            5'd0:    pay_byte = 8'h59;              // 'Y'
            5'd1:    pay_byte = 8'h58;              // 'X'
            5'd2:    pay_byte = 8'h50;              // 'P'
            5'd3:    pay_byte = 8'h43;              // 'C'
            5'd4:    pay_byte = 8'h01;              // ver
            5'd5:    pay_byte = {6'b0, send_type};
            5'd6:    pay_byte = send_seq;
            default: pay_byte = 8'h00;
        endcase
    end

    // ---- 数据空闲计数 ----
    //   PAUSE：必须等"线上静默 AND 分片 FIFO 排空"持续 ARM_QUIET 拍。
    //     否则 PAUSE 会插在整片与残余片之间 → 后续数据把 B 的 hold 清掉。
    //   RESUME：只要线上静默 ARM_QUIET_R 拍即可（数据本身已能解除 hold）。
    wire data_quiet  = ~data_busy;
    // ★ 暂停期间 sender 有意**不** flush 残余分片（P7-g2b：暂停不跳 PS_DONE），
    //   所以 frag FIFO 会长期留几字节，"排空"永远不成立。正确判据是
    //   "线上静默 且（FIFO 已空 或 已处于暂停）"——暂停时残余不会发出去，
    //   静默持续 ARM_QUIET 拍即可认为 A 已停发。
    wire drain_quiet = data_quiet & (buf_empty | paused);
    always @(posedge clk125 or posedge rst_p)
        if (rst_p)                                     data_idle_cnt <= 16'd0;
        else if (!drain_quiet)                         data_idle_cnt <= 16'd0;
        else if (data_idle_cnt < ARM_QUIET[15:0])      data_idle_cnt <= data_idle_cnt + 16'd1;
    always @(posedge clk125 or posedge rst_p)
        if (rst_p)                                     resume_idle_cnt <= 16'd0;
        else if (!data_quiet)                          resume_idle_cnt <= 16'd0;
        else if (resume_idle_cnt < ARM_QUIET_R[15:0])  resume_idle_cnt <= resume_idle_cnt + 16'd1;

    // ---- pending：暂停边沿 + 10 ms 重发 ----
    // ★ pending 只在**真正起包**（tx_en_pulse）时清；C_ARM 因数据忙让路时
    //   保留 pending，下一拍重试。否则暂停瞬间正好有 1472B 分片在发，PAUSE
    //   会被丢到 10 ms 后的重发才补上（2 ms 的暂停里一包都发不出——实测）。
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            pending <= 2'd0;
            rep_cnt <= 24'd0;
        end else if (!enable) begin
            pending <= 2'd0;
            rep_cnt <= 24'd0;
        end else if (tx_en_pulse) begin
            pending <= 2'd0;                // 已发出
            rep_cnt <= 24'd0;
        end else if (pause_rise) begin
            pending <= 2'd1;
            rep_cnt <= 24'd0;
        end else if (pause_fall) begin
            pending <= 2'd2;
            rep_cnt <= 24'd0;
        end else if (paused) begin
            if (rep_cnt >= REPEAT_CYC[23:0]) begin
                pending <= 2'd1;            // 重发 PAUSE
                rep_cnt <= 24'd0;
            end else
                rep_cnt <= rep_cnt + 24'd1;
        end else if (pending == 2'd1) begin
            pending <= 2'd0;                // 暂停已解除、PAUSE 还没发出：丢弃
        end
    end

    // ---- 主 FSM ----
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            st            <= C_IDLE;
            armed         <= 1'b0;
            tx_en_pulse   <= 1'b0;
            pkt_type      <= 2'd0;
            send_type     <= 2'd0;
            send_seq      <= 8'd0;
            pkt_seq       <= 8'd0;
            pay_idx       <= 6'd0;
            gap_cnt       <= 8'd0;
            ctrl_pkt_cnt  <= 16'd0;
            ctrl_seq      <= 8'd0;
            pause_tx_cnt  <= 16'd0;
            resume_tx_cnt <= 16'd0;
        end else begin
            tx_en_pulse <= 1'b0;

            case (st)
            C_IDLE: begin
                armed <= 1'b0;
                if (pending != 2'd0) begin
                    armed    <= 1'b1;
                    pkt_type <= pending;    // pending 由起包（tx_en_pulse）清
                    st       <= C_ARM;
                end
            end
            C_ARM: begin
                if (!data_quiet) begin
                    st    <= C_IDLE;        // 数据又忙：让路，pending 保留 → 下一拍重试
                    armed <= 1'b0;
                end else if ((pkt_type == 2'd2) ? (resume_idle_cnt >= ARM_QUIET_R[15:0])
                                                : (data_idle_cnt  >= ARM_QUIET[15:0])) begin
                    send_type   <= pkt_type;
                    send_seq    <= pkt_seq;
                    tx_en_pulse <= 1'b1;
                    armed       <= 1'b1;
                    st          <= C_START;
                end
            end
            C_START: begin
                armed   <= 1'b1;
                pay_idx <= 6'd0;
                st      <= C_FEED;
            end
            C_FEED: begin
                armed <= 1'b1;
                if (payload_req && (pay_idx != 6'd24))
                    pay_idx <= pay_idx + 6'd1;
                if (tx_done) begin
                    gap_cnt <= 8'd0;
                    st      <= C_GAP;
                end
            end
            C_GAP: begin
                armed <= 1'b1;              // 包已发完，核还在 TX_DELAY
                if (gap_cnt >= CTL_GAP[7:0]) begin
                    armed <= 1'b0;
                    st    <= C_IDLE;
                end else
                    gap_cnt <= gap_cnt + 8'd1;
            end
            default: st <= C_IDLE;
            endcase

            // ---- 统计 + seq ----
            if (tx_en_pulse) begin
                ctrl_pkt_cnt <= ctrl_pkt_cnt + 16'd1;
                ctrl_seq     <= send_seq;
                pkt_seq      <= pkt_seq + 8'd1;
                // rep_cnt 的复位在 pending 块里做（单驱动；TD 的 HDL-8007 会查多驱动）
                if (send_type == T_PAUSE)  pause_tx_cnt  <= pause_tx_cnt + 16'd1;
                if (send_type == T_RESUME) resume_tx_cnt <= resume_tx_cnt + 16'd1;
            end
        end
    end

    // 控制包占用 GMII：armed（含起包前一拍）/ 发完后的 CTL_GAP
    assign ctrl_busy = armed | tx_en_pulse | (st != C_IDLE);

    // =========================================================================
    // 厂商发送核
    // =========================================================================
    wire [15:0] pkt_len = 16'd24;

    eth_udp_tx_gmii u_tx (
        .clk125m        (clk125),
        .reset_p        (rst_p),
        .tx_en_pulse    (tx_en_pulse),
        .tx_done        (tx_done),
        .dst_mac        (DST_MAC),
        .src_mac        (SRC_MAC),
        .dst_ip         (DST_IP),
        .src_ip         (SRC_IP),
        .dst_port       (DST_PORT),
        .src_port       (SRC_PORT),
        .data_length    (pkt_len),
        .payload_req_o  (payload_req),
        .payload_dat_i  (pay_byte),
        .gmii_tx_clk    (gmii_tx_clk),
        .gmii_txen      (gmii_txen),
        .gmii_txd       (gmii_txd)
    );
endmodule
