// =============================================================================
// yx_b_audio_rx.v — P8-b：B 板 UDP 5003 音频接收 → 73.33M 域 (valid,L,R)
//
// 结构与 yx_b_ctrl_rx 同构：独立例化一个厂商 eth_udp_rx_gmii，只按 local_port
// (5003) 过滤；视频 5000 / 控制 5002 的实例完全不动。
//
// 包格式（与 yx_a_audio_tx 对应，固定 100 B）：
//   [0]='Y' [1]='X' [2]='A' [3]=seq[7:0]
//   [4..99] = 16 个样本 × 6 B（L 3B 小端 + R 3B 小端）
//
// 跨时钟：125M 收包 → 样本 FIFO（48 bit）→ 73.33M 消费。
//
// 【漂移管理】任务书 §3.3 —— 本轮最容易做错的地方：
//   A 的 48 kHz 由 A 晶振分频，B 的消费由 B 晶振定，两者有 ppm 级偏差，
//   FIFO 水位会缓慢单向漂移，几分钟后必然溢出或饿死。因此：
//     · 水位 < UNDER_LO (8 样本)  → 重复上一帧样本（**不去静音**，避免咔哒），
//                                  计 underrun_cnt
//     · UNDER_LO ~ OVER_HI        → 正常吐出
//     · 水位 > OVER_HI (240 样本)  → 丢最老样本，计 overrun_cnt
//   seq 跳变（丢包）只计数，不重传——实时音频用补样本。
// =============================================================================
module yx_b_audio_rx #(
    parameter [15:0] LOCAL_PORT  = 16'd5003,
    parameter [15:0] PAY_LEN     = 16'd100,
    parameter integer AW         = 9,        // 512 样本 = 3 KB
    parameter integer UNDER_LO   = 8,        // 欠载阈值（样本）
    parameter integer OVER_HI    = 240       // 过载阈值（样本）
)(
    input  wire        rst_n,               // 低有效
    input  wire        gmii_rx_clk,         // 125M GMII RX 时钟
    input  wire [7:0]  gmii_rxd,
    input  wire        gmii_rxdv,
    input  wire [47:0] local_mac,
    input  wire [31:0] local_ip,

    input  wire        clk_aud,             // 73.33 MHz 消费时钟
    input  wire        rst_aud,             // 高有效（音频域）

    // ---- 输出到 HDMI core（73.33M 域）----
    output reg         audio_valid,
    output reg  [23:0] audio_l,
    output reg  [23:0] audio_r,

    // ---- 观测 ----
    output reg  [15:0] pkt_cnt,
    output reg  [15:0] underrun_cnt,
    output reg  [15:0] overrun_cnt,
    output reg  [15:0] bad_cnt,
    output reg  [7:0]  last_seq,
    output reg  [8:0]  level            // 当前 FIFO 水位（样本）
);

    wire clk125;
    wire pv, op_done, pkt_err;
    wire [7:0]  pdat;
    wire [15:0] rx_len;
    wire        rst_p = ~rst_n;

    eth_udp_rx_gmii u_mac (
        .reset_p            (rst_p),
        .local_mac          (local_mac),
        .local_ip           (local_ip),
        .local_port         (LOCAL_PORT),
        .clk125m_o          (clk125),
        .exter_mac          (),
        .exter_ip           (),
        .exter_port         (),
        .rx_data_length     (rx_len),
        .data_overflow_i    (1'b0),
        .payload_valid_o    (pv),
        .payload_dat_o      (pdat),
        .one_pkt_done       (op_done),
        .pkt_error          (pkt_err),
        .debug_crc_check    (),
        .gmii_rx_clk        (gmii_rx_clk),
        .gmii_rxdv          (gmii_rxdv),
        .gmii_rxd           (gmii_rxd)
    );

    // ---------------------------------------------------------------------
    // 125M 域：解包 100 B → 16 个样本，逐个写入样本 FIFO
    // ---------------------------------------------------------------------
    reg [6:0]  bidx;            // 0..99
    reg        pv_d;
    reg [7:0]  b0, b1, b2, b3;
    reg [2:0]  sbyte;           // 包内第几个字节（0..5）
    reg [39:0] sacc;            // 拼样本低 5 字节
    reg        wr_en_pulse;     // 一个样本就绪
    reg [47:0] wr_sample;
    reg        pkt_ok;          // 本包头合法

    wire       fifo_full;

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            bidx <= 7'd0; pv_d <= 1'b0;
            b0 <= 8'd0; b1 <= 8'd0; b2 <= 8'd0; b3 <= 8'd0;
            sbyte <= 3'd0; sacc <= 40'd0;
            wr_en_pulse <= 1'b0; wr_sample <= 48'd0; pkt_ok <= 1'b0;
            pkt_cnt <= 16'd0; bad_cnt <= 16'd0; last_seq <= 8'd0;
        end else begin
            pv_d <= pv;
            wr_en_pulse <= 1'b0;

            if (pv && !pv_d) begin
                bidx <= 7'd1;
                b0   <= pdat;
                pkt_ok <= 1'b1;             // 先假定合法，整包判定时再采信
                sbyte  <= 3'd0;
                sacc   <= 40'd0;
            end else if (pv) begin
                bidx <= bidx + 7'd1;
                case (bidx)
                    7'd1: b1 <= pdat;
                    7'd2: b2 <= pdat;
                    7'd3: b3 <= pdat;
                    default: begin
                        // 包头 4 B 之后：每 6 B 一个样本（L 3B 小端 + R 3B 小端）
                        if (bidx >= 7'd4 && bidx < 7'd100) begin
                            case (sbyte)
                            3'd0: begin sacc[7:0]   <= pdat; sbyte <= 3'd1; end
                            3'd1: begin sacc[15:8]  <= pdat; sbyte <= 3'd2; end
                            3'd2: begin sacc[23:16] <= pdat; sbyte <= 3'd3; end
                            3'd3: begin sacc[31:24] <= pdat; sbyte <= 3'd4; end
                            3'd4: begin sacc[39:32] <= pdat; sbyte <= 3'd5; end
                            default: begin
                                // 第 6 字节：补 R 高字节，一个样本完成
                                if (pkt_ok) begin
                                    wr_sample   <= {pdat, sacc[39:0]};
                                    wr_en_pulse <= 1'b1;
                                end
                                sbyte <= 3'd0;
                            end
                            endcase
                        end
                    end
                endcase
            end

            // ---- 整包判定（厂商核已完成 MAC/IP/端口过滤与 CRC）----
            if (op_done) begin
                if (!pkt_err && (rx_len == PAY_LEN) &&
                    (b0 == 8'h59) && (b1 == 8'h58) && (b2 == 8'h41)) begin
                    pkt_cnt  <= pkt_cnt + 16'd1;
                    last_seq <= b3;
                end else begin
                    bad_cnt <= bad_cnt + 16'd1;
                end
                pkt_ok <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------------
    // 样本 FIFO：125M 写 → 73.33M 读
    // ---------------------------------------------------------------------
    reg         rd_en;
    wire [47:0] rd_data;
    wire        rd_valid;
    wire        rd_empty;
    wire [AW:0] wr_occ;

    yx_a_afifo #(.WIDTH(48), .AW(AW), .BRAM(0)) u_fifo (
        .wr_rst  (rst_p),
        .wr_clk  (clk125),
        .wr_en   (wr_en_pulse && !fifo_full),
        .wr_data (wr_sample),
        .wr_full (fifo_full),
        .wr_occ  (wr_occ),
        .rd_rst  (rst_aud),
        .rd_clk  (clk_aud),
        .rd_en   (rd_en),
        .rd_data (rd_data),
        .rd_valid(rd_valid),
        .rd_empty(rd_empty)
    );

    // ---------------------------------------------------------------------
    // 73.33M 域：按 48 kHz 节拍吐出 + 水位管理
    //   消费节拍：每 1526 拍（73.33M/48k）一个样本
    // ---------------------------------------------------------------------
    // 73_333_333 / 48_000 = 1527.78 → 取 1528（略慢于生产，让水位缓慢上升而非抽干）
    localparam integer TICK = 1528;

    reg [10:0] tick_cnt;
    reg [47:0] hold_smp;        // 上一帧样本（欠载时重复用）
    reg        have_smp;
    reg        discarding;   // 正在丢弃（过载回收）

    always @(posedge clk_aud) begin
        if (rst_aud) begin
            tick_cnt   <= 11'd0;
            rd_en      <= 1'b0;
            audio_valid<= 1'b0;
            audio_l    <= 24'd0;
            audio_r    <= 24'd0;
            hold_smp   <= 48'd0;
            have_smp   <= 1'b0;
            discarding <= 1'b0;
            underrun_cnt <= 16'd0;
            overrun_cnt  <= 16'd0;
            level      <= 9'd0;
        end else begin
            audio_valid <= 1'b0;
            rd_en       <= 1'b0;
            level       <= wr_occ[AW:0];

            if (tick_cnt >= TICK[10:0] - 11'd1) tick_cnt <= 11'd0;
            else                                 tick_cnt <= tick_cnt + 11'd1;

            // ---- 只在 48 kHz 节拍上做一次决策（过载回收也必须限速，
            //      否则"每拍丢一个"会把 FIFO 抽干，消费速率远超 48 kHz）----
            if (tick_cnt == TICK[10:0] - 11'd1) begin
                if (wr_occ[AW:0] > OVER_HI[AW:0] && !rd_empty) begin
                    // 过载：这一拍丢最老的一个（计一次），不当新样本用
                    rd_en      <= 1'b1;
                    discarding <= 1'b1;
                end else if (!rd_empty) begin
                    // 有样本就取。wr_occ 是跨域同步值、有滞后，
                    // 用它判"够不够"会把能取的情况误判成欠载。
                    discarding <= 1'b0;
                    rd_en <= 1'b1;
                end else if (have_smp) begin
                    // 欠载：重复上一帧，不去静音（避免咔哒）
                    audio_valid  <= 1'b1;
                    audio_l      <= hold_smp[23:0];
                    audio_r      <= hold_smp[47:24];
                    underrun_cnt <= underrun_cnt + 16'd1;
                end else begin
                    // 开机尚未收到任何样本：静音，不计欠载
                    audio_valid  <= 1'b1;
                    audio_l      <= 24'd0;
                    audio_r      <= 24'd0;
                end
            end else begin
                discarding <= discarding;   // 非节拍拍保持
            end

            // ---- FIFO 读出：rd_en 后一拍 rd_valid/rd_data 同拍有效 ----
            if (rd_valid) begin
                if (discarding) begin
                    overrun_cnt <= overrun_cnt + 16'd1;   // 这次读是为了丢弃
                end else begin
                    hold_smp    <= rd_data;
                    have_smp    <= 1'b1;
                    audio_valid <= 1'b1;
                    audio_l     <= rd_data[23:0];
                    audio_r     <= rd_data[47:24];
                end
            end
        end
    end

endmodule