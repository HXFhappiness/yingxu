// =============================================================================
// yx_a_audio_tx.v — P8-a：A 板 48 kHz 立体声 → UDP 5003 打包发送
//
// 数据源：design_top_wrapper 的 A_valid/A_left/A_right（73.33 MHz 域，
//         PSG 与 WAV 的混音结果，每 20.83 µs 一个样本脉冲）。
//
// 包格式（固定 100 B，便于 B 侧无歧义解析）：
//   payload[0..3]  = 'Y','X','X'?, 见下（实际 'Y','X','A',seq）
//   payload[4..99] = 16 个样本 × 6 B（L 3 B 小端 + R 3 B 小端）
//
//   与 yx_a_ctrl_tx 的 "YXPC" 魔数风格一致：'Y','X','A',seq[7:0]。
//   seq 每包 +1，用于 B 侧检测丢包/乱序（**不重传**——实时音频用补样本）。
//
// 节拍与背压（任务书 §3.2）：
//   · audio_valid 是 48 kHz 单拍脉冲，先在 73.33M 域攒满 16 个样本再发一包；
//   · 攒不满时**不用超时强制发**（避免半包），就在 FIFO 里等；
//   · FIFO 超过 64 样本仍未发出（≈1.3 ms）→ 丢最老的样本并计 drop_cnt，
//     **绝不反压视频通路**（本模块没有 ready 输出给上游）。
//
// 跨时钟：样本在 73.33M 域写入，UDP 核跑 125M，中间用 yx_a_afifo（48 bit）。
//   注意 FIFO 里存的是"样本"，不是打包好的字节——打包在 125M 侧按需取。
// =============================================================================
module yx_a_audio_tx #(
    parameter [47:0] DST_MAC  = 48'h00_0a_35_02_00_01,   // 板 B
    parameter [31:0] DST_IP   = 32'hc0_a8_00_64,
    parameter [15:0] DST_PORT = 16'd5003,
    parameter [47:0] SRC_MAC  = 48'h00_0a_35_01_fe_c0,   // 板 A
    parameter [31:0] SRC_IP   = 32'hc0_a8_00_02,
    parameter [15:0] SRC_PORT = 16'd5003,
    // 厂商核 tx_done 之后还有 64 拍 TX_DELAY 才回 IDLE，必须等过这段时间
    parameter integer TX_GAP  = 72,
    // 一个包装多少样本（固定 16 → 负载 96 B + 包头 4 B = 100 B）
    parameter integer SMP_PER_PKT = 16,
    // 样本 FIFO 深度（必须是 2 的幂）；超过 SOFT_MAX 就丢最老
    parameter integer AW      = 6,                       // 64 样本
    parameter integer SOFT_MAX = 56
)(
    // ---- 音频域（73.33 MHz）----
    input  wire        clk_aud,
    input  wire        rst_aud,
    input  wire        audio_valid,
    input  wire [23:0] audio_l,
    input  wire [23:0] audio_r,

    // ---- 以太网域（125 MHz）----
    input  wire        clk125,
    input  wire        rst125,
    input  wire        enable,          // 0 = 不发（构建/负对照用）
    input  wire        hold_off,        // 1 = 线路被别的流占用，本拍不得起包

    // ---- 厂商 UDP 发送核（整包由 top 与视频/控制 GMII mux）----
    output wire        gmii_tx_clk,
    output wire [7:0]  gmii_txd,
    output wire        gmii_txen,
    output wire        tx_busy,         // 1 = 本模块正在占用 GMII

    // ---- 观测 ----
    output reg  [15:0] pkt_cnt,         // 已发音频包数
    output reg  [7:0]  seq_out,         // 最后一包的 seq
    output reg  [15:0] drop_cnt         // 因 FIFO 将满而丢弃的样本数
);

    // ---------------------------------------------------------------------
    // 1) 73.33M 域：样本入 FIFO（48 bit = {R, L}）
    //    溢出策略：FIFO 将满（occupancy > SOFT_MAX）时丢**最老**的样本，
    //    即先弹出一个再写入。这样保留最近的声音，且绝不阻塞上游。
    // ---------------------------------------------------------------------
    wire        wr_full;
    wire [AW:0] wr_occ;
    wire        rd_empty;
    wire [47:0] rd_data;
    wire        rd_valid;

    reg         fifo_wr;        // 本拍真要写
    reg         drop_one;       // 本拍要先丢一个再写
    reg  [47:0] wr_payload;

    // 当前占用（上一拍的值）
    wire [AW:0] occ_now = wr_occ;

    always @(*) begin
        fifo_wr   = 1'b0;
        drop_one  = 1'b0;
        wr_payload = {audio_r, audio_l};
        if (audio_valid && enable) begin
            if (occ_now > SOFT_MAX[AW:0]) begin
                // 太满：丢最老的一个（弹出），再写入新样本
                drop_one = 1'b1;
                fifo_wr  = 1'b1;
            end else if (!wr_full) begin
                fifo_wr  = 1'b1;
            end
        end
    end

    wire [47:0] rd_data_w;
    wire        rd_valid_w;
    reg         rd_en_r;

    yx_a_afifo #(.WIDTH(48), .AW(AW), .BRAM(0)) u_smp_fifo (
        .wr_rst  (rst_aud),
        .wr_clk  (clk_aud),
        .wr_en   (fifo_wr),
        .wr_data (wr_payload),
        .wr_full (wr_full),
        .wr_occ  (wr_occ),
        .rd_rst  (rst125),
        .rd_clk  (clk125),
        .rd_en   (rd_en_r),
        .rd_data (rd_data_w),
        .rd_valid(rd_valid_w),
        .rd_empty(rd_empty)
    );

    always @(posedge clk_aud) begin
        if (rst_aud) begin
            drop_cnt <= 16'd0;
        end else if (drop_one) begin
            drop_cnt <= drop_cnt + 16'd1;
        end
    end

    // ---------------------------------------------------------------------
    // 2) 125M 域：攒 16 个样本 → 发 100 B 包
    // ---------------------------------------------------------------------
    localparam [2:0] A_IDLE  = 3'd0,   // 等攒满一包
                     A_START = 3'd2,   // 拉起 tx_en_pulse
                     A_FEED  = 3'd3,   // 按 payload_req 喂字节
                     A_GAP   = 3'd4;   // tx_done 后等核回 IDLE

    reg  [2:0]  st;
    reg  [4:0]  fill;           // 已取到本包缓冲的样本数
    reg  [47:0] pkt_buf [0:15]; // 16 样本缓冲
    reg  [7:0]  pay_idx;        // 当前输出字节序号 0..99
    reg  [7:0]  cur_seq;

    reg  [7:0]  pay_byte;
    reg         tx_en_pulse;
    wire        tx_done;
    wire        payload_req;
    reg  [15:0] gap_cnt;

    localparam [15:0] PKT_LEN = 16'd100;

    // 成包负载字节：0..3 是包头，4..99 是 16×6 B
    //   byte b (>=4): idx = b-4; smp = idx/6; off = idx%6; 0..2 = L 小端, 3..5 = R 小端
    integer bi;
    reg [7:0] bidx;
    always @(*) begin
        bi    = 0;
        bidx  = 8'd0;
        pay_byte = 8'h00;
        if (pay_idx < 8'd4) begin
            case (pay_idx)
            8'd0: pay_byte = 8'h59;              // 'Y'
            8'd1: pay_byte = 8'h58;              // 'X'
            8'd2: pay_byte = 8'h41;              // 'A'
            default: pay_byte = cur_seq;         // seq
            endcase
        end else begin
            bi   = (pay_idx - 8'd4) / 6;
            bidx = (pay_idx - 8'd4) % 6;
            case (bidx)
            8'd0: pay_byte = pkt_buf[bi][7:0];      // L[7:0]
            8'd1: pay_byte = pkt_buf[bi][15:8];     // L[15:8]
            8'd2: pay_byte = pkt_buf[bi][23:16];    // L[23:16]
            8'd3: pay_byte = pkt_buf[bi][31:24];    // R[7:0]
            8'd4: pay_byte = pkt_buf[bi][39:32];    // R[15:8]
            default: pay_byte = pkt_buf[bi][47:40]; // R[23:16]
            endcase
        end
    end

    // 读 FIFO：只在攒包阶段取
    always @(*) begin
        rd_en_r = 1'b0;
        if (st == A_IDLE && !rd_empty && fill < SMP_PER_PKT[4:0]) begin
            rd_en_r = 1'b1;
        end
    end

    always @(posedge clk125) begin
        if (rst125) begin
            st         <= A_IDLE;
            fill       <= 5'd0;
            pay_idx    <= 8'd0;
            cur_seq    <= 8'd0;
            tx_en_pulse<= 1'b0;
            gap_cnt    <= 16'd0;
            pkt_cnt    <= 16'd0;
            seq_out    <= 8'd0;
        end else begin
            tx_en_pulse <= 1'b0;

            // 攒包：rd_valid 与 rd_data 同拍有效
            if (rd_en_r && rd_valid_w) begin
                pkt_buf[fill[3:0]] <= rd_data_w;
                fill <= fill + 5'd1;
            end

            case (st)
            A_IDLE: begin
                // 三路仲裁（P8-d）：只有线路空闲时才起包，且必须攒满一包
                if (fill >= SMP_PER_PKT[4:0] && !hold_off) begin
                    st         <= A_START;
                    tx_en_pulse<= 1'b1;
                    pay_idx    <= 8'd0;
                end
            end

            A_START: begin
                st <= A_FEED;
            end

            A_FEED: begin
                if (payload_req) begin
                    if (pay_idx == (PKT_LEN[7:0] - 8'd1)) begin
                        pay_idx <= 8'd0;
                    end else begin
                        pay_idx <= pay_idx + 8'd1;
                    end
                end
                if (tx_done) begin
                    st       <= A_GAP;
                    gap_cnt  <= 16'd0;
                    fill     <= 5'd0;          // 本包已消费完，重新攒
                    pkt_cnt  <= pkt_cnt + 16'd1;
                    seq_out  <= cur_seq;
                    cur_seq  <= cur_seq + 8'd1;
                end
            end

            A_GAP: begin
                if (gap_cnt >= TX_GAP[15:0]) begin
                    st <= A_IDLE;
                end else begin
                    gap_cnt <= gap_cnt + 16'd1;
                end
            end

            default: st <= A_IDLE;
            endcase
        end
    end

    assign tx_busy = (st != A_IDLE) || tx_en_pulse;

    eth_udp_tx_gmii u_tx (
        .clk125m        (clk125),
        .reset_p        (rst125),
        .tx_en_pulse    (tx_en_pulse),
        .tx_done        (tx_done),
        .dst_mac        (DST_MAC),
        .src_mac        (SRC_MAC),
        .dst_ip         (DST_IP),
        .src_ip         (SRC_IP),
        .dst_port       (DST_PORT),
        .src_port       (SRC_PORT),
        .data_length    (PKT_LEN),
        .payload_req_o  (payload_req),
        .payload_dat_i  (pay_byte),
        .gmii_tx_clk    (gmii_tx_clk),
        .gmii_txen      (gmii_txen),
        .gmii_txd       (gmii_txd)
    );

endmodule