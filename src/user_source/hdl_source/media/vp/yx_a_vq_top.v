// yx_a_vq_top.v — A 板 VQ 发送链路聚合（P7-e1）
//
// 结构（全部在同一 125 MHz TX 域收口）：
//
//   SD 引脚 ─ sd_stream_reader(50M) ─┐
//                                    ├─ yx_a_afifo(50M→125M) ─ sender.src_*
//   仿真 mem_*（SRC_MEM=1）──────────┘
//
//   eth_rxc ─ rgmii_to_gmii ─ yx_a_credit_rx ─ yx_a_credit_cdc ─ sender.cr_*
//
//   sender.gmii_tx_* ─ gmii_to_rgmii(ODDR×3) ─ eth_gtxc/txd/txen
//
// 时钟：
//   clk50  = 板载 50 MHz（SD / MDIO / 循环节拍）
//   clk125 = pll_eth_tx_125m（50→125，VCO 1000M/DIV 8，与 B 板同参数）
//   eth_rxc = PHY 的 RGMII RX 时钟（credit 解析域，只作 RX）
//
// ★ 本模块不烧录、不生成 bit；TD 只到 route + STA。
// ★ 默认（SRC_MEM=0）SD 读卡循环：读 START_SECTOR 起 SECTOR_COUNT 个扇区，
//   读完等 GAP_CYC（默认 100 ms @50M，= B 侧 50 ms 看门狗的 2 倍）再重读。
//   GAP_CYC 不能小于 2×B 的 IDLE_TMO_CYC，否则 B 不会把它当新片段。
`timescale 1ns / 1ps

module yx_a_vq_top #(
    // ---- 源 ----
    parameter [27:0] START_SECTOR = 28'd3_000_000,
    // ★ 297,989 B / 512 = 582.01 → 583 扇区（582×512=297,984，差 5 B；
    //   用 582 会截掉文件末尾 5 字节，e2/e3 会抓到）
    parameter [15:0] SECTOR_COUNT = 16'd583,
    parameter integer GAP_CYC     = 5_000_000,      // 100 ms @ 50 MHz
    parameter integer SRC_MEM     = 0,              // 1 = 仿真内存源（不例化 SD）
    // ---- P7-f：目录/播放模式 ----
    // SRC_DIR=1: yx_a_vq_player 读目录（DIR_LBA）并驱动 reader；
    // SRC_DIR=0: P7-e 固定 LBA 循环（旧行为，逐位不变）。
    parameter integer SRC_DIR     = 0,
    parameter [27:0]  DIR_LBA     = 28'd3_000_000,
    // ---- 数据链路身份（与 B 板 LOCAL_MAC/IP/PORT 对应）----
    parameter [47:0] DST_MAC  = 48'h00_0a_35_02_00_01,   // B
    parameter [31:0] DST_IP   = 32'hc0_a8_00_64,         // 192.168.0.100
    parameter [15:0] DST_PORT = 16'd5000,
    parameter [47:0] SRC_MAC  = 48'h00_0a_35_02_00_02,   // A 数据源
    parameter [31:0] SRC_IP   = 32'hc0_a8_00_65,         // 192.168.0.101
    parameter [15:0] SRC_PORT = 16'd5001,
    // ---- credit 接收身份（B 的 yx_b_credit_tx 发往这里）----
    parameter [47:0] CR_LOCAL_MAC  = 48'h00_0a_35_01_fe_c0,
    parameter [31:0] CR_LOCAL_IP   = 32'hc0_a8_00_02,    // 192.168.0.2
    parameter [15:0] CR_LOCAL_PORT = 16'd5001,
    // ---- PHY（A 板与 B 板同为 RTL8211F，PHYAD strap 默认 1）----
    parameter [4:0]  PHY_ADDR       = 5'd1,
    // 100 ms @ 50 MHz；RTL8211F 复位脚要求 ≥10 ms
    parameter integer PHY_INIT_WAIT = 5_000_000,
    // ---- credit（仿真可覆盖；硬件用默认）----
    parameter integer CR_TMO_MS     = 10,
    parameter integer DEGRADED_KBPS = 2000,
    parameter integer CR_PACE_DIV   = 10,
    // 开环帧节流（仅 DEGRADED 用；仿真可缩小以加快用例）
    parameter integer T_KEY_CYC     = 7200000,
    parameter integer T_DELTA_CYC   = 1640000,
    parameter integer PRO_CYC       = 1000000
)(
    input  wire        clk50,
    input  wire        rst_n,

    // ---- SD 卡（SPI 引脚；VQ_SEND 构建里由本模块独占）----
    output wire        sd_mosi,
    output wire        sd_sclk,
    output wire        sd_cs_n,
    input  wire        sd_miso,

    // ---- 仿真源（SRC_MEM=1 时使用；硬件构建恒 0/悬空）----
    input  wire        mem_valid,
    input  wire [7:0]  mem_data,
    output wire        mem_ready,

    // ---- P7-f：去抖后的按键事件（单拍脉冲）与循环开关 ----
    input  wire        key_next,
    input  wire        key_prev,
    input  wire        key_enter,
    input  wire        key_play_pause,
    input  wire        key_back,
    input  wire        sw_loop,
    input  wire        force_degraded,   // debug: mask credit updates -> DEGRADED

    // ---- 目录/播放观测 + 菜单读口 ----
    input  wire [8:0]  menu_addr,
    output wire [7:0]  menu_data,
    output wire        menu_we,
    output wire [8:0]  menu_waddr,
    output wire [7:0]  menu_wdata,
    output wire [3:0]  pl_state,
    output wire [3:0]  pl_sel_idx,
    output wire [3:0]  pl_n_entries,
    output wire        pl_paused,
    output wire [31:0] pl_fed_bytes,
    output wire [27:0] pl_cur_start,
    output wire [15:0] pl_cur_sectors,
    output wire [1:0]  pl_cur_flags,
    output wire [1:0]  pl_err,
    output wire        pl_dir_ready,
    output wire        pl_dir_magic_ok,
    output wire        dbg_rd_start,
    output wire [27:0] dbg_rd_sector,
    output wire [15:0] dbg_rd_count,

    // ---- RGMII RX（credit）----
    input  wire        eth_rxc,
    input  wire [3:0]  eth_rxd,
    input  wire        eth_rxdv,

    // ---- RGMII TX（数据）----
    output wire        eth_gtxc,
    output wire [3:0]  eth_txd,
    output wire        eth_txen,

    // ---- PHY 控制 ----
    output wire        eth_mdc,
    inout  wire        eth_mdio,
    output wire        eth_rst_n,

    // ---- credit 仿真注入（SRC_MEM 测试用；硬件 inj_cr_en=0）----
    input  wire        inj_cr_update,
    input  wire [15:0] inj_cr_room,
    input  wire        inj_cr_en,

    // ---- 观测 ----
    output wire [31:0] tx_byte_cnt,
    output wire [15:0] tx_pkt_cnt,
    output wire [15:0] tx_frame_cnt,
    output wire [1:0]  cr_mode,
    output wire        cr_timeout_seen,
    output wire        phy_cfg_done,
    output wire        phy_cfg_skip,
    output wire [15:0] phy_rxcr_r,

    // ---- P7-g2b：暂停控制通道 ----
    //   ctrl_en=1 正常发 PAUSE/RESUME；TB 的 +NO_CTRL 负对照置 0。
    input  wire        ctrl_en,

    // ---- P8：A 板本地 48 kHz 立体声（来自 design_top_wrapper 的混音结果）----
    //   非 VQ 构建不存在；VQ 构建下由顶层接入，只"复制一份"去发送，
    //   不改变本地 HDMI 的 A_valid/A_left/A_right 驱动。
    input  wire        audio_valid,
    input  wire [23:0] audio_l,
    input  wire [23:0] audio_r,
    input  wire        audio_clk,       // 73.33M 像素域（音频样本的产生时钟）
    output wire [15:0] dbg_ctrl_pkt_cnt,   // 已发控制包（观测）
    output wire [15:0] dbg_ctrl_pause_cnt, // 其中 PAUSE（含 10 ms 重发）

    // ---- 调试：sender 内部 GMII（TB 用；硬件悬空）----
    output wire [7:0]  dbg_gmii_txd,
    output wire        dbg_gmii_txen,
    output wire        dbg_clk125        // ★ P7-e2 A_LOOP：B 侧按 A 的 125M 采 GMII
);

    // =====================================================================
    // 0) 时钟与复位
    // =====================================================================
    wire clk125;
    wire pll_lock;
    // sim 用 tb/bshims/pll_eth_tx_125m.v（125 MHz 直出）；TD 用 al_ip 真 PLL。
    // 真 PLL 的 reset 在 B 板接 1'b0（内部上电复位），这里保持一致。
    pll_eth_tx_125m u_pll (
        .refclk  (clk50),
        .reset   (1'b0),
        .extlock (pll_lock),
        .clk0_out(clk125)
    );

    wire rst50 = ~rst_n;
    wire rst_p = ~rst_n | ~pll_lock;     // 125M 域高有效：板复位或 PLL 未锁

    // =====================================================================
    // 1) 源：SD 读卡循环 / 仿真内存源 → 异步 FIFO
    // =====================================================================
    wire [7:0] src_data;
    wire       src_valid;
    wire       src_ready;          // = !fifo_wr_full（SD 卡的流控）
    wire       snd_src_ready;      // sender 的 src_ready（125M 域消费）
    wire       sd_start;
    wire [27:0] sd_start_sector;
    wire [15:0] sd_sector_count;
    wire       sd_init_done;
    wire       sd_done;

    // P7-f player <-> source/FIFO
    wire       pl_req_start;
    wire [27:0] pl_req_sector;
    wire [15:0] pl_req_count;
    wire       pl_src_ready;
    wire       pl_out_valid;
    wire [7:0] pl_out_data;

    wire       fifo_wr_en;
    wire [7:0] fifo_wr_data;
    wire       fifo_wr_full;
    wire       fifo_rd_en;
    wire [7:0] fifo_rd_data;
    wire       fifo_rd_valid;
    wire       fifo_rd_empty;

    // 写侧：SD 域（50M）。SRC_DIR=0 时与原 P7-e 完全一致；
    // SRC_DIR=1 时由 player 的精确字节流驱动（目录/段/暂停/静默）。
    assign fifo_wr_en   = (SRC_DIR != 0) ? (pl_out_valid && !fifo_wr_full)
                                         : (src_valid && !fifo_wr_full);
    assign fifo_wr_data = (SRC_DIR != 0) ? pl_out_data : src_data;
    assign src_ready    = (SRC_DIR != 0) ? pl_src_ready : !fifo_wr_full;

    // 读侧：125M 域，FWFT —— rd_valid=1 时 rd_data 就是当前字节。
    // ★ R8：rd_en 不再由 sender 的 src_ready 驱动，改由预取缓冲的 in_ready 驱动。
    //   afifo → u_prefetch → sender。sender 从 LUTRAM 组合读，
    //   「BRAM clk2q → sender 组合锥」那条 7.74 ns 的路径被切成两段。
    wire [7:0]  pfd_data;
    wire        pfd_valid;
    wire        pfd_ready;
    wire [5:0]  pfd_level;
    wire [15:0] pfd_ovf;

    assign fifo_rd_en = fifo_rd_valid && pfd_ready;

    yx_a_afifo #(.WIDTH(8), .AW(14), .BRAM(1)) u_afifo (
        .wr_rst (rst50),
        .wr_clk (clk50),
        .wr_en  (fifo_wr_en),
        .wr_data(fifo_wr_data),
        .wr_full(fifo_wr_full),
        .wr_occ (),
        .rd_rst (rst_p),
        .rd_clk (clk125),
        .rd_en  (fifo_rd_en),
        .rd_data(fifo_rd_data),
        .rd_valid(fifo_rd_valid),
        .rd_empty(fifo_rd_empty)
    );

    // ---- R8：LUTRAM 预取缓冲（32×8），把 BRAM 读与 sender 组合锥分开 ----
    //   ★ 必须是分布式 RAM（异步读）。改成同步读会被 TD 推成 BRAM 或加一级
    //     寄存器，两者都会把 3.97 ns 的 clk2q 又带回 sender 那一侧。
    yx_a_prefetch #(.AW(5)) u_prefetch (
        .clk          (clk125),
        .rst_n        (~rst_p),
        .in_data      (fifo_rd_data),
        .in_valid     (fifo_rd_valid),
        .in_ready     (pfd_ready),
        .out_data     (pfd_data),
        .out_valid    (pfd_valid),
        .out_ready    (snd_src_ready),
        .level        (pfd_level),
        .overflow_cnt (pfd_ovf)
    );

    // =====================================================================
    // 1b) P7-f 目录/播放器（SRC_DIR=1）
    // =====================================================================
    generate
    if (SRC_DIR != 0) begin : g_player
        yx_a_vq_player #(
            .DIR_LBA (DIR_LBA),
            .GAP_CYC (GAP_CYC)
        ) u_player (
            .clk            (clk50),
            .rst            (rst50),
            .init_done      (sd_init_done),
            .req_start      (pl_req_start),
            .req_sector     (pl_req_sector),
            .req_count      (pl_req_count),
            .src_valid      (src_valid),
            .src_data       (src_data),
            .src_ready      (pl_src_ready),
            .out_valid      (pl_out_valid),
            .out_data       (pl_out_data),
            .fifo_full      (fifo_wr_full),
            .fifo_empty     (fifo_rd_empty),
            .key_next       (key_next),
            .key_prev       (key_prev),
            .key_enter      (key_enter),
            .key_play_pause (key_play_pause),
            .key_back       (key_back),
            .sw_loop        (sw_loop),
            .state          (pl_state),
            .sel_idx        (pl_sel_idx),
            .n_entries      (pl_n_entries),
            .paused         (pl_paused),
            .fed_bytes      (pl_fed_bytes),
            .cur_start      (pl_cur_start),
            .cur_sectors    (pl_cur_sectors),
            .cur_flags      (pl_cur_flags),
            .err_code       (pl_err),
            .dir_ready      (pl_dir_ready),
            .dir_magic_ok   (pl_dir_magic_ok),
            .menu_addr      (menu_addr),
            .menu_data      (menu_data),
            .dir_we         (menu_we),
            .dir_waddr      (menu_waddr),
            .dir_wdata      (menu_wdata)
        );
        assign dbg_rd_start  = pl_req_start;
        assign dbg_rd_sector = pl_req_sector;
        assign dbg_rd_count  = pl_req_count;
    end else begin : g_player_off
        assign pl_req_start  = 1'b0;
        assign pl_req_sector = 28'd0;
        assign pl_req_count  = 16'd0;
        assign pl_src_ready  = 1'b0;
        assign pl_out_valid  = 1'b0;
        assign pl_out_data   = 8'd0;
        assign pl_state      = 4'd0;
        assign pl_sel_idx    = 4'd0;
        assign pl_n_entries  = 4'd0;
        assign pl_paused     = 1'b0;
        assign pl_fed_bytes  = 32'd0;
        assign pl_cur_start  = 28'd0;
        assign pl_cur_sectors= 16'd0;
        assign pl_cur_flags  = 2'd0;
        assign pl_err        = 2'd0;
        assign pl_dir_ready  = 1'b0;
        assign pl_dir_magic_ok = 1'b0;
        assign menu_data     = 8'd0;
        assign menu_we       = 1'b0;
        assign menu_waddr    = 9'd0;
        assign menu_wdata    = 8'd0;
        assign dbg_rd_start  = 1'b0;
        assign dbg_rd_sector = 28'd0;
        assign dbg_rd_count  = 16'd0;
    end
    endgenerate

    // ---- 源选择 + SD 循环 FSM ----
    generate
    if (SRC_MEM == 0) begin : g_sd
        wire [7:0] sd_data_w;
        wire       sd_valid_w;

        sd_stream_reader #(
            .CLOCK_FREQ (50_000_000)
        ) u_sd (
            .mosi                    (sd_mosi),
            .sclk                    (sd_sclk),
            .cs_n                    (sd_cs_n),
            .miso                    (sd_miso),
            .clk                     (clk50),
            .rst                     (rst50),
            .start                   (sd_start),
            .start_sector            (sd_start_sector),
            .sector_count            (sd_sector_count),
            .stream_data             (sd_data_w),
            .stream_valid            (sd_valid_w),
            .stream_ready            (src_ready),
            .stream_first            (),
            .stream_last             (),
            .stream_byte_offset      (),
            .stream_sector_addr      (),
            .stream_sector_byte_addr (),
            .init_done               (sd_init_done),
            .busy                    (),
            .done                    (sd_done),
            .dbg_spi_clk             (),
            .dbg_spi_div_value       (),
            .dbg_spi_div_counter     (),
            .dbg_ctrl_state          (),
            .dbg_select_num          (),
            .dbg_spi_start           (),
            .dbg_spi_next            (),
            .dbg_spi_done            (),
            .dbg_init_state          (),
            .dbg_init_response       (),
            .dbg_spi_driver_state    (),
            .dbg_spi_driver_count    (),
            .dbg_read_state          (),
            .dbg_read_spi_rec_data   (),
            .dbg_read_addr_done      (),
            .dbg_read_data_done      ()
        );

        assign src_data  = sd_data_w;
        assign src_valid = sd_valid_w;

        // 读卡循环：等 init → 打一拍 start → 等 done → 静默 GAP_CYC → 再来。
        reg [1:0]  sd_st;
        reg [22:0] gap_cnt;
        reg        start_r;

        always @(posedge clk50 or posedge rst50) begin
            if (rst50) begin
                sd_st   <= 2'd0;
                gap_cnt <= 23'd0;
                start_r <= 1'b0;
            end else begin
                case (sd_st)
                2'd0: if (sd_init_done) begin
                          start_r <= 1'b1;
                          sd_st   <= 2'd1;
                      end
                2'd1: begin
                          start_r <= 1'b0;
                          sd_st   <= 2'd2;
                      end
                2'd2: if (sd_done) begin
                          gap_cnt <= 23'd0;
                          sd_st   <= 2'd3;
                      end
                2'd3: if (gap_cnt == GAP_CYC[22:0] - 23'd1) begin
                          gap_cnt <= 23'd0;
                          start_r <= 1'b1;
                          sd_st   <= 2'd1;
                      end else begin
                          gap_cnt <= gap_cnt + 23'd1;
                      end
                default: sd_st <= 2'd0;
                endcase
            end
        end

        assign sd_start        = (SRC_DIR != 0) ? pl_req_start : start_r;
        assign sd_start_sector = (SRC_DIR != 0) ? pl_req_sector : START_SECTOR;
        assign sd_sector_count = (SRC_DIR != 0) ? pl_req_count : SECTOR_COUNT;
    end else begin : g_mem
        // 仿真：TB 直接按 50M 域 valid/ready 喂字节；不例化 SD reader。
        assign sd_mosi     = 1'b0;
        assign sd_sclk     = 1'b0;
        assign sd_cs_n     = 1'b1;
        assign src_data    = mem_data;
        assign src_valid   = mem_valid;
        assign sd_start    = (SRC_DIR != 0) ? pl_req_start : 1'b0;
        assign sd_start_sector = (SRC_DIR != 0) ? pl_req_sector : START_SECTOR;
        assign sd_sector_count = (SRC_DIR != 0) ? pl_req_count : SECTOR_COUNT;
        assign sd_init_done= 1'b1;
        assign sd_done     = 1'b0;
    end
    endgenerate

    assign mem_ready = (SRC_MEM != 0) ? src_ready : 1'b0;

    // =====================================================================
    // 2) 发送器（125M TX 域，credit 驱动）
    // =====================================================================
    wire        gmii_tx_clk;
    wire [7:0]  gmii_txd;               // 整包 mux 后的最终 GMII（→ RGMII TX）
    wire        gmii_txen;

    // ---- P7-g2b：数据 / 控制两核整包仲裁 ----
    //   控制包优先：ctrl_busy（armed|tx_en_pulse|st!=IDLE）接 sender，
    //   sender 在 S_IDLE 见到 ctrl_busy 就让路；ctrl_tx 只在 data_busy
    //   （tx_busy）连续 4 拍为 0 时起包。两核互斥，线上无重叠。
    wire [7:0]  snd_txd;
    wire        snd_txen;
    wire        ctrl_busy_w;            // 控制核占用（→ sender）
    wire        snd_tx_busy_w;          // 数据核非空（→ ctrl_tx）
    wire        snd_buf_empty_w;        // 分片 FIFO 排空（→ ctrl_tx）
    wire        aud_busy_w;             // 音频核占用（→ sender / ctrl_tx）

    // ---- P8：三路整包仲裁（控制 > 音频 > 视频）----
    //   与 P7-g2b 的两路仲裁同构：每路只在"线路空闲"时起包，
    //   一旦起包就独占整包，线上不会重叠。
    //   · 音频让路条件：控制占用或视频占用
    //   · 视频让路条件：控制占用或音频占用（都接到 sender 的 ctrl_busy）
    //   · 控制让路条件：视频非空或音频占用（接到 ctrl_tx 的 data_busy）
    //
    //   R6-B1：控制核与音频核**共用一份** eth_udp_tx_gmii（u_tx_shared）。
    //   两核各自输出 tx_en_pulse / pay_byte，核的 tx_done / payload_req
    //   同时广播给两核（只有正在发的那一路会响应），MAC/IP/端口/长度
    //   由 u_tx_sel 预选。视频 sender 仍走自己独立的 TX 核（本轮不动）。
    assign gmii_txd  = utx_txen ? utx_txd : snd_txd;
    assign gmii_txen = utx_txen | snd_txen;

    wire line_busy_w = ctrl_busy_w | snd_tx_busy_w;   // 音频的让路条件

    // ---- 共用发送核的起包仲裁 ----
    //   两核不会同一拍起包：ctrl_tx 的 C_ARM 只在 data_busy（视频|音频）为 0
    //   时拉 tx_en_pulse；音频只在 line_busy_w（控制|视频）为 0 且攒满时起包。
    //   ctrl_en_pulse 在 C_ARM 里由 tx_en_pulse 单拍给出，若同拍音频也起包
    //   则控制优先（与 P8 的优先级一致），音频这一拍被丢弃、下一拍重试。
    wire [7:0]  utx_txd;                // 共用 TX 核的 GMII 输出（→ 视频 mux）
    wire        utx_txen;
    wire        ctrl_en_pulse;
    wire [7:0]  ctl_pay_byte;
    wire        aud_en_pulse;
    wire [7:0]  aud_pay_byte;
    wire        shared_tx_done;
    wire        shared_pul_req;

    wire sel_ctrl_now = ctrl_en_pulse & ~aud_en_pulse;

    // ★ sel 必须在**起包那一拍**锁存：payload 要 mux 到 tx_done，
    //   而起包后两路 en_pulse 都回 0，若仍用组合 sel 会切到另一路的字节流。
    reg        sel_ctrl_q;
    wire       tx_en_shared = ctrl_en_pulse | aud_en_pulse;

    //   核在 tx_en_pulse 同沿采样 → 端口/长度用**组合值**（当拍就对）；
    //   payload 要 mux 到 tx_done → 用**锁存值**。
    wire [15:0] tx_len_now   = sel_ctrl_now ? 16'd24   : 16'd100;
    wire [15:0] tx_dport_now = sel_ctrl_now ? 16'd5002 : 16'd5003;

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            sel_ctrl_q  <= 1'b0;
        end else if (tx_en_shared) begin
            sel_ctrl_q  <= sel_ctrl_now;
        end
    end

    wire [7:0] tx_pay_shared = sel_ctrl_q ? ctl_pay_byte : aud_pay_byte;

    eth_udp_tx_gmii u_tx_shared (
        .clk125m        (clk125),
        .reset_p        (rst_p),
        .tx_en_pulse    (tx_en_shared),
        .tx_done        (shared_tx_done),
        .dst_mac        (DST_MAC),
        .src_mac        (SRC_MAC),
        .dst_ip         (DST_IP),
        .src_ip         (SRC_IP),
        .dst_port       (tx_dport_now),
        .src_port       (tx_dport_now),
        .data_length    (tx_len_now),
        .payload_req_o  (shared_pul_req),
        .payload_dat_i  (tx_pay_shared),
        .gmii_tx_clk    (gmii_tx_clk),
        .gmii_txen      (utx_txen),
        .gmii_txd       (utx_txd)
    );

    // 用户暂停：clk50（播放器）→ 125M 两级同步
    reg  [1:0] paused_ff;
    always @(posedge clk125 or posedge rst_p)
        if (rst_p) paused_ff <= 2'b00;
        else       paused_ff <= {paused_ff[0], pl_paused};
    wire paused_125 = paused_ff[1];

    yx_a_ctrl_tx #(
        .REPEAT_CYC (1_250_000)
    ) u_ctrl_tx (
        .clk125        (clk125),
        .rst_p         (rst_p),
        .paused        (paused_125),
        .enable        (ctrl_en),
        .data_busy     (snd_tx_busy_w | aud_busy_w),
        .buf_empty     (snd_buf_empty_w),
        .tx_en_pulse   (ctrl_en_pulse),
        .tx_done       (shared_tx_done),
        .payload_req   (shared_pul_req),
        .pay_byte      (ctl_pay_byte),
        .ctrl_busy     (ctrl_busy_w),
        .ctrl_pkt_cnt  (dbg_ctrl_pkt_cnt),
        .ctrl_seq      (),
        .pause_tx_cnt  (dbg_ctrl_pause_cnt),
        .resume_tx_cnt ()
    );

    // ---- P8：音频发送核（UDP 5003）----
    yx_a_audio_tx #(
        .TX_GAP      (72),
        .SMP_PER_PKT (16)
    ) u_audio_tx (
        .clk_aud      (audio_clk),      // 73.33M 音频域
        .rst_aud      (rst_p),
        .audio_valid  (audio_valid),
        .audio_l      (audio_l),
        .audio_r      (audio_r),
        .clk125       (clk125),
        .rst125       (rst_p),
        .enable       (ctrl_en),        // 与控制包同一开关（NO_CTRL 负对照一并生效）
        .hold_off     (line_busy_w),
        .tx_en_pulse  (aud_en_pulse),
        .tx_done      (shared_tx_done),
        .payload_req  (shared_pul_req),
        .pay_byte     (aud_pay_byte),
        .tx_busy      (aud_busy_w),
        .pkt_cnt      (),
        .seq_out      (),
        .drop_cnt     ()
    );

    wire        cr_update_cdc;
    wire [15:0] cr_room_cdc;
    wire        snd_cr_update = inj_cr_en ? inj_cr_update :
                                (force_degraded ? 1'b0 : cr_update_cdc);
    wire [15:0] snd_cr_room   = inj_cr_en ? inj_cr_room   : cr_room_cdc;

    wire [15:0] tx_short_cnt_w;

    yx_a_vq_sender #(
        .DST_MAC  (DST_MAC),
        .DST_IP   (DST_IP),
        .DST_PORT (DST_PORT),
        .SRC_MAC  (SRC_MAC),
        .SRC_IP   (SRC_IP),
        .SRC_PORT (SRC_PORT),
        .USE_CREDIT (1),
        .CR_TMO_MS (CR_TMO_MS),
        .DEGRADED_KBPS (DEGRADED_KBPS),
        .CR_PACE_DIV (CR_PACE_DIV),
        .T_KEY_CYC (T_KEY_CYC),
        .T_DELTA_CYC (T_DELTA_CYC),
        .PRO_CYC (PRO_CYC)
    ) u_sender (
        .clk125         (clk125),
        .rst_p          (rst_p),
        .src_valid      (pfd_valid),     // R8：经 LUTRAM 预取缓冲
        .src_data       (pfd_data),      // R8：LUTRAM 组合读，与 src_valid 同拍
        .src_ready      (snd_src_ready),
        .gmii_tx_clk    (gmii_tx_clk),
        .gmii_txd       (snd_txd),
        .gmii_txen      (snd_txen),
        .src_paused     (paused_125),
        .ctrl_busy      (ctrl_busy_w | aud_busy_w),
        .tx_busy        (snd_tx_busy_w),
        .buf_empty      (snd_buf_empty_w),
        .tx_byte_cnt    (tx_byte_cnt),
        .tx_pkt_cnt     (tx_pkt_cnt),
        .tx_short_cnt   (tx_short_cnt_w),
        .tx_frame_cnt   (tx_frame_cnt),
        .cr_update      (snd_cr_update),
        .cr_room        (snd_cr_room),
        .cr_timeout_seen(cr_timeout_seen),
        .cr_mode        (cr_mode)
    );

    // =====================================================================
    // 3) credit 接收：RGMII RX → GMII → 解析 → CDC → sender
    // =====================================================================
    wire        gmii_rx_clk;
    wire [7:0]  gmii_rxd;
    wire        gmii_rxdv;
    wire        gmii_rxer;

    rgmii_to_gmii u_rgmii_rx (
        .reset        (rst50),
        .rgmii_rx_clk (eth_rxc),
        .rgmii_rxd    (eth_rxd),
        .rgmii_rxdv   (eth_rxdv),
        .gmii_rx_clk  (gmii_rx_clk),
        .gmii_rxd     (gmii_rxd),
        .gmii_rxdv    (gmii_rxdv),
        .gmii_rxer    (gmii_rxer)
    );

    wire        cr_update_rx;
    wire [15:0] cr_room_rx;
    wire [7:0]  cr_seq_rx;

    yx_a_credit_rx #(
        .LOCAL_MAC  (CR_LOCAL_MAC),
        .LOCAL_IP   (CR_LOCAL_IP),
        .LOCAL_PORT (CR_LOCAL_PORT)
    ) u_cr_rx (
        .gmii_rx_clk  (gmii_rx_clk),
        .reset_p      (rst50),
        .gmii_rxd     (gmii_rxd),
        .gmii_rxdv    (gmii_rxdv),
        .cr_update    (cr_update_rx),
        .cr_room      (cr_room_rx),
        .cr_seq       (cr_seq_rx),
        .cr_pkts      (),
        .cr_magic_errs(),
        .cr_seq_gaps  (),
        .cr_len_errs  ()
    );

    yx_a_credit_cdc u_cr_cdc (
        .src_clk    (gmii_rx_clk),
        .src_rst_p  (rst50),
        .src_update (cr_update_rx),
        .src_room   (cr_room_rx),
        .src_seq    (cr_seq_rx),
        .dst_clk    (clk125),
        .dst_rst_p  (rst_p),
        .dst_update (cr_update_cdc),
        .dst_room   (cr_room_cdc),
        .dst_seq    (),
        .ovf_drops  (),
        .dup_drops  ()
    );

    // =====================================================================
    // 4) RGMII TX
    // =====================================================================
    gmii_to_rgmii u_gmii2rgmii (
        .reset_n      (~rst_p),
        .gmii_tx_clk  (gmii_tx_clk),
        .gmii_txd     (gmii_txd),
        .gmii_txen    (gmii_txen),
        .gmii_txer    (1'b0),
        .rgmii_tx_clk (eth_gtxc),
        .rgmii_txd    (eth_txd),
        .rgmii_txen   (eth_txen)
    );

    // =====================================================================
    // 5) PHY：MDIO 配置（A 板 PHY 从未配过；清 RXCR bit3 是 B 板的实测根因）
    // =====================================================================
    wire        mdio_req;
    wire        mdio_wr;
    wire [4:0]  mdio_rega;
    wire [15:0] mdio_wdata;
    wire [15:0] mdio_rdata;
    wire        mdio_done;
    wire        mdio_busy;
    wire        mdio_oe;
    wire        mdio_o;

    yx_b_mdio #(
        .PHY_ADDR (PHY_ADDR),
        .HALF_DIV (8'd10)             // 50 MHz / 10 / 2 = 2.5 MHz MDC
    ) u_mdio (
        .clk      (clk50),
        .rst_n    (rst_n),
        .req      (mdio_req),
        .wr       (mdio_wr),
        .reg_a    (mdio_rega),
        .wdata    (mdio_wdata),
        .rdata    (mdio_rdata),
        .done     (mdio_done),
        .busy     (mdio_busy),
        .mdc      (eth_mdc),
        .mdio_oe  (mdio_oe),
        .mdio_o   (mdio_o),
        .mdio_i   (eth_mdio)
    );

    yx_b_phy_init #(
        .PHY_ADDR      (PHY_ADDR),
        .PHY_INIT_WAIT (PHY_INIT_WAIT)
    ) u_phyinit (
        .clk      (clk50),
        .rst_n    (rst_n),
        .req      (mdio_req),
        .wr       (mdio_wr),
        .reg_a    (mdio_rega),
        .wdata    (mdio_wdata),
        .rdata    (mdio_rdata),
        .done     (mdio_done),
        .busy     (mdio_busy),
        .rxcr_r   (phy_rxcr_r),
        .cfg_done (phy_cfg_done),
        .cfg_skip (phy_cfg_skip)
    );

    // MDIO 三态：oe=0 时释放（板上 PULLUP 拉高；读 TA/数据相位由 PHY 驱动）
    assign eth_mdio = mdio_oe ? mdio_o : 1'bz;
    // B 板口径：rst_n 释放即放 PHY；PHY 内部 por 负责上电复位
    assign eth_rst_n = rst_n;

    // =====================================================================
    // 6) 调试
    // =====================================================================
    assign dbg_gmii_txd  = gmii_txd;
    assign dbg_gmii_txen = gmii_txen;
    assign dbg_clk125    = clk125;

endmodule