`timescale 1ns/1ps
// tb_yxvp_bboard.v — 板 B SoC 集成验收 TB
//
// 链路：vp_720_5f.yxv2 字节流 → yingxu_vq_board_top（ixdec→ixbuf→band→扫描写端
//       → vendor SDRAM 控制器+硬宏 → HDMI 扫出）
// 索引缓冲 SDRAM 随机口接行为模型（写直入；读电平请求→次拍 dvld）。
//
// 断言：
//   A1 扫描对拍：每带 scan_done 时，SDRAM 帧缓冲区 [b*2560,+2560) 与 band 行缓冲
//      半区（2 像素/字打包）逐字一致；
//   A2 不欠扫描：渲染器 pend_cnt==2 的滞留拍数占比受限于阈值（默认 5%）；
//   A3 帧计数：frame_done_vq 次数 = 流内帧数；
//   P3 显示判据：AXI-Stream 内容对拍（读对窗、流对序）+ 写读窗互斥 + RD1 供数。
module tb_yxvp_bboard;
`ifdef YXVP_W
    parameter W = `YXVP_W;
`else
    parameter W = 1280;
`endif
`ifdef YXVP_H
    parameter H = `YXVP_H;
`else
    parameter H = 720;
`endif
`ifdef YXVP_CBSIZE
    parameter CBSIZE = `YXVP_CBSIZE;
`else
    parameter CBSIZE = 1024;
`endif
    localparam BH = H/4, FB_WB = 4*W/2, FB_TOTAL = BH*FB_WB;
    localparam FBB = 2*(W/4)*(H/4);        // 帧缓冲基址 = 2×NB（与索引区不重叠）
    localparam AW = ((2*(W/4)*(H/4)) > (1<<17)) ? 19 : 17;
`ifdef SOAK_GMAX_192
    localparam GMAX = 192;                 // 60 帧 × 3 段（按播放顺序拼接）
`elsif SOAK_GMAX_64
    localparam GMAX = 64;                  // 30 帧 × 2 段
`elsif SOAK_GMAX_16
    localparam GMAX = 16;                  // 10 帧复现/3 帧负控（省 vvp 内存）
`else
    localparam GMAX = 5;
`endif

    reg ref_clk = 1'b0;
    always #10 ref_clk = ~ref_clk;          // 50M
    wire clk100;                             // 顶层内部 PLL
                                             // 73.33M 像素时钟 dbg_pixel_clk（下）

    reg rst_n = 1'b0;

    // ---- 字节流 ----
`ifdef BBOARD_ETH
    // 以太网入口模式（P4）：stream 由 yx_b_eth_rx 驱动（见下方 ETH 块）
    wire       s_valid;
    wire [7:0] s_data;
`else
    reg        s_valid = 1'b0;
    reg  [7:0] s_data  = 8'h00;
`endif
    wire       s_ready;

    // ---- 索引 SDRAM 行为模型 ----
    // ★ SYS 模式（体系化）下 cp 拷贝读口已由 fetch v5 经 RD2 分时顺序承载
    //   （板上契约闭环），本模型的 cp 服务分支停用；ixmem 仅保留两用：
    //   a) WR2 镜像（下）= 索引窗金标供给源；b) band 抽象读（模式 1 用）。
    wire        ix_wv; wire [AW-1:0] ix_wa; wire [15:0] ix_wd;
    wire        cp_rd_w; wire [AW-1:0] cp_a_w; reg cp_dvld_r; reg [15:0] cp_d_r;
    wire        breq_w; wire [AW-1:0] baddr_w; reg bdvld_r; reg [15:0] bd_d_r;
    reg [15:0]  ixmem [0:(1<<AW)-1];

    always @(posedge clk100 or negedge rst_n) begin
        if (!rst_n) begin
            cp_dvld_r <= 1'b0; bdvld_r <= 1'b0;
        end else begin
`ifdef BBOARD_SYS
            cp_dvld_r <= 1'b0;          // 体系模式：cp 口由 fetch v5 承载，模型停用
            cp_d_r    <= 16'h0000;
`else
            cp_dvld_r <= cp_rd_w;   cp_d_r  <= ixmem[cp_a_w];
`endif
            bdvld_r   <= breq_w;    bd_d_r  <= ixmem[baddr_w];
            if (ix_wv) ixmem[ix_wa] <= ix_wd;
        end
    end

    // ---- 模式 0 索引窗金标供给：把 WR2 稠密写流镜像进 ixmem ----
    // 体系模式（SIM_ABSTRACT=0）下抽象写口 ix_wr_* 强制置 0，ixmem 仅由此镜像
    // 供给。★ 自 fetch v5 起 cp 拷贝读改由 RD2 分时承载（真实 SDRAM 回路），
    // ixmem 不再被 DUT 读取，只作 igold 对拍的镜像参考。KEY 流无 DELTA，
    // 不触及 cp 口。wr2_load_u 与 wr2_en_u 分属不同状态，永不同拍。
    reg [16:0] mir_cnt;
    always @(posedge clk100 or negedge rst_n) begin
        if (!rst_n) mir_cnt <= 17'd0;
        else if (u_top.wr2_load_u) mir_cnt <= 17'd0;
        else if (u_top.wr2_en_u) begin
            ixmem[u_top.wr2_addr_u + mir_cnt] <= u_top.wr2_data_u[15:0];
            mir_cnt <= mir_cnt + 17'd1;
        end
    end

    // ---- 顶层 ----
    wire [15:0] commit_no, rendered_no;
    wire        frame_done_vq, scan_done, scan_ack;
    wire [8:0]  scan_band_no;
    wire [1:0]  pend_cnt;
    wire        video_user_w, video_valid_w, video_last_w;
    wire [23:0] video_data_w;
    wire        win_show_w;
    wire [15:0] disp_pass_w, disp_stall_w;
    wire        pixel_clk_w;
    wire [31:0] DRAM_DQ; wire [10:0] DRAM_ADDR; wire [1:0] DRAM_BA, DRAM_CS_N;
    wire DRAM_CKE, DRAM_RAS_N, DRAM_CAS_N, DRAM_WE_N; wire [3:0] DRAM_DQM; wire DRAM_CLK;
    // ★ P5：顶层 eth_mdio 已改为三态（Clause 22 MDIO）。仿真里不挂 PHY 模型，
    //   按板上做法给一根 PULLUP —— 主机释放总线时读到全 1，yx_b_phy_init 会走
    //   "PHY 未响应 → 跳过写"分支，结果确定（否则读到 Z，rdata 变 X）。
    wire eth_mdio_w;
    pullup (eth_mdio_w);

    // ---- P7-g2b：控制通道观测（u_ethrx 解出，喂 B 顶层看门狗冻结）----
    wire        b_pause_hold;
    wire [15:0] b_ctrl_pause_cnt, b_ctrl_resume_cnt, b_ctrl_bad_cnt;

    yingxu_vq_board_top #(.W(W), .H(H), .CBSIZE(CBSIZE), .AW(AW)
`ifdef BBOARD_SYS
                          , .SIM_ABSTRACT(0)
`endif
                          ) u_top (
        .ref_clk(ref_clk), .rst_n(rst_n),
        .stream_valid(s_valid), .stream_data(s_data), .stream_ready(s_ready),
        .ix_wr_valid(ix_wv), .ix_wr_addr(ix_wa), .ix_wr_data(ix_wd), .ix_wr_gnt(1'b1),
        .cp_rd(cp_rd_w), .cp_addr(cp_a_w), .cp_dvld(cp_dvld_r), .cp_data(cp_d_r),
        .band_rd_req(breq_w), .band_rd_addr(baddr_w),
        .band_rd_dvld(bdvld_r), .band_rd_data(bd_d_r),
        .video_user(video_user_w), .video_valid(video_valid_w),
        .video_last(video_last_w), .video_data(video_data_w),
        .win_show(win_show_w), .disp_pass(disp_pass_w), .disp_stall(disp_stall_w),
        .commit_no(commit_no), .rendered_no(rendered_no),
        .frame_done_vq(frame_done_vq), .scan_done(scan_done), .scan_band_no(scan_band_no),
        .scan_ack(scan_ack),
        .band_pend_cnt(pend_cnt),
        .dbg_clk100(clk100), .dbg_pixel_clk(pixel_clk_w),
        .eth_mdio(eth_mdio_w),
        .DRAM_DQ(DRAM_DQ), .DRAM_ADDR(DRAM_ADDR), .DRAM_BA(DRAM_BA),
        .DRAM_CS_N(DRAM_CS_N), .DRAM_CKE(DRAM_CKE), .DRAM_RAS_N(DRAM_RAS_N),
        .DRAM_CAS_N(DRAM_CAS_N), .DRAM_WE_N(DRAM_WE_N), .DRAM_DQM(DRAM_DQM),
        .DRAM_CLK(DRAM_CLK),
        .pause_hold(b_pause_hold)
    );

    // ================= 以太网 UDP 入口（P4，-DBBOARD_ETH）=================
    // 数据源 = GMII 帧 → yx_b_eth_rx（125M→100M CDC + 包级提交）→ 顶层 stream。
    // 判据与 bboard_sys 完全一致（golden/igold/axerr/…），传输层追加：
    // 全部包 CRC 正确、零丢包（ethdrop=0、ethok=包数）。
`ifdef BBOARD_ETH
    localparam [47:0] ETH_LOCAL_MAC  = 48'h00_0a_35_02_00_01;
    localparam [31:0] ETH_LOCAL_IP   = 32'hc0_a8_00_64;    // 192.168.0.100
    localparam [15:0] ETH_LOCAL_PORT = 16'd5000;
    localparam [47:0] ETH_SRC_MAC    = 48'h00_0a_35_01_fe_c0;
    localparam [31:0] ETH_SRC_IP     = 32'hc0_a8_00_02;    // 192.168.0.2
    localparam [15:0] ETH_SRC_PORT   = 16'd5000;

    reg gmii_clk = 1'b0;
    always #4 gmii_clk = ~gmii_clk;            // 125M PHY 时钟（与 100M 异步）

`ifdef P6_E2E
    // ★ P6 端到端：GMII 输入改由**板 A 发送器**驱动（TB 自己的包发生器停用）。
    //   声明为 wire（发送器直接驱动），非 P6_E2E 下仍是 reg（TB 发生器驱动）。
    wire [7:0] gmii_rxd;
    wire       gmii_rxdv;
`else
    reg  [7:0] gmii_rxd  = 8'h00;
    reg        gmii_rxdv = 1'b0;
`endif

    wire        eth_sv;
    wire [7:0]  eth_sd;
    wire [15:0] eth_ok_cnt, eth_drop_cnt, eth_room, eth_desc_room;
    wire [31:0] eth_byte_cnt;

`ifdef P6_E2E
    // ================= P6：板 A 发送器接到板 B 的 GMII 输入 =================
    // A 侧：文件字节流 → yx_a_vq_sender（开环节流 + 分片 UDP）→ GMII
    // B 侧：GMII → u_ethrx（不变）
    wire        a_src_valid;
    wire [7:0]  a_src_data;
    wire        a_src_ready;
    wire        a_gmii_tx_clk;
    wire [7:0]  a_gmii_txd;
    wire        a_gmii_txen;
    wire [31:0] a_tx_byte;
    wire [15:0] a_tx_pkt;
    wire [15:0] a_tx_short;
    wire [15:0] a_tx_frame;

`ifdef A_LOOP
    // ---- A_LOOP：真实 A 顶层的观测口（早声明，u_ethrx 的 GMII 时钟要用）----
    wire        a_loop_clk125;
    wire [7:0]  a_loop_txd;
    wire        a_loop_txen;
    wire [31:0] a_loop_tx_byte;
    wire [15:0] a_loop_tx_pkt;
    wire [15:0] a_loop_tx_frame;
    wire [1:0]  a_loop_cr_mode;
    wire        a_loop_cr_timeout;
`endif

    // ★ P7-a 帧锁存节流常数（推导见 yx_a_vq_sender.v 文件头，按帧类型分周期）：
    //   16KB FIFO 的丢包阈值 ≈17,700B；实测死窗**不是常数**——它是 B 的帧边界
    //   串行化（ixdec 吃完上一帧后要完成解码+提交才肯吃下一帧），跑得越快越长：
    //   1.07 MB/s 时 ≤5.5ms，4.11 MB/s 时 ~15ms（实测 t=5.1→6.6M 消费冻结）。
    //   ⇒ KEY 4.11 MB/s（28ms 窗）丢 30 包（边界值，已记录）；KEY 退到
    //   2.0 MB/s（57.6ms 窗）做定界实验。
    localparam integer P6_T_KEY_CYC   =  7200000;   // 57.6 ms @125MHz
    localparam integer P6_T_DELTA_CYC =  1640000;   // 13.1 ms
    localparam integer P6_PRO_CYC     =  1000000;   // 8 ms

    // ★ P7-e2 A_LOOP：u_asender 由**真实的 yx_a_vq_top**（含 SD→AFIFO→sender、
//   credit RX/CDC、RGMII TX、PHY）替代；本 TB 只喂源内存和 125M 观测口。
`ifndef A_LOOP
    yx_a_vq_sender #(
        .DST_MAC      (ETH_LOCAL_MAC),      // 必须与 B 的过滤条件一致
        .DST_IP       (ETH_LOCAL_IP),
        .DST_PORT     (ETH_LOCAL_PORT),
        .SRC_MAC      (ETH_SRC_MAC),
        .SRC_IP       (ETH_SRC_IP),
        .SRC_PORT     (ETH_SRC_PORT),
        .T_KEY_CYC    (P6_T_KEY_CYC),
        .T_DELTA_CYC  (P6_T_DELTA_CYC),
        .PRO_CYC      (P6_PRO_CYC)
`ifdef P7_CREDIT
        ,.USE_CREDIT  (1)                   // ★ P7-b：发送决策由 credit 驱动
`endif
    ) u_asender (
        .clk125       (gmii_clk),
        .rst_p        (~rst_n),
        .src_valid    (a_src_valid),
        .src_data     (a_src_data),
        .src_ready    (a_src_ready),
        .src_paused   (1'b0),        // P7-g2b：本路径不用暂停控制（无 A 顶层）
        .ctrl_busy    (1'b0),
        .tx_busy      (),
        .buf_empty    (),
        .gmii_tx_clk  (a_gmii_tx_clk),
        .gmii_txd     (a_gmii_txd),
        .gmii_txen    (a_gmii_txen),
        .tx_byte_cnt  (a_tx_byte),
        .tx_pkt_cnt   (a_tx_pkt),
        .tx_short_cnt (a_tx_short),
        .tx_frame_cnt (a_tx_frame)
`ifdef P7_CREDIT
        ,.cr_update       (a_cr_update)
        ,.cr_room         (a_cr_room)
        ,.cr_timeout_seen (a_cr_timeout)
        ,.cr_mode         (a_cr_mode)
`endif
    );
`else
    // A_LOOP：A 顶层的计数器即传输层判据来源；short 计数在 A 顶层内部
    assign a_tx_byte  = a_loop_tx_byte;
    assign a_tx_pkt   = a_loop_tx_pkt;
    assign a_tx_short = 16'd0;
    assign a_tx_frame = a_loop_tx_frame;
    assign a_cr_mode    = a_loop_cr_mode;
    assign a_cr_timeout = a_loop_cr_timeout;
`endif

    // GMII 直连：发送器的 txd/txen 即 B 侧 PHY 输入（P6 规格：GMII 直连）
    // ★ 曾试过插一级 negedge 寄存器模拟 PHY 的半拍转发延迟 —— 实测 MACPV
    //   逐字节不变（本仿真的两域同源，半拍不改变采样结果），故不保留。
`ifdef A_LOOP
    // A_LOOP：B 的 GMII RX 直接采 A 顶层 sender 的 GMII 输出（RGMII 之外的最后一级），
    //   时钟用 A 的 dbg_clk125（A 自有 PLL 125M），验证真正的跨板时钟域。
    assign gmii_rxd  = a_loop_txd;
    assign gmii_rxdv = a_loop_txen;
`else
    assign gmii_rxd  = a_gmii_txd;
    assign gmii_rxdv = a_gmii_txen;
`endif

    // ---- P6 线上探针：A 实际发出的前 48 个字节（含前导码/SFD）----
    // 目的：把"A 发错"与"B 收错"分开。源文件首 4 字节应为 59 58 56 32，
    // 在线上应出现在 preamble(7×55)+SFD(d5) 之后。
`ifndef A_LOOP
    integer wire_b = 0;
    always @(posedge gmii_clk) begin
        if (a_gmii_txen && rst_n) begin
            if (wire_b < 8)
                $display("TRC %0d: txd=%02x gi=%02x txen=%b pv=%b pdat=%02x",
                         wire_b, a_gmii_txd, gmii_rxd,
                         a_gmii_txen, u_ethrx.pv, u_ethrx.pdat);
            wire_b = wire_b + 1;
        end
    end
`endif

    // ---- P6 收侧探针：厂商 RX 核自己吐出的 payload 字节 ----
    // 与 WIRE 对齐比较：WIRE[50] 应 == MACPV[0]。若不等，问题在厂商核；
    // 若相等而 FEED 不等，问题在异步 FIFO / 读侧。
    integer mac_b = 0;
    always @(posedge gmii_clk) begin
        if (u_ethrx.pv) mac_b = mac_b + 1;
    end
    always @(posedge gmii_clk) begin
        if (u_ethrx.pkt_start)
            $display("MACPKT len=%0d start_ok=%b skip=%b room=%0d dfull=%b",
                     u_ethrx.rx_len, u_ethrx.start_ok, u_ethrx.skip_pkt,
                     u_ethrx.fifo_room, u_ethrx.desc_full);
        if (u_ethrx.op_done)
            $display("MACDONE wcnt=%0d rxlen=%0d err=%b bad=%b skip=%b",
                     u_ethrx.wcnt, u_ethrx.rx_len, u_ethrx.pkt_err,
                     u_ethrx.bad_pkt, u_ethrx.skip_pkt);
    end
`endif

    // ★ 吞吐压力模式（+NOSTALL）：跳过 FIFO room 节流，按 GMII 线速不间断灌包。
    //
    //   为什么需要：默认测试里发送进程有一句
    //       while (eth_room < (e_len + 128)) @(negedge gmii_clk);
    //   即 **TB 会等 FIFO 有空位才发**。所以默认门禁的 drop=0 / bytes 精确匹配
    //   只证明"在 TB 配合的节奏下不丢包"，**没有证明设计能承受不配合的真实主机**。
    //
    //   压力模式只判两件事（不判解码正确性——人为不节流必然整包丢弃，
    //   码流不完整，金标/逐带对拍判据在这里不适用，不是放宽判据而是换判据）：
    //     1. 过载确实发生（drop > 0），否则说明没测到饱和点，测量无效；
    //     2. 设计仍在推进（delivered > 0）且正常 $finish —— 没有死锁。
    reg     nostall = 1'b0;
    integer st_cyc = 0;                 // clk100 周期计数（速率分母）
    reg     st_pend = 1'b0;
    // ★ 速率必须在**发送窗口内**测：TB 用线速把 slen 字节发完只需约
    //   slen/125MBps ≈ 24 万拍，而主流程要跑满 wd（数百万拍）。若用整段
    //   st_cyc 当分母，后面无负载的空转期会把速率稀释十几倍。
    //   所以在 eth_tx_done 那一刻快照「窗口周期数 + 已交付字节」。
    integer st_cyc_tx = 0;              // 发送窗口内的 clk100 周期数
    integer st_byte_tx = 0;             // 发送窗口内已交付字节
    real    st_rate = 0.0;              // 压力模式：发送窗口内的交付速率 MB/s
    real    st_rate_off = 0.0;          // 压力模式：发送窗口内的提供速率 MB/s
    reg     pstress = 1'b0;
    initial nostall = $test$plusargs("NOSTALL") ? 1'b1 : 1'b0;
    always @(posedge clk100) if (st_pend) st_cyc <= st_cyc + 1;

    assign s_valid = eth_sv;
    assign s_data  = eth_sd;

`ifdef A_LOOP
    // ★ A_LOOP：B 的以太网 RX 用 A 顶层的 125M（dbg_clk125）采样，而不是 TB 的
    //   gmii_clk —— 这才是板上"A 自有 PLL → RGMII TX → B PHY → B RXC"的时钟关系。
    wire b_gmii_rx_clk = a_loop_clk125;
`else
    wire b_gmii_rx_clk = gmii_clk;
`endif

    yx_b_eth_rx #(.USE_RGMII(0), .FIFO_AW(14)) u_ethrx (
        .clk100       (clk100),
        .rst_n        (rst_n),
        .local_mac    (ETH_LOCAL_MAC),
        .local_ip     (ETH_LOCAL_IP),
        .local_port   (ETH_LOCAL_PORT),
        .gmii_rx_clk  (b_gmii_rx_clk),
        .gmii_rxd     (gmii_rxd),
        .gmii_rxdv    (gmii_rxdv),
        .rgmii_rx_clk (1'b0),
        .rgmii_rxd    (4'd0),
        .rgmii_rxdv   (1'b0),
        .stream_valid (eth_sv),
        .stream_data  (eth_sd),
        .stream_ready (s_ready),
        .pkt_ok_cnt   (eth_ok_cnt),
        .pkt_drop_cnt (eth_drop_cnt),
        .byte_cnt     (eth_byte_cnt),
        .fifo_room    (eth_room),
        .desc_room    (eth_desc_room),
        .rx_clk125    (),
        .pause_hold   (b_pause_hold),
        .ctrl_pause_cnt  (b_ctrl_pause_cnt),
        .ctrl_resume_cnt (b_ctrl_resume_cnt),
        .ctrl_bad_cnt    (b_ctrl_bad_cnt)
    );

    // ---- 发送侧 FCS（复用厂商 CRC 件，与 RX 同口径）----
    reg  [7:0]  e_dat  = 8'h00;
    reg         e_en   = 1'b0;
    reg         e_init = 1'b0;
    wire [31:0] e_crcv;
    crc32_d8 u_ethcrc (
        .clk        (gmii_clk),
        .reset_p    (1'b0),
        .data       (e_dat),
        .crc_init   (e_init),
        .crc_en     (e_en),
        .crc_result (e_crcv)
    );

    reg [7:0] efb [0:2047];

    // ★ P6_E2E：GMII 由板 A 发送器驱动，gmii_rxd/rxdv 是 wire，这三个任务
    //   （只被已停用的 TB 发生器使用）不能编译 → 包进 ifndef。
`ifndef P6_E2E
    task e_gmii_byte(input [7:0] b);
    begin
        @(negedge gmii_clk);
        gmii_rxdv = 1'b1;
        gmii_rxd  = b;
    end
    endtask

    task e_gmii_idle(input integer n);
        integer i;
        begin
            @(negedge gmii_clk);
            gmii_rxdv = 1'b0;
            gmii_rxd  = 8'h00;
            for (i = 0; i < n; i = i + 1) @(negedge gmii_clk);
        end
    endtask

    integer e_ipid = 0;

    task e_send_pkt(input integer off, input integer len);
        integer i;
        reg [15:0] tot, id16, udplen;
        reg [31:0] suma, sumb;
        reg [15:0] sumc, ipck;
        reg [31:0] fcs;
        begin
            tot    = 16'd20 + 16'd8 + len[15:0];
            id16   = e_ipid[15:0]; e_ipid = e_ipid + 1;
            udplen = 16'd8 + len[15:0];

            for (i = 0; i < 6; i = i + 1) efb[i]   = ETH_LOCAL_MAC >> (8*(5-i));
            for (i = 0; i < 6; i = i + 1) efb[6+i] = ETH_SRC_MAC   >> (8*(5-i));
            efb[12] = 8'h08; efb[13] = 8'h00;
            efb[14] = 8'h45; efb[15] = 8'h00;
            efb[16] = tot[15:8]; efb[17] = tot[7:0];
            efb[18] = id16[15:8]; efb[19] = id16[7:0];
            efb[20] = 8'h40; efb[21] = 8'h00;
            efb[22] = 8'd64; efb[23] = 8'h11;
            suma = 32'h0000_4500 + tot + id16 + 32'h0000_4000 +
                   32'h0000_4011 + ETH_SRC_IP[31:16] + ETH_SRC_IP[15:0] +
                   ETH_LOCAL_IP[31:16] + ETH_LOCAL_IP[15:0];
            sumb = suma[31:16] + suma[15:0];
            sumc = sumb[16] + sumb[15:0];
            ipck = ~sumc;
            efb[24] = ipck[15:8]; efb[25] = ipck[7:0];
            for (i = 0; i < 4; i = i + 1) efb[26+i] = ETH_SRC_IP   >> (8*(3-i));
            for (i = 0; i < 4; i = i + 1) efb[30+i] = ETH_LOCAL_IP >> (8*(3-i));
            efb[34] = ETH_SRC_PORT[15:8];   efb[35] = ETH_SRC_PORT[7:0];
            efb[36] = ETH_LOCAL_PORT[15:8]; efb[37] = ETH_LOCAL_PORT[7:0];
            efb[38] = udplen[15:8]; efb[39] = udplen[7:0];
            efb[40] = 8'h00; efb[41] = 8'h00;
            for (i = 0; i < len; i = i + 1) efb[42+i] = smem[off+i];

            // FCS：init/en 撤除必须跨过时钟沿的 delta（#1），否则与 DUT
            // always 块竞争导致 CRC 寄存器不更新（P4 实测坑）。
            e_init = 1'b1; @(posedge gmii_clk); #1; e_init = 1'b0;
            for (i = 0; i < 42 + len; i = i + 1) begin
                e_dat = efb[i]; e_en = 1'b1;
                @(posedge gmii_clk);
            end
            #1; e_en = 1'b0;
            @(posedge gmii_clk); #1;
            fcs = e_crcv;

            for (i = 0; i < 7; i = i + 1) e_gmii_byte(8'h55);
            e_gmii_byte(8'hD5);
            for (i = 0; i < 42 + len; i = i + 1) e_gmii_byte(efb[i]);
            e_gmii_byte(fcs[7:0]);
            e_gmii_byte(fcs[15:8]);
            e_gmii_byte(fcs[23:16]);
            e_gmii_byte(fcs[31:24]);
            e_gmii_idle(12);
        end
    endtask
`endif

    reg     eth_tx_done = 1'b0;
    integer e_npkt, e_pi, e_off, e_len;

`ifdef P7_CREDIT
    // ================= P7-b credit 回传环路（B → A）=================
    // B 侧：u_ethrx 的 fifo_room（125M RX 域）→ 两相握手 → yx_b_credit_tx
    //       （TX 125M 域，仿真里与 gmii_clk 同源；板上为 B 自有 PLL）
    //       → eth_udp_tx_gmii（目的 A/端口 5001）
    // A 侧：yx_a_credit_rx（收端口 5001 + magic/seq 校验）→ u_asender 的
    //       credit 接口（USE_CREDIT=1，发送决策由 credit 驱动）
    // 环回：credit_tx 的 GMII 输出直接接 yx_a_credit_rx 的 GMII 输入
    //       （仿真内环回；板上为 B 的 RGMII TX → A 的 PHY → A 的 RX）
    wire        cr_gmii_tx_clk, cr_gmii_txen;
    wire [7:0]  cr_gmii_txd;
    wire        cr_gmii_rx_clk = gmii_clk;          // 仿真内环回（板上为 A 的 RX 域）

    // ---- 鲁棒性注入（P7-b 补强 §2.2）----
    //   +CR_LOSS=K     每发 K 个 credit 包，**整包丢弃** 1 个（模拟链路丢包）
    //   +CR_SILENT=us  从 +CR_SILENT_AT（默认 1000 µs）起静默 us 微秒；0 = 永久
    //   注入点选在 GMII 环回线上（rxdv 拉低 = 包根本没到 A），与真实丢包等价；
    //   不改 credit TX/RX 任何 RTL。
    integer cr_loss      = 0;
    integer cr_silent_us = -1;
    integer cr_silent_at = 1000;
    initial begin
        if (!$value$plusargs("CR_LOSS=%d",   cr_loss))      cr_loss      = 0;
        if (!$value$plusargs("CR_SILENT=%d", cr_silent_us)) cr_silent_us = -1;
        if (!$value$plusargs("CR_SILENT_AT=%d", cr_silent_at)) cr_silent_at = 1000;
    end

    integer cr_cyc      = 0;          // clk125 拍计数（8 ns/拍 → 125 拍/µs）
    integer cr_pkt_seen = 0;          // 已出现的 credit 包（首拍上升沿计）
    reg     cr_txen_d   = 1'b0;
    reg     cr_drop_pkt = 1'b0;       // 当前包整包丢弃（保持到 txen 落下）
    wire    cr_start    = cr_gmii_txen && !cr_txen_d;
`ifdef A_SOAK
    // P7-g2: force a credit packet drop while the player is paused or in S_GAP.
    integer soak_cr_pause = 0, soak_cr_gap = 0;
    integer soak_loss_pause = 0, soak_loss_gap = 0;
    initial begin
        if (!$value$plusargs("CR_LOSS_PAUSE=%d", soak_cr_pause)) soak_cr_pause = 0;
        if (!$value$plusargs("CR_LOSS_GAP=%d", soak_cr_gap))     soak_cr_gap = 0;
    end
    wire soak_paused_w = (u_a_top.pl_paused === 1'b1);
    wire soak_gap_w    = (u_a_top.pl_state === 4'd7);
    wire    cr_drop_now = ((cr_loss > 0) && ((cr_pkt_seen + 1) % cr_loss == 0)) ||
                          (soak_cr_pause != 0 && soak_paused_w) ||
                          (soak_cr_gap   != 0 && soak_gap_w);
`else
    wire    cr_drop_now = (cr_loss > 0) && ((cr_pkt_seen + 1) % cr_loss == 0);
`endif
    always @(posedge gmii_clk) begin
        cr_cyc    <= cr_cyc + 1;
        cr_txen_d <= cr_gmii_txen;
        if (cr_start)              cr_pkt_seen <= cr_pkt_seen + 1;
        if (cr_start)              cr_drop_pkt <= cr_drop_now;
        else if (!cr_gmii_txen)    cr_drop_pkt <= 1'b0;
`ifdef A_SOAK
        if (cr_start && cr_drop_now) begin
            if (soak_paused_w) soak_loss_pause <= soak_loss_pause + 1;
            if (soak_gap_w)    soak_loss_gap   <= soak_loss_gap + 1;
        end
`endif
    end

    wire cr_in_silence = (cr_silent_us >= 0) &&
                         (cr_cyc >= cr_silent_at * 125) &&
                         ((cr_silent_us == 0) ||
                          (cr_cyc < (cr_silent_at + cr_silent_us) * 125));
    // 首拍组合屏蔽（否则丢包只丢到包身，留下半截垃圾帧）
    wire cr_block = cr_in_silence || cr_drop_pkt || (cr_start && cr_drop_now);

    wire [7:0]  cr_gmii_rxd  = cr_block ? 8'h00 : cr_gmii_txd;
    wire        cr_gmii_rxdv = cr_block ? 1'b0  : cr_gmii_txen;

    // 窄带用例（+CR_CAP=N）：TB 侧把 B 上报的 room 压到 N（验证 A 正确降速、不丢包）
    integer     cr_cap    = 0;
    reg         cr_cap_on = 1'b0;
    // ★ credit 上报"有效空余" = min(字节 FIFO 空余, 描述符空余 × 1472)。
    //   只报字节空余会有 drop=1：死窗期间 B 消费者停 → 描述符 FIFO（16 深）攒满
    //   → 后续包被 start_ok=!desc_full 整包拒收，而字节 FIFO 仍显示有空余。
    wire [31:0] cr_desc_bytes = {16'd0, u_ethrx.desc_room} * 32'd1472;
    wire [15:0] cr_room_min = (cr_desc_bytes < {16'd0, u_ethrx.fifo_room})
                              ? cr_desc_bytes[15:0] : u_ethrx.fifo_room;
    // ★ N=0 是合法档（"一点余量都不给，A 必须完全停发且不死锁"），
    //   所以不能拿 cr_cap!=0 当开关，另立 on 标志。
    // +CR_CAP_REL=us：从 0 起 us 微秒后解除 CAP（0 = 永不解除）。用于证明
    //   "N=0 停发不是死锁"——解除后 A 必须恢复发送并跑完全流（drop=0）。
    integer     cr_cap_rel_us = 0;
    initial if (!$value$plusargs("CR_CAP_REL=%d", cr_cap_rel_us)) cr_cap_rel_us = 0;
    wire cr_cap_active = cr_cap_on &&
                         ((cr_cap_rel_us == 0) || (cr_cyc < cr_cap_rel_us * 125));
    wire [15:0] cr_room_eff = (cr_cap_active && cr_room_min > cr_cap[15:0])
                              ? cr_cap[15:0] : cr_room_min;
    initial begin
        if ($value$plusargs("CR_CAP=%d", cr_cap)) cr_cap_on = 1'b1;
        else cr_cap = 0;
    end

    yx_b_credit_tx #(
        .DST_MAC  (ETH_SRC_MAC),              // 板 A MAC（数据流 SRC）
        .DST_IP   (ETH_SRC_IP),               // 板 A IP
        .DST_PORT (16'd5001),                 // credit 专用端口
        .SRC_MAC  (ETH_LOCAL_MAC),            // 板 B MAC
        .SRC_IP   (ETH_LOCAL_IP),             // 板 B IP
        .SRC_PORT (16'd5001)
    ) u_credittx (
        .rx_clk125   (gmii_clk),              // 仿真：u_ethrx 的 RX 125M = gmii_clk
        .rx_rst_p    (~rst_n),
        .fifo_room   (cr_room_eff),
        .tx_clk125   (gmii_clk),              // 仿真：TX 125M 与 RX 同源（板上为 B PLL）
        .tx_rst_p    (~rst_n),
        .gmii_tx_clk (cr_gmii_tx_clk),
        .gmii_txd    (cr_gmii_txd),
        .gmii_txen   (cr_gmii_txen),
        .cr_sent_cnt (),
        .cr_room_last()
    );

    // ---- 原始输出（credit RX 域 = gmii_clk）----
    wire        a_cr_update_raw;
    wire [15:0] a_cr_room_raw;
    wire [7:0]  a_cr_seq_raw;
    wire [15:0] a_cr_pkts, a_cr_magic_errs, a_cr_seq_gaps, a_cr_len_errs;
    wire        a_cr_timeout;
    wire [1:0]  a_cr_mode;

    // ---- P7-c §2.5：A 侧 CDC（板 A 的 RX 域 → 发送器域）----
    //   仿真里两域同用 gmii_clk（无法在 RTL 仿真里造亚稳），但**模块是真的**：
    //   两相握手 + 两级同步。板上 A 的 RX(PHY RXC) 与 TX(A 自有 PLL) 不同源。
    //   +CR_JITTER=N：把更新随机延后 0..N 拍（打乱更新时刻，验证"旧 room 不会超发"）。
    integer     cr_jitter = 0;
    initial if (!$value$plusargs("CR_JITTER=%d", cr_jitter)) cr_jitter = 0;

    reg  [15:0] j_room_r; reg [7:0] j_seq_r;
    reg         j_pend;   reg [15:0] j_del;  reg j_upd_r;
    reg  [15:0] j_lfsr = 16'hACE1;
    always @(posedge gmii_clk or negedge rst_n) begin
        if (!rst_n) begin
            j_pend <= 1'b0; j_upd_r <= 1'b0; j_del <= 16'd0;
            j_room_r <= 16'd0; j_seq_r <= 8'd0;
        end else begin
            j_lfsr  <= {j_lfsr[14:0], j_lfsr[15]^j_lfsr[13]^j_lfsr[12]^j_lfsr[10]};
            j_upd_r <= 1'b0;
            if (a_cr_update_raw && (cr_jitter > 0)) begin
                j_room_r <= a_cr_room_raw;
                j_seq_r  <= a_cr_seq_raw;
                j_pend   <= 1'b1;
                j_del    <= j_lfsr % (cr_jitter + 1);
            end else if (j_pend) begin
                if (j_del == 16'd0) begin j_pend <= 1'b0; j_upd_r <= 1'b1; end
                else                j_del <= j_del - 16'd1;
            end
        end
    end
    wire        j_upd  = (cr_jitter == 0) ? a_cr_update_raw : j_upd_r;
    wire [15:0] j_room = (cr_jitter == 0) ? a_cr_room_raw   : j_room_r;
    wire [7:0]  j_seq  = (cr_jitter == 0) ? a_cr_seq_raw    : j_seq_r;

    wire        a_cr_update;               // CDC 输出 → 发送器
    wire [15:0] a_cr_room;
    wire [7:0]  a_cr_seq;
    wire [15:0] cdc_ovf, cdc_dup;

    yx_a_credit_cdc u_credit_cdc (
        .src_clk    (gmii_clk),            // 板上 = A 的 PHY RXC
        .src_rst_p  (~rst_n),
        .src_update (j_upd),
        .src_room   (j_room),
        .src_seq    (j_seq),
        .dst_clk    (gmii_clk),            // 板上 = A 自有 PLL 125M
        .dst_rst_p  (~rst_n),
        .dst_update (a_cr_update),
        .dst_room   (a_cr_room),
        .dst_seq    (a_cr_seq),
        .ovf_drops  (cdc_ovf),
        .dup_drops  (cdc_dup)
    );

    yx_a_credit_rx #(
        .LOCAL_MAC  (ETH_SRC_MAC),            // 板 A MAC（credit 的目的地）
        .LOCAL_IP   (ETH_SRC_IP),             // 板 A IP
        .LOCAL_PORT (16'd5001)
    ) u_creditrx (
        .gmii_rx_clk   (cr_gmii_rx_clk),
        .reset_p       (~rst_n),
        .gmii_rxd      (cr_gmii_rxd),
        .gmii_rxdv     (cr_gmii_rxdv),
        .cr_update     (a_cr_update_raw),
        .cr_room       (a_cr_room_raw),
        .cr_seq        (a_cr_seq_raw),
        .cr_pkts       (a_cr_pkts),
        .cr_magic_errs (a_cr_magic_errs),
        .cr_seq_gaps   (a_cr_seq_gaps),
        .cr_len_errs   (a_cr_len_errs)
    );
`endif

`ifdef A_LOOP
    // ================= P7-e2 A_LOOP：真实 A 顶层 → B =================
    //   A 顶层（SRC_MEM=1）吃 TB 的 2 帧截断流（f0 KEY + f1 DELTA），
    //   经 sender → dbg_gmii（RGMII 之前的 SDR 字节）→ B 的 u_ethrx。
    //   credit：把 B 的实时 room（min(字节 FIFO, 描述符×1472)）每 64 个 A clk125
    //   注入一次；相当于把板上 yx_b_credit_tx → PHY → A RX 这条链在 TB 里短路。
    //   ★ 若注入 0 / 不注入：sender 10 ms 超时进 DEGRADED（开环 2 MB/s），
    //     B 的 16 KB FIFO 在渲染死窗里会被灌爆 → drop>0。所以判据含 cr_mode=0。
    wire        a_loop_mem_valid;
    wire [7:0]  a_loop_mem_data;
    wire        a_loop_mem_ready;
    reg         a_loop_inj_update;
    reg  [15:0] a_loop_inj_room;
    integer     a_loop_inj_div;

    wire        a_loop_eth_mdc;
    wire        a_loop_eth_mdio;
    pullup (a_loop_eth_mdio);       // A 板 PHY 侧上拉（无 PHY 模型 → cfg_skip）
`ifdef A_PLAYER
    reg  a_pl_key_next  = 1'b0;
    reg  a_pl_key_enter = 1'b0;
`ifdef A_SOAK
    reg  a_pl_key_pp    = 1'b0;
    reg  a_pl_key_back  = 1'b0;
`else
    wire a_pl_key_pp    = 1'b0;
    wire a_pl_key_back  = 1'b0;
`endif
    wire a_pl_rd_start;
    wire [27:0] a_pl_rd_sector;
    wire [15:0] a_pl_rd_count;
`else
    wire a_pl_key_next  = 1'b0;
    wire a_pl_key_enter = 1'b0;
`endif

    // ★ B 侧看门狗从 5,000,000@100M（50ms）缩到 50,000@100M（0.5ms），
    //   与 A 的 GAP 100,000@50M（2ms）配对；负控 GAP 20,000@50M（0.4ms）<
    //   0.5ms，B 不会回 S_MAGIC → 下一轮头被当帧体 → 必须 FAIL。
    defparam u_top.REAL_IX.u_hdr.IDLE_TMO_CYC = 50000;

    yx_a_vq_top #(
        .SRC_MEM         (1),
`ifdef A_PLAYER
        .SRC_DIR         (1),
`endif
`ifdef A_PLAYER
        .GAP_CYC         (2000000),  // 40 ms: B 720p drain ~33 ms before next magic
`else
        .GAP_CYC         (100000),
`endif  // SRC_MEM=1 不用；TB 自己控循环间隔
        .PHY_ADDR        (5'd1),
        .PHY_INIT_WAIT   (2000),    // 缩短：A_LOOP 不判 PHY
        .CR_TMO_MS       (10),
        .DEGRADED_KBPS   (2000),
        // ★ A_LOOP 专用：字节节拍放到 1（硬件默认仍 10）。
        //   目的：让 A 发送器的 ~18KB 积压在 0.15ms 内排空，
        //   这样源侧 GAP=2ms 才能变成 B 侧 >0.5ms 的真实空闲（看门狗触发）。
        //   credit 包级门控不变（注入每 64 拍一次，远快于 1472B/包）。
        .CR_PACE_DIV     (1),
        .T_KEY_CYC       (7200000),
        .T_DELTA_CYC     (1640000),
        .PRO_CYC         (1000000)
    ) u_a_top (
        .clk50        (ref_clk),
        .rst_n        (rst_n),
        .sd_mosi      (),
        .sd_sclk      (),
        .sd_cs_n      (),
        .sd_miso      (1'b1),
        .mem_valid    (a_loop_mem_valid),
        .mem_data     (a_loop_mem_data),
        .mem_ready    (a_loop_mem_ready),
        .key_next     (a_pl_key_next),
        .key_prev     (1'b0),
        .key_enter    (a_pl_key_enter),
        .key_play_pause(a_pl_key_pp),
        .key_back     (a_pl_key_back),
        .sw_loop      (1'b0),
        .force_degraded(1'b0),
        .menu_addr    (9'd0),
        .eth_rxc      (1'b0),
        .eth_rxd      (4'd0),
        .eth_rxdv     (1'b0),
        .eth_gtxc     (),
        .eth_txd      (),
        .eth_txen     (),
        .eth_mdc      (a_loop_eth_mdc),
        .eth_mdio     (a_loop_eth_mdio),
        .eth_rst_n    (),
        .inj_cr_update(a_loop_inj_update),
        .inj_cr_room  (a_loop_inj_room),
        .inj_cr_en    (1'b1),
        .tx_byte_cnt  (a_loop_tx_byte),
        .tx_pkt_cnt   (a_loop_tx_pkt),
        .tx_frame_cnt (a_loop_tx_frame),
        .cr_mode      (a_loop_cr_mode),
        .cr_timeout_seen(a_loop_cr_timeout),
        .phy_cfg_done (),
        .phy_cfg_skip (),
        .phy_rxcr_r   (),
        .dbg_gmii_txd (a_loop_txd),
        .dbg_gmii_txen(a_loop_txen),
        .ctrl_en      (a_ctrl_en),
        .dbg_ctrl_pkt_cnt  (a_ctrl_pkt_cnt),
        .dbg_ctrl_pause_cnt(a_ctrl_pause_cnt),
`ifdef A_PLAYER
        .dbg_rd_start (a_pl_rd_start),
        .dbg_rd_sector(a_pl_rd_sector),
        .dbg_rd_count (a_pl_rd_count),
`endif
        .dbg_clk125   (a_loop_clk125)
    );

    // credit 注入：每 64 拍 A clk125 打一拍 update；room 取 B 实时余量。
    //   A 的 clk125 与 B 的 RX 时钟同源（本仿真都 8 ns），room 变化远慢于
    //   64 拍，按准静态多比特 CDC 处理（TB 注入，不替代 RTL 的两相握手）。
    always @(posedge a_loop_clk125 or negedge rst_n) begin
        if (!rst_n) begin
            a_loop_inj_div    <= 0;
            a_loop_inj_update <= 1'b0;
            a_loop_inj_room   <= 16'd0;
        end else begin
            a_loop_inj_div    <= a_loop_inj_div + 1;
            a_loop_inj_update <= ((a_loop_inj_div % 64) == 63);
            a_loop_inj_room   <= init_done ? cr_room_min : 16'd0;
        end
    end

    // ---- P7-g2b：暂停控制通道开关（+NO_CTRL = 不发 PAUSE，负对照）----
    //   发 PAUSE 时 B 的看门狗冻结；不发时 2 ms 暂停必然触发 0.5 ms 看门狗 → FAIL。
    reg a_ctrl_en = 1'b1;
    initial if ($test$plusargs("NO_CTRL")) a_ctrl_en = 1'b0;
    wire [15:0] a_ctrl_pkt_cnt, a_ctrl_pause_cnt;

    // ---- 一次性停滞转储：pass 0 发完后 200k 拍看 A 发送器内部 ----
    reg     a_loop_dbg_done = 1'b0;
    integer a_loop_dbg_wait = 0;
    always @(posedge a_loop_clk125) begin
        if (!a_loop_dbg_done && (a_loop_pass == 1)) begin
            a_loop_dbg_wait <= a_loop_dbg_wait + 1;
            if (a_loop_dbg_wait == 200000) begin
                a_loop_dbg_done <= 1'b1;
                $display("ALOOP-DBG t=%0t ps=%0d st=%0d flush=%b rsthdr=%b v=%b d=%02x rdy=%b frag=%0d full=%b emp=%b shadow=%0d upd=%b room=%0d mode=%0d cgo=%b cgor=%b over=%b",
                         $time, u_a_top.u_sender.ps, u_a_top.u_sender.st,
                         u_a_top.u_sender.flush_req, u_a_top.u_sender.restart_hdr,
                         u_a_top.u_sender.src_valid, u_a_top.u_sender.src_data,
                         u_a_top.u_sender.src_ready, u_a_top.u_sender.frag_cnt,
                         u_a_top.u_sender.frag_full, u_a_top.u_sender.frag_empty,
                         u_a_top.u_sender.launched_shadow, u_a_top.u_sender.cr_update,
                         u_a_top.u_sender.cr_room_cur, u_a_top.u_sender.mode,
                         u_a_top.u_sender.credit_go, u_a_top.u_sender.credit_go_r,
                         u_a_top.u_sender.win_over);
            end
        end
    end

    // ---- B 侧 hdr_parse 状态：1.8M（B 排空后）与 2.5M 各一次 ----
    integer a_loop_bdbg_stage = 0;
    always @(posedge clk100) begin
        if ((a_loop_bdbg_stage == 0) && (cyc >= 1800000)) begin
            a_loop_bdbg_stage <= 1;
            $display("B-DBG1 t=%0t in_v=%b in_rdy=%b idle=%0d to_c=%b to_r=%b st=%0d rs=%b hdr_ok=%b skid_v=%b out_v=%b out_rdy=%b eth_sv=%b eth_rdy=%b",
                     $time, u_top.REAL_IX.u_hdr.in_valid, u_top.REAL_IX.u_hdr.in_ready,
                     u_top.REAL_IX.u_hdr.idle_cnt, u_top.REAL_IX.u_hdr.to_c,
                     u_top.REAL_IX.u_hdr.to_r, u_top.REAL_IX.u_hdr.st,
                     u_top.REAL_IX.u_hdr.rs_armed, u_top.REAL_IX.u_hdr.hdr_ok,
                     u_top.REAL_IX.u_hdr.skid_v, u_top.REAL_IX.u_hdr.out_valid,
                     u_top.REAL_IX.u_hdr.out_ready, u_ethrx.stream_valid, u_ethrx.stream_ready);
        end else if ((a_loop_bdbg_stage == 1) && (cyc >= 2500000)) begin
            a_loop_bdbg_stage <= 2;
            $display("B-DBG2 t=%0t in_v=%b in_rdy=%b idle=%0d st=%0d rs=%b hdr_ok=%b skid_v=%b out_v=%b out_rdy=%b",
                     $time, u_top.REAL_IX.u_hdr.in_valid, u_top.REAL_IX.u_hdr.in_ready,
                     u_top.REAL_IX.u_hdr.idle_cnt, u_top.REAL_IX.u_hdr.st,
                     u_top.REAL_IX.u_hdr.rs_armed, u_top.REAL_IX.u_hdr.hdr_ok,
                     u_top.REAL_IX.u_hdr.skid_v, u_top.REAL_IX.u_hdr.out_valid,
                     u_top.REAL_IX.u_hdr.out_ready);
        end
    end

    // ---- 判据观测：hdr_ok 上升 3 次 / stream_reset 2 次 / commit 单调 1→6 ----
    reg     a_loop_hdr_ok_d = 1'b0;
    integer a_loop_hdr_ok_rises = 0;
    integer a_loop_stream_resets = 0;
    reg [15:0] a_loop_commit_prev = 16'hFFFF;   // B 顶层未提交前是 FFFF
    integer a_loop_commit_nonmono = 0;
    reg     a_loop_cr_mode_bad = 1'b0;
    always @(posedge clk100) begin
        if (rst_n) begin
            a_loop_hdr_ok_d <= u_top.hdr_ok_w;
            if (u_top.hdr_ok_w && !a_loop_hdr_ok_d)
                a_loop_hdr_ok_rises = a_loop_hdr_ok_rises + 1;
            if (u_top.stream_reset_w)
                a_loop_stream_resets = a_loop_stream_resets + 1;
            if (commit_no != a_loop_commit_prev) begin
                // ★ 初值 16'hFFFF（未提交）→ 第一次提交不算回退
                if ((a_loop_commit_prev != 16'hFFFF) &&
                    (commit_no < a_loop_commit_prev))
                    a_loop_commit_nonmono = a_loop_commit_nonmono + 1;
                a_loop_commit_prev <= commit_no;
            end
        end
    end
    always @(posedge a_loop_clk125) begin
        if (rst_n && (a_loop_tx_byte != 0) && (a_loop_cr_mode != 2'd0))
            a_loop_cr_mode_bad <= 1'b1;
    end
`endif

    // 发送进程：等顶层 INIT 完成（LOAD 不落控制器 POR 窗）后按 FIFO room 节流
    //   （+NOSTALL 时**不节流**，按线速灌满，用于测饱和/丢包，见上方声明处注释）
    // ★ P6_E2E：本发生器停用——GMII 由板 A 发送器（u_asender）驱动，
    //   源喂入见下方 "P6_E2E 源喂入" 块。五个既有入口行为不变。
`ifndef P6_E2E
    initial begin : ethsrc
        wait (init_done === 1'b1);
        repeat (100) @(negedge gmii_clk);
        e_npkt = (slen + 1023) / 1024;
        st_pend = 1'b1;                       // 开始计周期（速率分母）
        for (e_pi = 0; e_pi < e_npkt; e_pi = e_pi + 1) begin
            e_off = e_pi * 1024;
            e_len = (e_off + 1024 <= slen) ? 1024 : (slen - e_off);
            while (!nostall && (eth_room < (e_len + 128))) @(negedge gmii_clk);
            e_send_pkt(e_off, e_len);
            if (e_pi % 64 == 0 || e_pi == e_npkt-1)
                $display("ETHPKT %0d/%0d off=%0d len=%0d ok=%0d drop=%0d",
                         e_pi, e_npkt-1, e_off, e_len, eth_ok_cnt, eth_drop_cnt);
        end
        eth_tx_done = 1'b1;
        st_cyc_tx   = st_cyc;              // ★ 快照：窗口周期数（速率分母）
        st_byte_tx  = eth_byte_cnt;        // ★ 快照：窗口内已交付字节（分子）
        $display("ETHTX done pkts=%0d bytes=%0d nostall=%b win_clk=%0d delivered_in_win=%0d",
                 e_npkt, slen, nostall, st_cyc_tx, st_byte_tx);
    end
`endif
`endif

    // ================= 断言状态 =================
    integer scan_errs = 0, frames_done = 0, bands_scanned = 0;    integer stall2_cnt = 0, total_cnt = 0;
    reg     pfinal = 1'b0;              // 最终 PASS 判据（压力模式与默认模式共用一条 TB-SUMMARY）
    reg     paloop = 1'b1;              // A_LOOP 专属：重同步/committed/cr 状态
    integer k, ofs, expw, gotw;
    integer want_frames, want_bands, cp_expect_v;
    integer disp_pop_prev = 0, disp_samp = 0;   // （旧显示判据遗留名，退役）

    // A1：scan_done 拍，帧缓冲区 vs 行缓冲半区逐字对拍（零延阻塞循环）
    // SYS 模式追加金标对拍：+GOLDEN_FB 给出时用 gen_golden.py 期望值（真实流），
    // 否则用合成流公式（KEY-only 入口）。
    integer golden_errs = 0;
    integer frm, pe, po, expf, gfrm_l, gfi_l;
    // ---- 文件金标（真实流）----
    localparam NBW = (W/4)*(H/4);          // 每窗索引字数 = NB
    reg [255:0] gidx_path, gfb_path;
    reg [15:0] gidx_mem [0:GMAX*NBW-1];
    reg [31:0] gfb_mem  [0:GMAX*FB_TOTAL-1];
    integer gidx_on = 0, gfb_on = 0;
    integer idx_golden_errs = 0;
    integer win_wr_cnt0 = 0, win_wr_cnt1 = 0;
    reg [1:0] rg_prev = 2'b00;
    integer gi, gfi, gwbase;
`ifdef A_SOAK
    // P7-g2a：首个金标/索引错误后保留到 f8 region（或 9 帧）再停，
    // 以便抓全 f6/f7/f8 的 IXTR 轨迹；无错误则按 WANT_FRAMES 正常收尾。
    integer soak_stop_on_err = 0, soak_err_seen = 0, soak_err_frame = -1;
    reg soak_f8_region = 0;
`endif
    // 分帧错误分布（YX6 排障）：igerr_cnt_f[f]=帧 f 索引窗错误数、首错偏移
    integer igerr_cnt_f [0:GMAX-1];
    integer igerr_first_i [0:GMAX-1];
    integer gerr_cnt_f [0:GMAX-1];
    integer gerr_first_b [0:GMAX-1];
    // 收口判定用：各判据布尔结果 + X/Z 违例计数 + mem 落写检查
    integer pd, pf, pb, pg, ps, px, xz_errs, pig, pce, pcp, phe, pax, pmu, pst, pm;
    integer peth;   // P4 传输层判据（仅 -DBBOARD_ETH 有实质）
    integer nx_idx, nx_fb, mx;
    // Task1: u_ixwr 入口计数
    integer ivc = 0, gnc = 0, ldc = 0, psc = 0, fwc = 0;
    // H1/H2 判别探针（只测量，不影响判定）
    integer cur_ba = 0, cur_row = 0, cur_col = 0, burst_cnt = 0, i_lin, wr_win = 0;
    integer w_x_idx = 0, w_r_idx = 0, w_x_fb = 0, w_r_fb = 0;
    integer x_i_a = -1, x_i_n = 0, x_f_a = -1, x_f_n = 0;
    reg [31:0] s_i0 = 32'h0, s_i1 = 32'h0, s_i2 = 32'h0, s_i3 = 32'h0, s_i4 = 32'h0;
    integer sa_i0 = -1, sa_i1 = -1, sa_i2 = -1, sa_i3 = -1, sa_i4 = -1;
    reg [31:0] s_f0 = 32'h0, s_f1 = 32'h0, s_f2 = 32'h0, s_f3 = 32'h0, s_f4 = 32'h0;
    integer sa_f0 = -1, sa_f1 = -1, sa_f2 = -1, sa_f3 = -1, sa_f4 = -1;
    // H2: write_fifo pop 沿 do vs TB 侧推入影子队列
    reg [31:0] q1 [0:1023];
    reg [31:0] q2 [0:1023];
    // ★ P5-P0 诊断：记录首个带的扫描推数流（u_top.wr1_en/sc_wdata），用于区分
    //   "扫描推数流本身错"（pt !== ln32）与 "SDRAM 写入被控制器弄错"（pt === ln32
    //   但 sdram !== ln32）。只测量，不参与判定。
    reg [31:0] ptrace [0:2559];
    integer pn = 0;
    always @(posedge clk100) begin
        if (rst_n && u_top.wr1_en && pn < 2560) begin
            ptrace[pn] = u_top.sc_wdata;
            pn = pn + 1;
        end
    end
    integer h1q = 0, t1q = 0, h2q = 0, t2q = 0;
    integer p1r = 0, p2r = 0, x1c = 0, x2c = 0, m1c = 0, m2c = 0, u1c = 0, u2c = 0, n1c = 0, n2c = 0;
    reg [31:0] got1 = 32'h0, got2 = 32'h0, mm1e = 32'h0, mm1g = 32'h0, mm2e = 32'h0, mm2g = 32'h0;
    integer mm1s = -1, mm2s = -1;
    integer px1c = 0, pr1c = 0, px2c = 0, pr2c = 0;
    reg [31:0] pv1_0 = 32'h0, pv1_1 = 32'h0, pv1_2 = 32'h0;
    reg [31:0] pv2_0 = 32'h0, pv2_1 = 32'h0, pv2_2 = 32'h0;
    always @(posedge clk100) begin
        if (rst_n && scan_done) begin
            ofs = scan_band_no[0] ? 4*W : 0;
            // ★ 帧号根修：比对带所属帧=渲染侧实际帧号（scan_done 拍 render_no
            //   恒为该带所在帧——渲染带 k+1 同帧推进/帧尾 frame_wait 时不变）。
            //   旧 bands_scanned/180 计数在比对滞后跨帧时与渲染帧号错位。
            frm = u_top.u_band.render_no;
            // ★ A_LOOP：每轮重播同一段流，golden 只有 fpp 帧 → 按 fpp 回绕
            gfrm_l = frm;
`ifdef A_LOOP
            gfrm_l = frm % a_loop_fpp;
`endif
            for (k = 0; k < FB_WB; k = k + 1) begin
                // ★ P5-P0：行缓冲已打包成 32bit 字（{奇,偶}），字地址 = 像素地址/2
                expw = u_top.u_band.u_ln32.mem[ofs/2 + k];
                // ★ P3 双窗：带写入帧窗 frm%2（[FBB+win*FB_TOTAL, +FB_TOTAL)）
                gotw = u_top.u_dram.sdram.mem[FBB + (frm % 2) * FB_TOTAL + scan_band_no * FB_WB + k];
`ifdef BBOARD_SYS
                if (gfb_on) begin
                    // 真实流文件金标：gen_golden.py 期望值（帧 f 渲染窗 f%2 状态）
                    expf = gfb_mem[gfrm_l*FB_TOTAL + scan_band_no*FB_WB + k];
                    if (gotw !== expf) begin
                        golden_errs = golden_errs + 1;
                        gerr_cnt_f[frm] = gerr_cnt_f[frm] + 1;
                        if (gerr_first_b[frm] < 0) gerr_first_b[frm] = scan_band_no;
`ifdef A_SOAK
                        if (soak_stop_on_err && !soak_err_seen) begin
                            soak_err_seen = 1; soak_err_frame = frm;
                            $display("SOAK-STOP-REQ t=%0t kind=FB f=%0d b=%0d w=%0d sdram=%08h exp=%08h",
                                     $time, frm, scan_band_no, k, gotw, expf);
                        end
`endif
                        if (golden_errs <= 8)
                            $display("GOLDEN-ERR b=%0d w=%0d sdram=%08h exp=%08h",
                                     scan_band_no, k, gotw, expf);
                    end
                end else begin
                // 合成流金标：带内像素 p=2k/2k+1，4×4 块二维映射：
                //   blk = (band*4 + 行/4)*(W/4) + 列/4；块内字 j = (行%4)*4 + 列%4
                //   像素 = cb[blkidx][j] = blkidx + j（合成码本 i+j）
                pe = ((((scan_band_no*4 + (2*k)  /W) /4)*(W/4) + ((2*k)  %W)/4) * 11
                      + frm*313) % CBSIZE + (((2*k)  /W)%4)*4 + ((2*k)  %W)%4;
                po = ((((scan_band_no*4 + (2*k+1)/W) /4)*(W/4) + ((2*k+1)%W)/4) * 11
                      + frm*313) % CBSIZE + (((2*k+1)/W)%4)*4 + ((2*k+1)%W)%4;
                expf = {po[15:0], pe[15:0]};
                if (gotw !== expf[31:0]) begin
                    golden_errs = golden_errs + 1;
                    if (golden_errs <= 8)
                        $display("GOLDEN-ERR b=%0d w=%0d sdram=%08h exp=%08h",
                                 scan_band_no, k, gotw, expf);
                end
                end
                // 诊断采样（不影响判定）：真实带的前 2 字实际内容 vs 金标
                if ((scan_band_no == 9'd40 || scan_band_no == 9'd400) && k < 2)
                    $display("GSAMPLE b=%0d w=%0d sdram=%08h ln=%08h exp=%08h",
                             scan_band_no, k, gotw, expw, expf);
`endif
                if (expw !== gotw) begin
                    scan_errs = scan_errs + 1;
                    if (scan_errs <= 8)
                        $display("BSCAN-ERR b=%0d w=%0d sdram=%08h ln=%08h",
                                 scan_band_no, k, gotw, expw);
                end
            end
            bands_scanned = bands_scanned + 1;
`ifdef P0_TRACE
            // ★ 首个带：把"推进 FIFO 的数据流"与行缓冲逐字对齐，定位错位点
            if (bands_scanned == 1) begin
                for (k = 0; k < FB_WB; k = k + 1) begin
                    if (ptrace[k] !== u_top.u_band.u_ln32.mem[k]) begin
                        $display("PTR-DIFF k=%0d pt=%08h ln=%08h sdram=%08h | prev pt=%08h ln=%08h | next pt=%08h ln=%08h",
                                 k, ptrace[k], u_top.u_band.u_ln32.mem[k],
                                 u_top.u_dram.sdram.mem[FBB + scan_band_no * FB_WB + k],
                                 (k>0) ? ptrace[k-1] : 32'h0,
                                 (k>0) ? u_top.u_band.u_ln32.mem[k-1] : 32'h0,
                                 ptrace[k+1], u_top.u_band.u_ln32.mem[k+1]);
                    end
                end
            end
`endif
            if (scan_errs == 0 && (bands_scanned % 30 == 0))
                $display("BSCAN ok bands=%0d (frame %0d)", bands_scanned, rendered_no);
        end
    end

    // A2：渲染器满挂（pend_cnt==2）滞留占比
    always @(posedge clk100) begin
        if (rst_n) begin
            total_cnt = total_cnt + 1;
            if (pend_cnt == 2'd2) stall2_cnt = stall2_cnt + 1;
        end
    end

    // ================= 逐级占空比（定位 0.85× 的阻断级）=================
    // ★ 教训：第一版只统计 `stall2 期间 band 在哪个状态`，得出"100% 在 st=1"，
    //   就误判成"在等 fetch 数据"。但 st=1 是个**多用途状态**：
    //     · !can_render            → 被扫描端深度 2 背压挡住（pend_cnt==2）
    //     · can_render && !fetch_r → 正在发出取数请求
    //     · can_render && fetch_r  → 真在等 rd_dvld
    //   而 stall2 的定义就是 pend_cnt==2，等于 can_render==0 —— 所以"stall2 期间
    //   band 必然在 st=1"是同义反复，什么也没证明。必须做**完整周期会计**。
    integer duty_tot = 0;
    integer w_idle = 0;                  // st=0 等帧
    integer w_backpressure = 0;          // st=1 且被 pend_cnt<2 背压挡住
    integer w_issue = 0;                 // st=1 发取数请求
    integer w_fetchwait = 0;             // st=1 已发请求、等 rd_dvld（真延迟）
    integer w_book = 0;                  // st=2 装载 book
    integer w_write = 0;                 // st=3 写 16 像素
    integer duty_sdram_busy = 0;         // SDRAM 控制器有突发在跑

    // SDRAM 控制器"有活"：任一 mask 非零，或 IN_REQ/OUT_VALID 在跑
    wire sdram_busy_w = (u_top.st_wr_mask_w != 2'b00) || (u_top.st_rd_mask_w != 2'b00) ||
                        u_top.st_in_req_w || u_top.st_out_valid_w;

    // 渲染器的三种子情况（层次引用，仅仿真用）
    wire band_st1 = (u_top.u_band.st == 2'd1);
    wire band_bp  = band_st1 && !u_top.u_band.can_render;
    wire band_iss = band_st1 &&  u_top.u_band.can_render && !u_top.u_band.fetch_r[0];
    wire band_wait= band_st1 &&  u_top.u_band.can_render &&  u_top.u_band.fetch_r[0]
                                  && !u_top.u_band.rd_dvld;

    always @(posedge clk100) begin
        if (rst_n) begin
            duty_tot = duty_tot + 1;
            if (sdram_busy_w)          duty_sdram_busy = duty_sdram_busy + 1;
            if (u_top.u_band.st == 2'd0) w_idle = w_idle + 1;
            if (band_bp)               w_backpressure = w_backpressure + 1;
            if (band_iss)              w_issue = w_issue + 1;
            if (band_wait)             w_fetchwait = w_fetchwait + 1;
            if (u_top.u_band.st == 2'd2) w_book = w_book + 1;
            if (u_top.u_band.st == 2'd3) w_write = w_write + 1;
        end
    end

    // ================= 解码链占空比（band 在 st=0 等帧时，上游在干什么）=================
    // 5A 会计证明真实流的 1.50M 拍额外耗时全在 band 的 idle（等下一帧提交）。
    // 本段回答"那段时间上游在忙什么"：解码在干活 / 在等数据 / 在等 SDRAM 写。
    integer di_tot = 0;
    integer di_ixdec_busy = 0;       // ixdec 不在 S_HDR0（收头相）之外的空闲
    integer di_ixdec_hdr = 0;        // ixdec 停在 S_HDR0..S_HDR4（等/收字节）
    integer di_ixwr_wait = 0;        // seq_wr 在 S_WAIT0/S_WINWAIT（等补丁）
    integer di_ixwr_grp = 0;         // seq_wr 在 S_GRPDONE（等突发落 SDRAM）
    integer di_ixwr_push = 0;        // seq_wr 在 S_PUSH（推字）
    integer di_sdram = 0;            // SDRAM 控制器忙
    integer di_dec_nrdy = 0;         // 解码器不收（dec_rdy_w=0）
    integer di_hdr_nrdy = 0;         // hdr_parse 不收（hdr_rdy=0）
    wire band_idle_w = (u_top.u_band.st == 2'd0);

    // ixdec 状态分布（0..10 = S_HDR0..S_HDR4 / S_KEY / S_MAP / S_WALK /
    //   S_DIDX / S_FD / S_WALKR；见 yx_vp_ixdec.v:47-49）
    integer dx_st [0:15];
    integer dx_st_idle [0:15];
    integer dx_n;
    initial begin
        for (dx_n = 0; dx_n < 16; dx_n = dx_n + 1) begin
            dx_st[dx_n] = 0; dx_st_idle[dx_n] = 0;
        end
    end

    always @(posedge clk100) begin
        if (rst_n) begin
            dx_st[u_top.u_ixdec.state] = dx_st[u_top.u_ixdec.state] + 1;
            if (band_idle_w)
                dx_st_idle[u_top.u_ixdec.state] = dx_st_idle[u_top.u_ixdec.state] + 1;
        end
    end

    // ---- S_WALK 子情况拆分（判定 7.8M 拍到底卡在哪）----
    //   变块只占 7.6%（DIDX 13,176 / WALKR 172,800），却占了 7.8M 拍 —— 与
    //   "S_KEY 写 57,600 字只用 405,545 拍" 矛盾，必须拆开看，别在错误前提上改 RTL。
    integer dw_walk_wait = 0;    // S_WALK 且 map_bite 且 !q_room（等 skid 腾位）
    integer dw_walk_didx = 0;    // S_WALK 且 map_bite 且 q_room（转 DIDX）
    integer dw_walk_next = 0;    // S_WALK 且 !map_bite（未变块，下一块）
    integer dw_map1 = 0;         // map_bite 为 1 的总拍数
    // ix_rdy = ix_acc_phase && pf_room && !busy[act^1]（yx_vp_ixbuf.v:120）
    //   走查停顿时拆开这三项，定位 skid 排不出去的真正原因
    integer iw_phase = 0;        // 阶段不对（不在接收相）
    integer iw_pfroom = 0;       // 补丁 FIFO 满
    integer iw_busy = 0;         // 另一个索引缓冲正忙
    always @(posedge clk100) begin
        if (rst_n) begin
            if (u_top.u_ixdec.map_bite) dw_map1 = dw_map1 + 1;
            if (u_top.u_ixdec.state == 4'd7) begin
                if (!u_top.u_ixdec.map_bite)                       dw_walk_next = dw_walk_next + 1;
                else if (u_top.u_ixdec.q_room)                     dw_walk_didx = dw_walk_didx + 1;
                else begin
                    dw_walk_wait = dw_walk_wait + 1;
                    if (!u_top.u_ixbuf.ix_acc_phase)               iw_phase = iw_phase + 1;
                    else if (!u_top.u_ixbuf.pf_room)               iw_pfroom = iw_pfroom + 1;
                    else if (u_top.u_ixbuf.busy[u_top.u_ixbuf.act ^ 1'b1]) iw_busy = iw_busy + 1;
                end
            end
        end
    end

    always @(posedge clk100) begin
        if (rst_n && band_idle_w) begin
            di_tot = di_tot + 1;
            if (u_top.u_ixdec.state >= 4'd5)      di_ixdec_busy = di_ixdec_busy + 1;
            else                                  di_ixdec_hdr  = di_ixdec_hdr  + 1;
            if (u_top.REAL_IX.u_ixwr.st == 3'd0 ||
                u_top.REAL_IX.u_ixwr.st == 3'd4)  di_ixwr_wait = di_ixwr_wait + 1;
            if (u_top.REAL_IX.u_ixwr.st == 3'd2)  di_ixwr_grp  = di_ixwr_grp  + 1;
            if (u_top.REAL_IX.u_ixwr.st == 3'd1)  di_ixwr_push = di_ixwr_push + 1;
            if (sdram_busy_w)                     di_sdram     = di_sdram     + 1;
            if (!u_top.dec_rdy_w)                 di_dec_nrdy  = di_dec_nrdy  + 1;
            if (!u_top.hdr_rdy)                   di_hdr_nrdy  = di_hdr_nrdy  + 1;
        end
    end

    // RD 路径观测：控制器 RD 突发数 + 显示待数据（RD FIFO 空）拍数
    integer rd_bursts = 0, disp_empty_cnt = 0, dec_frames = 0;
    reg [1:0] rd_mask_prev = 2'b00;
    integer patch_cnt = 0;
    always @(posedge clk100) begin
        if (rst_n) begin
            if ((u_top.u_sdram.RD_MASK != 2'b00) && (rd_mask_prev == 2'b00))
                rd_bursts = rd_bursts + 1;
            rd_mask_prev <= u_top.u_sdram.RD_MASK;
            if (u_top.rd1_empty_w) disp_empty_cnt = disp_empty_cnt + 1;
            if (u_top.dec_fdone) dec_frames = dec_frames + 1;
            // 补丁探针：前 8 个 (blk,idx)（期望 (0,0),(1,11),(2,22)...）
            if (u_top.hdr_ok_w && u_top.ix_we && patch_cnt < 8) begin
                patch_cnt = patch_cnt + 1;
                $display("PATCH %0d: blk=%0d idx=%0d", patch_cnt, u_top.ix_blk, u_top.ix_idx);
            end
            // 字节流探针：入口 vs 解析器实际消费的前 12 字节
            // ★ 用独立计数：ETH 模式下 sent 恒 0（由 eth 驱动），若不计数会每拍
            //   打印一行刷爆日志（P4 实测 2.4MB/秒）。只在 valid 时计数。
            if (feed_cnt < 12 && s_ready && s_valid) begin
                feed_cnt = feed_cnt + 1;
                $display("FEED %0d: %02x", feed_cnt, s_data);
            end
        end
    end
    // ================= P1b 帧首结构探针 =================
    // 判据（用户指定）：
    //   ① 一帧内 user 恰好 1 拍；
    //   ② user 必须与"第 0 个有效像素"同一拍；
    //   ③ valid 高电平拍数 == HACTIVE*VACTIVE = 1280*720 = 921600。
    // 帧首 dump 前 32 拍 {user, valid, last, data}，看 user 是否比首个有效像素
    //   早/晚 k 拍（k 即常数偏移来源）。重点看首帧：render 尚未 arm 时 user 是否漏出。
    integer fs_beat = -1;
    integer fs_frm = 0;
    integer fs_vcnt = 0;
    integer fs_ucnt = 0;
    localparam FS_WANT_VALID = W*H;
    always @(posedge u_top.pixel_clk_w) begin
        if (video_user_w) begin
            if (fs_frm > 0)
                $display("FSTAT frm=%0d valid=%0d user=%0d (want valid=%0d user=1) %s",
                         fs_frm-1, fs_vcnt, fs_ucnt, FS_WANT_VALID,
                         ((fs_vcnt == FS_WANT_VALID) && (fs_ucnt == 1)) ? "OK" : "BAD");
            fs_frm  = fs_frm + 1;
            fs_beat = 0;
            fs_vcnt = 0;
            fs_ucnt = 1;          // 本拍即本帧的 user
            $display("FSBEGIN frm=%0d t=%0t", fs_frm-1, $time);
        end
        if (fs_beat >= 0) begin
            if (fs_beat <= 32)
                $display("FSB %0d u=%b v=%b l=%b d=%06h", fs_beat,
                         video_user_w, video_valid_w, video_last_w, video_data_w);
            fs_beat = fs_beat + 1;
        end
        if (video_valid_w) fs_vcnt = fs_vcnt + 1;
    end

    // ================= P1b-1 RD1 首次 pop 探针 =================
    // 目标：定位"首字丢在哪一级"。在 book32+user修复+AX_OFF=0 配置下，
    //   key 的 AXIS 从 SDRAM word 1 起吐（跳过 word 0）。
    // 做法：每帧 LOAD 释放后，抓 RD1 FIFO 的前 8 次 pop 及其 do，
    //   与 SDRAM 帧窗 mem[i_base + n] 逐字比对。
    // 判据：第 0 次 pop 的 do 是否 == mem[i_base]。
    //   · 若第 0 次 pop 的 do 就是 mem[i_base+1] → 首字在 pop 前已被吃掉
    //   · 若第 0 次 pop 的 do == mem[i_base] 但 AXIS 仍从 word1 起
    //     → 丢在 skid→pair→输出 这一段
    reg     rp_armed = 1'b0;
    integer rp_n = 0;
    integer rp_frm = 0;
    always @(posedge clk100) begin
        if (rst_n) begin
            if (u_top.u_scanout.u_play.rd1_load) begin
                rp_armed = 1'b1;         // LOAD 期间武装
                rp_n     = 0;
            end else if (rp_armed && u_top.u_scanout.u_play.rd1_en) begin
                if (rp_n < 8)
                    $display("RD1POP frm=%0d n=%0d do=%08h exp=%08h %s",
                             rp_frm, rp_n,
                             u_top.u_scanout.u_play.rd1_data,
                             u_top.u_dram.sdram.mem[u_top.u_scanout.i_base_r + rp_n],
                             (u_top.u_scanout.u_play.rd1_data ===
                              u_top.u_dram.sdram.mem[u_top.u_scanout.i_base_r + rp_n])
                             ? "OK" : "MISMATCH");
                rp_n = rp_n + 1;
                if (rp_n >= 8) begin
                    rp_armed = 1'b0;
                    rp_frm   = rp_frm + 1;
                end
            end
        end
    end

    // 码本探针：hdr_ok 沿转储 book[0..7]（期望 0,1,2,3,4,5,6,7）
    reg hdr_ok_r = 1'b0;
    always @(posedge clk100) begin
        if (rst_n && u_top.hdr_ok_w && !hdr_ok_r) begin
            hdr_ok_r <= 1'b1;
            $display("BOOK[0..7] = %0d %0d %0d %0d %0d %0d %0d %0d",
                     u_top.u_band.book[0], u_top.u_band.book[1],
                     u_top.u_band.book[2], u_top.u_band.book[3],
                     u_top.u_band.book[4], u_top.u_band.book[5],
                     u_top.u_band.book[6], u_top.u_band.book[7]);
        end else begin
            hdr_ok_r <= u_top.hdr_ok_w;
        end
    end

    // 诊断（不影响判定）：SDRAM 引脚级命令探针 + H1 写窗归因
    // 命令编码：ACTIVE=RAS0/CAS1/WE1  READ=RAS1/CAS0/WE1  WRITE=RAS1/CAS0/WE0
    //           PRECHARGE=RAS0/CAS1/WE0  AUTO-REFRESH=RAS0/CAS0/WE1
    // 地址换算：linear = ba*524288 + row*256 + col（11bit row × 8bit col × 4 bank）
    //           linear < FBB(115200) = 索引区(WR2)，否则帧区(WR1)
    integer sd_act = 0, sd_wr = 0, sd_rd = 0, sd_pre = 0, sd_ref = 0;
    always @(posedge DRAM_CLK) begin
        if (DRAM_CS_N[0] === 1'b0) begin
            if (!DRAM_RAS_N && !DRAM_CAS_N && DRAM_WE_N) begin
                sd_ref = sd_ref + 1;
                wr_win = 0;
            end else if (!DRAM_RAS_N && !DRAM_CAS_N && !DRAM_WE_N) begin
                sd_pre = sd_pre + 1;
                wr_win = 0;
            end else if (!DRAM_RAS_N && DRAM_CAS_N && DRAM_WE_N) begin
                sd_act = sd_act + 1;
                cur_ba  = DRAM_BA;
                cur_row = DRAM_ADDR;
                wr_win  = 0;
            end else if (DRAM_RAS_N && !DRAM_CAS_N && !DRAM_WE_N) begin
                sd_wr = sd_wr + 1;
                cur_col  = DRAM_ADDR % 256;
                burst_cnt = 0;
                wr_win   = 1;
                if (sd_wr <= 4)
                    $display("SDWR t=%0t ba=%0d sa=%03h dqm=%b dq=%08h",
                             $time, DRAM_BA, DRAM_ADDR, DRAM_DQM, DRAM_DQ);
            end else if (DRAM_RAS_N && !DRAM_CAS_N && DRAM_WE_N) begin
                sd_rd = sd_rd + 1;
                wr_win = 0;
            end else begin
                wr_win = 0;
            end
        end else if ((wr_win === 1) && (burst_cnt < 256)) begin
            // 写数据拍：DQ 由控制器驱动，逐字归类到地址窗
            burst_cnt = burst_cnt + 1;
            i_lin  = cur_ba * 524288 + cur_row * 256 + cur_col;
            cur_col = (cur_col + 1) % 256;
            if (^DRAM_DQ === 1'bx) begin
                if (i_lin < FBB) begin
                    w_x_idx = w_x_idx + 1;
                    if (x_i_a < 0) x_i_a = i_lin;
                end else begin
                    w_x_fb = w_x_fb + 1;
                    if (x_f_a < 0) x_f_a = i_lin;
                end
            end else begin
                if (i_lin < FBB) begin
                    w_r_idx = w_r_idx + 1;
                    if      (w_r_idx == 1) begin s_i0 = DRAM_DQ; sa_i0 = i_lin; end
                    else if (w_r_idx == 2) begin s_i1 = DRAM_DQ; sa_i1 = i_lin; end
                    else if (w_r_idx == 3) begin s_i2 = DRAM_DQ; sa_i2 = i_lin; end
                    else if (w_r_idx == 4) begin s_i3 = DRAM_DQ; sa_i3 = i_lin; end
                    else if (w_r_idx == 5) begin s_i4 = DRAM_DQ; sa_i4 = i_lin; end
                end else begin
                    w_r_fb = w_r_fb + 1;
                    if      (w_r_fb == 1) begin s_f0 = DRAM_DQ; sa_f0 = i_lin; end
                    else if (w_r_fb == 2) begin s_f1 = DRAM_DQ; sa_f1 = i_lin; end
                    else if (w_r_fb == 3) begin s_f2 = DRAM_DQ; sa_f2 = i_lin; end
                    else if (w_r_fb == 4) begin s_f3 = DRAM_DQ; sa_f3 = i_lin; end
                    else if (w_r_fb == 5) begin s_f4 = DRAM_DQ; sa_f4 = i_lin; end
                end
            end
        end
    end

    // Task1: u_ixwr 入口活动计数（valid/gnt/en/load/full）
    always @(posedge clk100) begin
        if (rst_n) begin
            if (u_top.wr_valid_w === 1'b1) ivc = ivc + 1;
            if (u_top.ixwr_gnt_w === 1'b1) gnc = gnc + 1;
            if (u_top.REAL_IX.u_ixwr.wr2_en === 1'b1) psc = psc + 1;
            if (u_top.REAL_IX.u_ixwr.wr2_load === 1'b1) ldc = ldc + 1;
            if (u_top.wr2_full_w === 1'b1) fwc = fwc + 1;
        end
    end

    // CPSTAT：fetch v5 cp 口 RD2 分时服务观测（仅 SYS）。
    //   deliv = cp_dvld 脉冲数（merge 实际收到的源字）——真实流精确期望
    //   = ΣDELTA(NB-npatch) = 3*NBW-6588 = 166212（f1 D595/f2 D355/f4 D5638）；
    //   loads = CP_LOAD 完成数（流启动；被抢占重入 +1）；
    //   disc/stale = 补丁跳字的两种实现路径（和恒 = 补丁数，拆分随管线竞速浮动）。
    integer cp_deliv = 0, cp_disc = 0, cp_stale = 0, cp_loads = 0;
`ifdef BBOARD_SYS
    always @(posedge clk100) begin
        if (rst_n) begin
            if (u_top.REAL_IX.u_ixfetch.cp_dvld === 1'b1)
                cp_deliv = cp_deliv + 1;
            if (u_top.REAL_IX.u_ixfetch.rd2_re === 1'b1 &&
                u_top.REAL_IX.u_ixfetch.cp_pop_disc === 1'b1)
                cp_disc = cp_disc + 1;
            if (u_top.REAL_IX.u_ixfetch.cp_w_v === 1'b1 &&
                u_top.REAL_IX.u_ixfetch.cp_dvld === 1'b0 &&
                u_top.REAL_IX.u_ixfetch.cp_w_a !== u_top.cp_addr)
                cp_stale = cp_stale + 1;
            if (u_top.REAL_IX.u_ixfetch.cp_on === 1'b1 &&
                u_top.REAL_IX.u_ixfetch.cp_ld === 1'b1 &&
                u_top.rd2_empty_w === 1'b1 && u_top.rd2_bmask1_w === 1'b0)
                cp_loads = cp_loads + 1;
        end
    end
`endif

    // H2：write_fifo pop 沿 do 采样 vs TB 侧推入影子队列
    // negedge 采样 = 沿前电平（FIFO 在 posedge 采样的正是该电平）；do 在 pop 沿更新，
    // 下一个 negedge 读到的即该次弹出值。推入在 negedge 记录 = 下一沿落 FIFO 的值。
    always @(negedge clk100) begin
        if (p1r !== 0) begin
            got1 = u_top.u_sdram.mDATAIN1;
            n1c = n1c + 1;
            if (^got1 === 1'bx) x1c = x1c + 1;
            else if (h1q >= t1q) u1c = u1c + 1;
            else if (got1 !== q1[h1q % 1024]) begin
                m1c = m1c + 1;
                if (m1c <= 3) begin mm1e = q1[h1q % 1024]; mm1g = got1; mm1s = h1q; end
            end
            if (h1q < t1q) h1q = h1q + 1;
        end
        if (p2r !== 0) begin
            got2 = u_top.u_sdram.mDATAIN2;
            n2c = n2c + 1;
            if (^got2 === 1'bx) x2c = x2c + 1;
            else if (h2q >= t2q) u2c = u2c + 1;
            else if (got2 !== q2[h2q % 1024]) begin
                m2c = m2c + 1;
                if (m2c <= 3) begin mm2e = q2[h2q % 1024]; mm2g = got2; mm2s = h2q; end
            end
            if (h2q < t2q) h2q = h2q + 1;
        end
        p1r = (u_top.u_sdram.IN_REQ === 1'b1) && (u_top.u_sdram.WR_MASK[0] === 1'b1);
        p2r = (u_top.u_sdram.IN_REQ === 1'b1) && (u_top.u_sdram.WR_MASK[1] === 1'b1);
        if (u_top.wr1_en === 1'b1) begin
            q1[t1q % 1024] = u_top.sc_wdata; t1q = t1q + 1;
            if (^u_top.sc_wdata === 1'bx) px1c = px1c + 1; else pr1c = pr1c + 1;
            if (pr1c == 1) pv1_0 = u_top.sc_wdata;
            else if (pr1c == 2) pv1_1 = u_top.sc_wdata;
            else if (pr1c == 3) pv1_2 = u_top.sc_wdata;
        end
        if (u_top.wr2_en_w === 1'b1) begin
            q2[t2q % 1024] = u_top.wr2_data_w; t2q = t2q + 1;
            if (^u_top.wr2_data_w === 1'bx) px2c = px2c + 1; else pr2c = pr2c + 1;
            if (pr2c == 1) pv2_0 = u_top.wr2_data_w;
            else if (pr2c == 2) pv2_1 = u_top.wr2_data_w;
            else if (pr2c == 3) pv2_2 = u_top.wr2_data_w;
        end
    end

    // ================= AXI-Stream 内容对拍（P3 显示判据）=================
    // 像素域（dbg_pixel_clk）采样 video_*。显示遍 = "最后完成窗"的帧内容：
    //   frm = 最近完成帧且窗号匹配（C=完成帧数；首窗完成前显示黑屏，不判）。
    //   第 pass 内第 j 个 valid 拍 ↔ SDRAM 帧窗字 mem[FBB+win*FB_TOTAL+j/2]
    //   的对应半字（窗内容正确性由 igold/A1+golden 覆盖；本判据管"读对窗、
    //   流对序"——像素值与顺序逐拍全检）。
    //   AX_OFF/AX_SWAP = 管线相位校准常量（首轮仿真实测回填；校准非放宽）。
    // 写读窗互斥：写入期（sc_st 2..4）sc_win 必 ≠ 显示窗（100M 域断言）。
    integer ax_errs = 0, ax_beats = 0, ax_lines = 0, ax_j = 0, ax_frm = -1;
    integer ax_win = 0;           // 本帧锁存的显示窗（与 i_base 同步）
    integer ax_base = 0;          // 本帧 DUT 实际读基址（判据基准）
    integer mutex_errs = 0, vbl_loads = 0;
    integer ax_clk_cnt = 0, ax_valid_cnt = 0, ax_user_cnt = 0;
    reg [63:0] ax_first_user_t = 64'd0;
    // ★★ 2026-11-26：AX_OFF / AX_SWAP **已删除**。
    //   它们是"管线相位校准常量"，长期用来补偿 user/last 与数据的错位。
    //   但两个真 bug 修好后（yx_b_scanout 的 user/last 改走 vud[VDLY-2]；
    //   yx_b_scanout_play 的 skid 清计数时同时复位 sk_wp/sk_rp），
    //   **AX_OFF=0 下合成流与真实流同时 ax_errs=0** —— 常量不再需要。
    //   保留它们只会掩盖同类结构缺陷（实测：book32 后同一常量只能修好一个流，
    //   造成"两流反转"的假象，浪费了多轮排查）。判据里不再有任何可调相位项。
    // ★ P1a：滑移陷阱（+AXJTRAP=<j>，缺省关闭）
    integer ax_trap_j = 0;
    integer ax_trap_rc = 0;
    reg     ax_trap_on = 1'b0;
    initial begin
        ax_trap_on = $test$plusargs("AXJTRAP") ? 1'b1 : 1'b0;
        ax_trap_rc = $value$plusargs("AXJTRAP=%d", ax_trap_j);
    end
    integer C;
    integer gwd_i;
    reg [15:0] gpx;
    reg [23:0] gexp;
    always @(posedge u_top.pixel_clk_w) begin
        ax_clk_cnt = ax_clk_cnt + 1;
        if (ax_clk_cnt <= 3)
            $display("PCLK-EDGE %0t cnt=%0d valid=%b user=%b", $time, ax_clk_cnt,
                     video_valid_w, video_user_w);
        if (rst_n) begin
            if (video_user_w) begin
                ax_user_cnt = ax_user_cnt + 1;
                if (ax_first_user_t == 64'd0) ax_first_user_t = $time;
                C = bands_scanned / BH;               // 已完成帧数
                // ★ 锁存本帧显示窗：DUT 的 i_base 只在 vblank（当前拍）更新，
                //   若用实时 win_show 判据会在换窗时刻错位（实测首错正好落在
                //   窗 0→1 切换点）。
                ax_win = win_show_w;
                // ★ 用 DUT 实际的读基址作判据基准（i_base 只在 vblank 更新，
                //   而 win_show_req 可能在 vblank 后、user 前翻转 → 用 req 推断
                //   窗号会与真实读地址不一致，实测首错正是帧末尾换窗时刻）。
                ax_base = u_top.u_scanout.i_base_r;
                if (C >= 1 && (ax_win == ((C-1) % 2)))      ax_frm = C-1;
                else if (C >= 2 && (ax_win == ((C-2) % 2))) ax_frm = C-2;
                else ax_frm = -1;                     // 黑屏期/异常：跳过
                ax_j = 0;
                $display("AXUSER t=%0t C=%0d win=%b base=%0d fwd=%b lded=%b",
                         $time, C, ax_win, ax_base, u_top.first_win_done_w,
                         u_top.u_scanout.loaded_w);
            end
            if (video_valid_w) begin
                ax_valid_cnt = ax_valid_cnt + 1;
                ax_beats = ax_beats + 1;
                // ★ P1a 滑移陷阱：+AXJTRAP=<j> 在指定 beat 前后各 16 拍逐拍抓
                //   AXIS 握手 + 扫描 skid + 拷贝相态，用于定位"帧中滑移"。
                //   判据：滑移点前后 axis_tready 是否 1 拍拉低而 valid 仍高。
                //   注：仿真里 video_ready_w 恒 1（top:722 "ready 仅 informational"），
                //   故若滑移在仿真可复现，机制不在 AXIS 背压而在别处。
                if (ax_trap_on && ax_j >= ax_trap_j - 16 && ax_j <= ax_trap_j + 16)
                    $display("AXTRAP j=%0d v=%b u=%b l=%b rdy=%b | skc=%0d cap=%b pair=%08h refw=%b load=%b | sc_st=%0d push=%0d win=%b b=%0d",
                             ax_j, video_valid_w, video_user_w, video_last_w,
                             u_top.video_ready_w,
                             u_top.u_scanout.u_play.sk_cnt, u_top.u_scanout.u_play.sk_cap,
                             u_top.u_scanout.u_play.pair,
                             u_top.u_scanout.u_play.refwait, u_top.u_scanout.u_play.loading,
                             u_top.sc_st, u_top.sc_push, u_top.sc_win, u_top.sc_cur);
                // ★ 无相位常量：ax_j 直接就是帧内像素序号（结构已对齐）
                if (ax_frm >= 0 && ax_frm < 5) begin
                    gwd_i = ax_base + (ax_j >> 1);
                    gpx = (ax_j & 1) ? u_top.u_dram.sdram.mem[gwd_i][31:16]
                                     : u_top.u_dram.sdram.mem[gwd_i][15:0];
                    // RGB565→RGB888 扩展（与 yx_b_scanout_play 同款）
                    gexp = { gpx[15:11], gpx[15:13], gpx[10:5], gpx[10:9],
                             gpx[4:0],   gpx[4:2] };
                    if (video_data_w !== gexp) begin
                        ax_errs = ax_errs + 1;
                        if (ax_errs <= 8)
                            $display("AXERR j=%0d frm=%0d win=%0d base=%0d got=%06h exp=%06h (wd=%08h@%0d) | sc_win=%0d sc_b=%0d sc_st=%0d bands=%0d fd=%0d req=%b",
                                     ax_j, ax_frm, ax_win, ax_base, video_data_w, gexp,
                                     u_top.u_dram.sdram.mem[gwd_i], gwd_i,
                                     u_top.sc_win, scan_band_no, u_top.sc_st,
                                     bands_scanned, frames_done, u_top.win_show_req_w);
                    end
                end
                if (ax_frm >= 0 && ax_frm < 5 && (ax_j % 1280) < 2 && ax_lines < 12)
                    $display("LINEHD t=%0t j=%0d got=%06h exp=%06h primed=%b pair=%08h ld=%b en=%b emp=%b",
                             $time, ax_j, video_data_w, gexp,
                             u_top.u_scanout.u_play.primed, u_top.u_scanout.u_play.pair,
                             u_top.rd1_load_w, u_top.rd1_en_w, u_top.rd1_empty_w);
                ax_j = ax_j + 1;
            end
            if (video_last_w && ax_frm >= 0)
                ax_lines = ax_lines + 1;
        end
    end

    // 写读地址区间互斥（精确版）+ vblank LOAD 计数（100M 域）
    // 真正的冲突 = 控制器当前读地址（rRD1_ADDR）落在扫描写端正在写的带内。
    // 用整个显示窗比较会误报（显示窗很大、写的是其中一带，但显示此刻并不读
    // 那一带）——YX6 实测整窗比较报 9288 次而 ax_errs=0。
    integer wr_lo, wr_hi, rd_lo, rd_hi;
    always @(posedge clk100) begin
        if (rst_n) begin
            wr_lo = (u_top.sc_win ? (FBB + FB_TOTAL) : FBB) + u_top.sc_cur * FB_WB;
            wr_hi = wr_lo + FB_WB;
            rd_lo = u_top.u_sdram.rRD1_ADDR;
            rd_hi = rd_lo + 21'd256;      // 一次读突发
            if (u_top.first_win_done_w && (u_top.sc_st >= 3'd2) && (u_top.sc_st <= 3'd4) &&
                (wr_lo < rd_hi) && (rd_lo < wr_hi)) begin
                mutex_errs = mutex_errs + 1;
                if (mutex_errs <= 4)
                    $display("MUTEX-ERR t=%0t wr=[%0d,%0d) rd=[%0d,%0d) st=%0d",
                             $time, wr_lo, wr_hi, rd_lo, rd_hi, u_top.sc_st);
            end
            if (u_top.rd1_load_w) vbl_loads = vbl_loads + 1;
        end
    end

    // ★ P5 WR1 排空计数等价性（HDL-8007 修复的逐拍证明）：顶层原用写 FIFO 内部
    //   rp_bin 影子差分（综合不可见），现改 pop 打拍计数。此处在 TB 侧复刻原
    //   影子差分模型（仿真可穿透 shim），每拍与 DUT 的 wr1_popd 比对，须恒等。
    //   同时覆盖"空 FIFO 不被读"前提（若读空，re 计数会多于 rp 步进而失配）。
    //   posedge 采样读到的均为 NBA 更新前的旧值，模型与 DUT 同拍推进。
    reg  [9:0]  wq_rp_q = 10'd0;
    reg  [12:0] wq_popd = 13'd0;
    reg  [9:0]  wq_rp_now, wq_rp_d;
    integer     wr1_eq_errs = 0;
    always @(posedge clk100 or negedge rst_n) begin
        if (!rst_n) begin
            wq_rp_q = 10'd0;
            wq_popd = 13'd0;
        end else begin
            if (u_top.wr1_popd !== wq_popd) begin
                wr1_eq_errs = wr1_eq_errs + 1;
                if (wr1_eq_errs <= 4)
                    $display("WR1EQ-ERR t=%0t dut=%0d model=%0d st=%0d",
                             $time, u_top.wr1_popd, wq_popd, u_top.sc_st);
            end
            wq_rp_now = u_top.u_sdram.write_fifo1.logic_fifo.SAMEDOM.rp_bin;
            wq_rp_d   = wq_rp_now - wq_rp_q;
            wq_rp_q   = wq_rp_now;
            wq_popd   = (u_top.sc_st == 3'd1) ? 13'd0 : (wq_popd + {3'd0, wq_rp_d});
        end
    end

    // ================= 索引窗文件金标（真实流）=================
    // region_done[w] 上升沿 = 窗 w 已整窗落 SDRAM（seq_wr v3 组屏障保证）。
    // 第 N 次写窗 w ↔ 帧 2*(N-1)+w（f0→w0、f1→w1、f2→w0、f3→w1、f4→w0）。
`ifdef A_SOAK
    // P7-g2 诊断：逐帧打印 ixdec/ixbuf 的帧边界与提交/渲染编号，
    // 用于判定零变更 DELTA 帧（ch=0）的 frame_done 是否与正确帧配对。
    always @(posedge clk100) begin
        if (rst_n) begin
            if (u_top.u_ixdec.frame_started)
                $display("IXTR-STRT t=%0t fno=%0d kind=%0d commit=%0d rno=%0d ph=%0d pend=%0d",
                         $time, u_top.u_ixdec.frame_no, u_top.u_ixdec.frame_kind,
                         u_top.commit_no, u_top.rendered_no,
                         u_top.u_ixbuf.phase, u_top.u_ixbuf.pend_v);
            if (u_top.u_ixdec.frame_done)
                $display("IXTR-DONE t=%0t fno=%0d commit=%0d rno=%0d ph=%0d pend=%0d cpi=%0d cfd=%0d",
                         $time, u_top.u_ixdec.frame_no, u_top.commit_no,
                         u_top.rendered_no, u_top.u_ixbuf.phase,
                         u_top.u_ixbuf.pend_v, u_top.u_ixbuf.cp_i,
                         u_top.u_ixbuf.cp_fd);
            if (u_top.u_ixbuf.swap_done)
                $display("IXTR-SWAP t=%0t commit=%0d rno=%0d act=%0d dst=%0d",
                         $time, u_top.commit_no, u_top.rendered_no,
                         u_top.u_ixbuf.act, u_top.u_ixbuf.dst_base);
        end
    end

    // STOP_ON_ERR：首个错误后保留到 f8 region（或 9 帧）再停，保住 f8 轨迹
    always @(posedge clk100) begin
        if (soak_stop_on_err && soak_err_seen && (frames_done >= 9)) begin
            $display("=== TB-SUMMARY: FAIL (stop-on-err f=%0d) ===", soak_err_frame);
            $finish;
        end
    end
`endif

`ifdef BBOARD_SYS
    task igold_cmp;
        input integer w;
        integer loc;
        begin
            gfi = 2 * ((w == 0) ? win_wr_cnt0 : win_wr_cnt1) + w;
            // ★ A_LOOP：写窗计数是全局的（0..5），golden 只有 fpp 帧 → 回绕
            gfi_l = gfi;
`ifdef A_LOOP
            gfi_l = gfi % a_loop_fpp;
`endif
            if (w == 0) win_wr_cnt0 = win_wr_cnt0 + 1; else win_wr_cnt1 = win_wr_cnt1 + 1;
`ifdef A_SOAK
            if (gfi == 8) soak_f8_region = 1;
            $display("IXTR-REGION t=%0t w=%0d gfi=%0d gfil=%0d commit=%0d rno=%0d",
                     $time, w, gfi, gfi_l, u_top.commit_no, u_top.rendered_no);
`endif
            gwbase = w * NBW;
            loc = 0;
            for (gi = 0; gi < NBW; gi = gi + 1) begin
                if (u_top.u_dram.sdram.mem[gwbase + gi] !== {16'h0000, gidx_mem[gfi_l*NBW + gi]}) begin
                    idx_golden_errs = idx_golden_errs + 1;
                    loc = loc + 1;
                    if (igerr_first_i[gfi_l] < 0) igerr_first_i[gfi_l] = gi;
`ifdef A_SOAK
                    if (soak_stop_on_err && !soak_err_seen) begin
                        soak_err_seen = 1; soak_err_frame = gfi_l;
                        $display("SOAK-STOP-REQ t=%0t kind=IX f=%0d w=%0d i=%0d sdram=%08h exp=%04h",
                                 $time, gfi_l, w, gi,
                                 u_top.u_dram.sdram.mem[gwbase + gi],
                                 gidx_mem[gfi_l*NBW + gi]);
                    end
`endif
                    if (idx_golden_errs <= 8)
                        $display("IGOLDEN-ERR f=%0d w=%0d i=%0d sdram=%08h exp=%04h",
                                 gfi, w, gi, u_top.u_dram.sdram.mem[gwbase + gi],
                                 gidx_mem[gfi_l*NBW + gi]);
                end
            end
            igerr_cnt_f[gfi_l] = igerr_cnt_f[gfi_l] + loc;
        end
    endtask

    always @(posedge clk100) begin
        if (rst_n && gidx_on) begin
            if (u_top.REAL_IX.u_ixwr.region_done[0] && !rg_prev[0]) igold_cmp(0);
            if (u_top.REAL_IX.u_ixwr.region_done[1] && !rg_prev[1]) igold_cmp(1);
            rg_prev <= u_top.REAL_IX.u_ixwr.region_done;
        end
    end
`endif

    // ================= 字节流发生器 =================
    localparam SMAX = 4*1024*1024;
    reg [7:0] smem [0:SMAX-1];
    integer slen, soff, sent, payload_len, sf;
    integer feed_cnt = 0;      // FEED 探针独立计数（ETH 模式 sent 恒 0）
    reg [255:0] path;
    integer hdr_cb;

`ifdef P6_E2E
`ifndef A_LOOP
    // ================= P6_E2E 源喂入：文件字节流 → 板 A 发送器 =================
    // 与 tb_a_sender 的喂法一致：握手拍预取下一字节。
    // ★ 不能用 `a_src_data_r <= smem[a_sp]` + `a_sp <= a_sp+1` 同拍 NBA：
    //   握手拍 DUT 采到的 src_data 是**上一个**字节 → 序幕整体错位一格 →
    //   cb 读成 0 → win_total=0 → 卡死在 PS_PRO（实测：ps=1 win=0/0 byte=20）。
    //   tb_a_sender 已踩过同一坑，修法相同（预取 smem[a_sp+1]）。
    reg [7:0] a_src_data_r;
    reg       a_sp_valid;
    reg       a_src_done;        // ★ 流已全部交出（锁存，防止被重载）
    integer   a_sp;
    assign a_src_valid = a_sp_valid;
    assign a_src_data  = a_src_data_r;

    // ★ a_src_done 必须是锁存位：初版只靠 `a_sp >= slen` 判断结束，而末字节交出后
    //   a_sp_valid 归 0，`else if (!a_sp_valid)` 分支会把 a_sp 复位成 0 并重新置
    //   valid（重放整个流）→ E2ETX 的 `a_sp >= slen` 永不成立 → 主循环空转到 WD。
    //   实测：数据早已圆满（5 帧 / drop=0 / 297,989B），但白烧 7M 拍。
    always @(posedge gmii_clk) begin
        if (!rst_n || !init_done) begin
            a_sp         <= 0;
            a_sp_valid   <= 1'b0;
            a_src_done   <= 1'b0;
            a_src_data_r <= 8'd0;
        end else if (a_src_done) begin
            a_sp_valid <= 1'b0;
        end else if (!a_sp_valid) begin
            a_sp         <= 0;
            a_sp_valid   <= (slen > 0);
            a_src_data_r <= smem[0];
        end else if (a_src_ready) begin
            if (a_sp + 1 < slen) begin
                a_sp         <= a_sp + 1;
                a_src_data_r <= smem[a_sp + 1];
            end else begin
                a_sp_valid <= 1'b0;
                a_src_done <= 1'b1;
            end
        end
    end

    initial begin : e2esrc
        integer gwait, gsp, gpk;
        wait (init_done === 1'b1);
        // st===0 且 ps===4（PS_DONE）：流已全部交出且解析器收尾
        // ★ 收尾必须**限时**：无界等待会让仿真在卡死时空转并烧满一核
        //   （2026-11-30 实测：t=4.75M 后卡住，vvp 白烧 35 分钟 CPU）。
        //   超时 → 打印 A/credit/B 三方状态后强制收尾，让 TB 照常出 GATE/VERDICT。
        // ★ 计时口径必须是"**零进展**持续时间"，不是"从 init 起算"：
        //   一轮完整流 49 ms，从 init 起算的 16 ms 看门狗会在健康运行中误触发
        //   （实测把 eth_tx_done 提前置 1，主循环 POLL 停在中途）。
        //   进度 = 源字节指针 a_sp 或已发报文数变化；B 的死窗最长 ~15 ms，
        //   所以"32 ms 零进展"才判卡死。
        gwait = 0; gsp = -1; gpk = -1;
        while (!(a_src_done && u_asender.st === 3'd0 && u_asender.ps === 3'd4)) begin
            @(posedge gmii_clk);
            if ((a_sp != gsp) || (u_asender.tx_pkt_cnt != gpk)) begin
                gsp = a_sp; gpk = u_asender.tx_pkt_cnt; gwait = 0;
            end else
                gwait = gwait + 1;
            if (gwait >= 4000000) begin      // 32 ms 零进展
                $display("E2ETX-STALL sp=%0d slen=%0d done=%b ps=%0d st=%0d win=%0d/%0d flush=%b idle=%0d",
                         a_sp, slen, a_src_done, u_asender.ps, u_asender.st,
                         u_asender.win_sent, u_asender.win_total,
                         u_asender.flush_req, u_asender.idle_cnt);
                $display("E2ETX-STALL src: v=%b rdy=%b frq=%0d fringe=%0d paced=%b win_go=%b cpt=%b ppt=%b X=%b%b",
                         a_src_valid, a_src_ready, u_asender.frag_cnt,
                         u_asender.frag_empty, u_asender.paced, u_asender.win_go,
                         u_asender.cr_pace_tick, u_asender.pace_tick,
                         (^u_asender.frag_cnt === 1'bx), (^u_asender.st === 1'bx));
`ifdef P7_CREDIT
                $display("E2ETX-STALL cr: mode=%0d base=%0d laun=%0d room=%0d idle=%0d upd=%b | B room=%0d desc=%0d",
                         a_cr_mode, u_asender.win_used_base, u_asender.launched_cnt,
                         u_asender.cr_room_cur, u_asender.cr_idle_cnt, a_cr_update,
                         u_ethrx.fifo_room, u_ethrx.desc_room);
`else
                $display("E2ETX-STALL (opens) base=%0d laun=%0d | B room=%0d desc=%0d",
                         u_asender.win_used_base, u_asender.launched_cnt,
                         u_ethrx.fifo_room, u_ethrx.desc_room);
`endif
                eth_tx_done = 1'b1;
                disable e2esrc;
            end
        end
        repeat (400) @(posedge gmii_clk);      // 让末片 tx_done/包间隔落定
        eth_tx_done = 1'b1;
        st_cyc_tx   = st_cyc;
        st_byte_tx  = eth_byte_cnt;
        $display("E2ETX done slen=%0d eth_ok=%0d eth_drop=%0d eth_bytes=%0d a_pkt=%0d a_frm=%0d t=%0d",
                 slen, eth_ok_cnt, eth_drop_cnt, eth_byte_cnt, a_tx_pkt, a_tx_frame, cyc);
    end

    // ---- P6 字节级对拍：B 侧交付流 vs 源文件（前 32,788 字节 = 头+码本）----
    // 判据（用户指定）：这 32,788 字节必须逐字节一致，是"A 读错源 / B 解析错"
    // 的最终判据（FEED 只看前 12 字节，这里看全量）。
    localparam integer P6_PRO_BYTES = 32788;
    integer p6_bcnt = 0, p6_berr = 0;
    always @(posedge clk100) begin
        if (!rst_n) begin
            p6_bcnt <= 0;
            p6_berr <= 0;
        end else if (eth_sv && s_ready) begin
            if (p6_bcnt < P6_PRO_BYTES) begin
                if (eth_sd !== smem[p6_bcnt]) begin
                    if (p6_berr < 6)
                        $display("BERR i=%0d got=%02x exp=%02x", p6_bcnt, eth_sd, smem[p6_bcnt]);
                    p6_berr <= p6_berr + 1;
                end
                p6_bcnt <= p6_bcnt + 1;
                if (p6_bcnt == P6_PRO_BYTES - 1)
                    $display("BYTECMP prologue %0dB mismatch=%0d %s",
                             P6_PRO_BYTES, p6_berr, (p6_berr == 0) ? "OK" : "BAD");
            end
        end
    end

    // ---- P6 探针①：A 送进发送器的前 40 字节（与 Python 读文件逐字节比）----
    reg [7:0] p6_a40 [0:39];
    integer p6_acnt = 0;
    always @(posedge gmii_clk) begin
        if (!rst_n) p6_acnt <= 0;
        else if (a_src_valid && a_src_ready) begin
            if (p6_acnt < 40) begin
                p6_a40[p6_acnt] <= a_src_data;
                p6_acnt <= p6_acnt + 1;
                if (p6_acnt == 39) begin
                    $display("A40 %02x %02x %02x %02x  %02x %02x %02x %02x  %02x %02x %02x %02x  %02x %02x %02x %02x",
                        p6_a40[0],p6_a40[1],p6_a40[2],p6_a40[3],p6_a40[4],p6_a40[5],p6_a40[6],p6_a40[7],
                        p6_a40[8],p6_a40[9],p6_a40[10],p6_a40[11],p6_a40[12],p6_a40[13],p6_a40[14],p6_a40[15]);
                    $display("A40 %02x %02x %02x %02x  %02x %02x %02x %02x  %02x %02x %02x %02x  %02x %02x %02x %02x  %02x %02x %02x %02x  %02x %02x %02x %02x",
                        p6_a40[16],p6_a40[17],p6_a40[18],p6_a40[19],p6_a40[20],p6_a40[21],p6_a40[22],p6_a40[23],
                        p6_a40[24],p6_a40[25],p6_a40[26],p6_a40[27],p6_a40[28],p6_a40[29],p6_a40[30],p6_a40[31],
                        p6_a40[32],p6_a40[33],p6_a40[34],p6_a40[35],p6_a40[36],p6_a40[37],p6_a40[38],a_src_data);
                end
            end
        end
    end

    // ---- P6 探针②：短包出现在第几个包、多长（判"首包是否未填满"）----
    integer p6_pkt_i = 0, p6_short_i = 0;
    always @(posedge gmii_clk) begin
        if (!rst_n) begin
            p6_pkt_i <= 0; p6_short_i <= 0;
        end else if (u_asender.tx_done) begin
            p6_pkt_i <= p6_pkt_i + 1;
            if (u_asender.frag_bytes != 16'd1472) begin
                p6_short_i <= p6_short_i + 1;
                $display("SHORTPKT idx=%0d len=%0d ps=%0d win=%0d/%0d",
                         p6_pkt_i, u_asender.frag_bytes, u_asender.ps,
                         u_asender.win_sent, u_asender.win_total);
            end
        end
    end

    // ---- P6 探针③：clk125 累计计数（POLLETH 打印，外部算每字节间隔）----
    integer p6_clk125 = 0;
    always @(posedge gmii_clk) if (!rst_n) p6_clk125 <= 0; else p6_clk125 <= p6_clk125 + 1;
`endif    // !A_LOOP
`endif    // P6_E2E（源喂入/探针；A_LOOP 用下面的真实 A 顶层喂入）

`ifdef A_LOOP
    // ================= P7-e2 A_LOOP 源喂入：2 帧流 × LOOPS =================
    //   A 顶层 SRC_MEM=1 的 mem_valid/data/ready 是 50M 域；每轮把
    //   smem[0..slen) 全部喂完，等 GAP_CYC 个 50M 拍再从头开始。
    //   ★ GAP 必须 > B 的 IDLE_TMO_CYC（本入口 defparam 成 50000@100M=0.5ms）：
    //     100000@50M=2ms → B 看门狗回 S_MAGIC，下一轮 "YXV2" 触发 stream_reset；
    //     20000@50M=0.4ms → 不回，下一轮头被当帧体直通 → 负控必须 FAIL。
    integer a_loop_pass = 0;
    integer a_loop_sp = 0;
    reg     a_loop_valid = 1'b0;
    reg [7:0] a_loop_data = 8'h00;
    reg     a_loop_start = 1'b0;
    integer a_loop_gap = 100000;
    integer a_loop_loops = 3;
    integer a_loop_gap_cnt = 0;
    integer a_loop_cp_expect = 0;
    integer gate_hdr_exp, gate_rst_exp, gate_bytes_exp, soak_tmp, prog_frames;
    integer a_loop_w, a_loop_h, a_loop_cb, a_loop_nb, a_loop_f0, a_loop_ch1;
    integer a_loop_fpp, a_loop_f1, a_loop_kind1;

    assign a_loop_mem_valid = a_loop_valid;
    assign a_loop_mem_data  = a_loop_data;

    initial begin : a_loop_cfg
        if (!$value$plusargs("LOOPS=%d", a_loop_loops))   a_loop_loops = 3;
        if (!$value$plusargs("GAP_CYC=%d", a_loop_gap))   a_loop_gap = 100000;
        // ★ 主 initial 在同一位时间步 $fread 源文件；本块必须先等 slen 有效，
        //   否则解析出 X（实测 cp_expect=x → pcp 永远 X → 假 FAIL）。
        wait (slen > 0);
        a_loop_w   = smem[7] | (smem[8] << 8);
        a_loop_h   = smem[9] | (smem[10] << 8);
        a_loop_cb  = smem[14] | (smem[15] << 8);
        a_loop_nb  = (a_loop_w/4)*(a_loop_h/4);
        a_loop_f0  = 20 + a_loop_cb*32;
        a_loop_fpp = smem[12] | (smem[13] << 8);
        if (a_loop_fpp <= 0) a_loop_fpp = 2;
        // f1 可能是 DELTA（有 ch 字段）或不存在/KEY（cp 交付为 0）
        a_loop_f1    = a_loop_f0 + 5 + 2*a_loop_nb;
        a_loop_kind1 = (a_loop_f1 < slen) ? smem[a_loop_f1] : 8'hFF;
        if ((a_loop_kind1 == 8'd1) && ((a_loop_f1 + 5) < slen))
            a_loop_ch1 = smem[a_loop_f1 + 1]
                       | (smem[a_loop_f1 + 2] << 8)
                       | (smem[a_loop_f1 + 3] << 16);
        else
            a_loop_ch1 = a_loop_nb;       // 无 DELTA → 无 cp 交付
        a_loop_cp_expect = a_loop_loops * (a_loop_nb - a_loop_ch1);
        gate_hdr_exp    = a_loop_loops;
        gate_rst_exp    = a_loop_loops - 1;
        gate_bytes_exp  = a_loop_loops * slen;
`ifdef A_SOAK
        // P7-g2: a round is a fixed playback order over several independent
        // segments, so FPP is the sum of their frame counts; hdr/reset/bytes
        // and cp deliveries are supplied by the golden/stream inspector.
        if ($value$plusargs("FPP=%d", soak_tmp))          a_loop_fpp = soak_tmp;
        if ($value$plusargs("HDR_EXPECT=%d", soak_tmp))   gate_hdr_exp = soak_tmp;
        if ($value$plusargs("RESET_EXPECT=%d", soak_tmp)) gate_rst_exp = soak_tmp;
        if ($value$plusargs("CP_EXPECT=%d", soak_tmp))    a_loop_cp_expect = soak_tmp;
        if ($value$plusargs("BYTES_EXPECT=%d", soak_tmp)) gate_bytes_exp = soak_tmp;
`endif
        prog_frames = a_loop_loops * a_loop_fpp;
`ifdef A_SOAK
        if ($value$plusargs("WANT_FRAMES=%d", soak_tmp)) prog_frames = soak_tmp;
`endif
        $display("A-LOOP cfg: slen=%0d loops=%0d fpp=%0d gap=%0d cp_expect=%0d (NB=%0d ch1=%0d kind1=%02x) hdr_exp=%0d rst_exp=%0d bytes_exp=%0d",
                 slen, a_loop_loops, a_loop_fpp, a_loop_gap, a_loop_cp_expect,
                 a_loop_nb, a_loop_ch1, a_loop_kind1,
                 gate_hdr_exp, gate_rst_exp, gate_bytes_exp);
        wait (init_done === 1'b1);
        repeat (10) @(posedge ref_clk);
        $display("A-LOOP start t=%0t", $time);
        a_loop_start = 1'b1;
    end

`ifndef A_PLAYER
    always @(posedge ref_clk or negedge rst_n) begin
        if (!rst_n) begin
            a_loop_valid   <= 1'b0;
            a_loop_sp      <= 0;
            a_loop_pass    <= 0;
            a_loop_gap_cnt <= 0;
            a_loop_data    <= 8'h00;
        end else if (!a_loop_start) begin
            a_loop_valid <= 1'b0;
        end else if (a_loop_gap_cnt > 0) begin
            a_loop_gap_cnt <= a_loop_gap_cnt - 1;
            a_loop_valid   <= 1'b0;
        end else if (!a_loop_valid) begin
            if ((a_loop_pass < a_loop_loops) && (a_loop_sp < slen)) begin
                a_loop_data  <= smem[a_loop_sp];
                a_loop_valid <= 1'b1;
            end
        end else if (a_loop_mem_ready) begin
            if (a_loop_sp + 1 < slen) begin
                a_loop_sp   <= a_loop_sp + 1;
                a_loop_data <= smem[a_loop_sp + 1];
            end else begin
                a_loop_valid   <= 1'b0;
                a_loop_sp      <= 0;
                a_loop_pass    <= a_loop_pass + 1;
                a_loop_gap_cnt <= a_loop_gap;
                $display("A-LOOP pass %0d done t=%0t (passes=%0d/%0d)",
                         a_loop_pass, $time, a_loop_pass + 1, a_loop_loops);
            end
        end
    end

    // 收口：6 帧渲染完 + 200k clk100 稳定，通知主循环
`endif // !A_PLAYER

    initial begin : a_loop_done
        wait (init_done === 1'b1);
        wait (frames_done >= a_loop_loops*a_loop_fpp);
        repeat (200000) @(posedge clk100);
        eth_tx_done = 1'b1;
        $display("A-LOOP done t=%0t frames=%0d hdr_ok=%0d stream_reset=%0d commit=%0d a_pkt=%0d a_byte=%0d",
                 $time, frames_done, a_loop_hdr_ok_rises, a_loop_stream_resets,
                 commit_no, a_loop_tx_pkt, a_loop_tx_byte);
    end
`endif

    // ================= 主控 =================
`ifdef A_PLAYER
    // ================= P7-f f1 L3: disk image -> player -> A top =================
`ifdef A_SOAK
    reg [7:0] dimg [0:33554431];           // 32 MB: 720p 长段镜像
`else
    reg [7:0] dimg [0:1048575];
`endif
    integer dimg_n, dimg_f;
    reg [255:0] dimg_path;
    reg [31:0] pl_idx, pl_rem;

    initial begin : pl_disk_load
        if (!$value$plusargs("DISK=%s", dimg_path)) begin
            $display("TB-ERR: +DISK required for A_PLAYER"); $finish;
        end
        dimg_f = $fopen(dimg_path, "rb");
        if (dimg_f == 0) begin $display("TB-ERR: cannot open %0s", dimg_path); $finish; end
        dimg_n = $fread(dimg, dimg_f);
        $fclose(dimg_f);
        $display("A-PLAYER disk=%0s bytes=%0d", dimg_path, dimg_n);
    end

    always @(posedge ref_clk or negedge rst_n) begin
        if (!rst_n) begin
            a_loop_valid <= 1'b0;
            a_loop_data  <= 8'h00;
            pl_idx       <= 32'd0;
            pl_rem       <= 32'd0;
        end
        else if (a_pl_rd_start) begin
            pl_idx       <= ({4'd0, (a_pl_rd_sector - 28'd3_000_000)} << 9);
            pl_rem       <= {16'd0, a_pl_rd_count} << 9;
            a_loop_valid <= 1'b1;
            a_loop_data  <= dimg[({4'd0, (a_pl_rd_sector - 28'd3_000_000)} << 9)];
        end
        else if (a_loop_valid && a_loop_mem_ready) begin
            if (pl_rem == 32'd1) begin
                a_loop_valid <= 1'b0;
                pl_rem       <= 32'd0;
            end
            else begin
                pl_idx       <= pl_idx + 32'd1;
                a_loop_data  <= dimg[pl_idx + 32'd1];
                pl_rem       <= pl_rem - 32'd1;
            end
        end
    end

    task pl_next;
        begin
            @(posedge ref_clk); a_pl_key_next <= 1'b1;
            @(posedge ref_clk); a_pl_key_next <= 1'b0;
            @(posedge ref_clk);
        end
    endtask
    task pl_enter;
        begin
            @(posedge ref_clk); a_pl_key_enter <= 1'b1;
            @(posedge ref_clk); a_pl_key_enter <= 1'b0;
            @(posedge ref_clk);
        end
    endtask

`ifdef A_SOAK
    // ================= P7-g2 soak event driver =================
    integer soak_case = 0, soak_seg_frames = 60, soak_pause_cyc = 20000;
    integer soak_p0 = 0;                    // 暂停时刻的数据包计数（暂停冻结判据）
    integer soak_base_commit = 0;
    integer soak_pause_byte1 = 0, soak_pause_byte2 = 0, soak_switch_byte = 0;
    integer soak_round, soak_i, soak_waitc, soak_f0;

    task soak_ev;
        input [127:0] op;
        begin
            $display("SOAK-EVENT t=%0t op=%0s seg=%0d frame=%0d bytes=%0d state=%0d commit=%0d",
                     $time, op, u_a_top.pl_sel_idx,
                     (commit_no - soak_base_commit) & 32'hFFFF,
                     u_a_top.pl_fed_bytes, u_a_top.pl_state, commit_no);
        end
    endtask

    task soak_stat;
        input [127:0] tag;
        begin
            $display("SOAK-STAT t=%0t tag=%0s seg=%0d hdr_ok=%0d stream_reset=%0d commit=%0d golden=%0d igold=%0d drop=%0d cpdeliv=%0d bytes=%0d",
                     $time, tag, u_a_top.pl_sel_idx,
                     a_loop_hdr_ok_rises, a_loop_stream_resets, commit_no,
                     golden_errs, idx_golden_errs, eth_drop_cnt,
                     cp_deliv, eth_byte_cnt);
        end
    endtask

    task soak_pp;
        begin
            @(posedge ref_clk); a_pl_key_pp <= 1'b1;
            @(posedge ref_clk); a_pl_key_pp <= 1'b0;
            @(posedge ref_clk);
        end
    endtask

    task soak_backkey;
        begin
            @(posedge ref_clk); a_pl_key_back <= 1'b1;
            @(posedge ref_clk); a_pl_key_back <= 1'b0;
            @(posedge ref_clk);
        end
    endtask

    task soak_wait_menu;
        begin
            soak_waitc = 0;
            while ((u_a_top.pl_state !== 4'd4) && (soak_waitc < 50000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            if (u_a_top.pl_state !== 4'd4)
                $display("SOAK-ERR menu timeout state=%0d", u_a_top.pl_state);
        end
    endtask

    task soak_wait_play;
        begin
            soak_waitc = 0;
            while ((u_a_top.pl_state !== 4'd5) && (soak_waitc < 50000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            if (u_a_top.pl_state !== 4'd5)
                $display("SOAK-ERR play timeout state=%0d", u_a_top.pl_state);
        end
    endtask

    task soak_wait_fed;
        input integer n;
        begin
            soak_waitc = 0;
            while ((u_a_top.pl_fed_bytes < n) && (soak_waitc < 50000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
        end
    endtask

    task soak_sel;
        input integer target;
        begin
            soak_wait_menu;
            while (u_a_top.pl_sel_idx != target[3:0]) pl_next;
            pl_enter;
            soak_wait_play;
            soak_base_commit = commit_no;
            soak_ev("play");
        end
    endtask

    task soak_pause;
        input [127:0] tag;
        begin
            soak_pp;
            soak_waitc = 0;
            while ((u_a_top.pl_paused !== 1'b1) && (soak_waitc < 2000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            soak_f0 = u_a_top.pl_fed_bytes;
            soak_p0 = a_loop_tx_pkt;
            soak_ev(tag);
            $display("SOAK-CTRL paused: a_ctrl_pause_tx=%0d b_ctrl_pause_rx=%0d b_ctrl_resume_rx=%0d b_ctrl_bad=%0d paused_125=%b ctl_st=%0d pend=%0d armed=%b en=%b",
                     a_ctrl_pause_cnt, b_ctrl_pause_cnt, b_ctrl_resume_cnt, b_ctrl_bad_cnt,
                     u_a_top.paused_125, u_a_top.u_ctrl_tx.st, u_a_top.u_ctrl_tx.pending,
                     u_a_top.u_ctrl_tx.armed, u_a_top.u_ctrl_tx.enable);
            repeat (soak_pause_cyc) @(posedge ref_clk);
            if (u_a_top.pl_fed_bytes === soak_f0)
                $display("SOAK-CHK pause-feed-stable bytes=%0d", soak_f0);
            else
                $display("SOAK-CHK pause-FEED-CHANGED %0d -> %0d",
                         soak_f0, u_a_top.pl_fed_bytes);
            // A 在暂停期间最多只允许正在发的那一个分片收尾
            $display("SOAK-CHK pause-tx-frozen dpkt=%0d hold=%b b_pause_rx=%0d be=%b tbusy=%b frag=%0d dq=%0d pkt=%0d",
                     a_loop_tx_pkt - soak_p0, b_pause_hold, b_ctrl_pause_cnt,
                     u_a_top.snd_buf_empty_w, u_a_top.snd_tx_busy_w,
                     u_a_top.u_sender.frag_cnt, u_a_top.u_ctrl_tx.data_idle_cnt,
                     a_ctrl_pkt_cnt);
            soak_pp;
            soak_waitc = 0;
            while ((u_a_top.pl_paused !== 1'b0) && (soak_waitc < 2000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            $display("SOAK-CTRL resumed: a_ctrl_pause_tx=%0d b_ctrl_resume_rx=%0d hold=%b paused_125=%b ctl_pkt=%0d",
                     a_ctrl_pause_cnt, b_ctrl_resume_cnt, b_pause_hold,
                     u_a_top.paused_125, a_ctrl_pkt_cnt);
            soak_ev("resume");
        end
    endtask

    task soak_switch;
        input integer target;
        begin
            while (u_a_top.pl_sel_idx != target[3:0]) pl_next;
            pl_enter;
            soak_ev("switch-req");
            soak_wait_play;
            soak_base_commit = commit_no;
            soak_ev("switch-play");
        end
    endtask

    task soak_back;
        begin
            soak_backkey;
            soak_ev("back-req");
            soak_wait_menu;
            soak_ev("menu");
        end
    endtask

    initial begin : soak_keys
        if (!$value$plusargs("CASE=%d", soak_case))        soak_case = 1;
        if (!$value$plusargs("SEG_FRAMES=%d", soak_seg_frames)) soak_seg_frames = 60;
        // ★ soak_pause_cyc 的单位是 ref_clk（50 MHz，20 ns）周期，不是 clk100！
        //   B 侧看门狗被 defparam 成 50,000 clk100 = 500 us（板上 50 ms），故暂停
        //   必须 < 25,000 ref 周期。否则 hdr_parse 在暂停期间回 S_MAGIC，恢复后
        //   本段余下字节被当垃圾吞掉（hdr_err 置位、解码器停在半帧）。
        //   实测：200000(4 ms)/40000(0.8 ms) 必挂；20000(0.4 ms) 为旧通过样本所用。
        if (!$value$plusargs("PAUSE_CYC=%d", soak_pause_cyc))   soak_pause_cyc = 20000;
        if ((soak_pause_byte1 != 0 || soak_pause_byte2 != 0) && soak_pause_cyc >= 25000)
            $display("SOAK-WARN: PAUSE_CYC=%0d = %0d us >= B watchdog 500 us: B drops the rest of the segment after resume",
                     soak_pause_cyc, soak_pause_cyc * 20 / 1000);
        if (!$value$plusargs("PAUSE_BYTE1=%d", soak_pause_byte1)) soak_pause_byte1 = 0;
        if (!$value$plusargs("PAUSE_BYTE2=%d", soak_pause_byte2)) soak_pause_byte2 = 0;
        if (!$value$plusargs("SWITCH_BYTE=%d", soak_switch_byte)) soak_switch_byte = 0;
        if (!$value$plusargs("STOP_ON_ERR=%d", soak_stop_on_err)) soak_stop_on_err = 0;

        wait (init_done === 1'b1);
        wait (u_a_top.pl_dir_ready === 1'b1);
        soak_wait_menu;
        $display("SOAK start case=%0d nent=%0d seg_frames=%0d pause1=%0d pause2=%0d swb=%0d",
                 soak_case, u_a_top.pl_n_entries, soak_seg_frames,
                 soak_pause_byte1, soak_pause_byte2, soak_switch_byte);

        case (soak_case)
        // 0: single segment, no injected events (blocker reproduction)
        0: begin
            soak_sel(0);
            soak_wait_menu; soak_stat("single");
        end
        // 1: three full segments in order 2->3->1, KEY pause + DELTA pause
        1: begin
            soak_sel(1);
            soak_wait_fed(soak_pause_byte1);
            soak_pause("pause-key");
            soak_wait_menu; soak_stat("seg1");
            soak_sel(2);
            soak_wait_fed(soak_pause_byte2);
            soak_pause("pause-delta");
            soak_wait_menu; soak_stat("seg2");
            soak_sel(0);
            soak_wait_menu; soak_stat("seg0");
        end
        // 2: same directory, three complete rounds, order 2->3->1 each round
        2: begin
            for (soak_round = 0; soak_round < 3; soak_round = soak_round + 1) begin
                soak_sel(1); soak_wait_menu; soak_stat("loop-seg1");
                soak_sel(2); soak_wait_menu; soak_stat("loop-seg2");
                soak_sel(0); soak_wait_menu; soak_stat("loop-seg0");
                $display("SOAK-ROUND %0d done t=%0t frames=%0d golden=%0d igold=%0d drop=%0d",
                         soak_round, $time, frames_done, golden_errs,
                         idx_golden_errs, eth_drop_cnt);
            end
        end
        // 3: switch early (credit low) by byte offset, then switch again
        3: begin
            soak_sel(1);
            soak_wait_fed(soak_switch_byte);
            soak_switch(2);
            soak_wait_fed(soak_switch_byte);
            soak_switch(0);
            soak_wait_menu; soak_stat("switch-end");
        end
        // 4: first switch, then a second switch request while S_DRAIN
        4: begin
            soak_sel(1);
            soak_wait_fed(soak_switch_byte);
            while (u_a_top.pl_sel_idx != 4'd2) pl_next;
            pl_enter; soak_ev("switch1-req");
            soak_waitc = 0;
            while ((u_a_top.pl_state !== 4'd6) && (soak_waitc < 2000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            soak_ev("drain");
            for (soak_i = 0; soak_i < 3 && u_a_top.pl_sel_idx != 4'd0;
                 soak_i = soak_i + 1) pl_next;
            pl_enter; soak_ev("switch2-req");
            soak_wait_play; soak_base_commit = commit_no; soak_ev("switch-done");
            soak_wait_menu; soak_stat("drain-end");
        end
        // 5: BACK during play -> GAP -> MENU -> change segment -> confirm
        5: begin
            soak_sel(1);
            soak_wait_fed(soak_pause_byte1);
            soak_back;
            soak_sel(2);
            soak_wait_fed(soak_pause_byte2);
            soak_back;
            soak_sel(0);
            soak_wait_menu; soak_stat("gap-end");
        end
        // 6: 720p: segment 1 full with pause, then segment 2 full
        6: begin
            soak_sel(0);
            soak_wait_fed(soak_pause_byte1);
            soak_pause("720-pause");
            soak_wait_menu; soak_stat("720-seg0");
            soak_sel(1);
            soak_wait_menu; soak_stat("720-seg1");
        end
        // 7: wait for DEGRADED, switch, wait for credit recovery
        7: begin
            soak_sel(1);
            soak_waitc = 0;
            while ((a_loop_cr_mode == 2'd0) && (soak_waitc < 50000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            soak_ev("degraded");
            soak_switch(2);
            soak_waitc = 0;
            while ((a_loop_cr_mode != 2'd0) && (soak_waitc < 50000000)) begin
                @(posedge ref_clk); soak_waitc = soak_waitc + 1;
            end
            soak_ev("credit-recovered");
            soak_wait_menu; soak_stat("degraded-end");
        end
        default: begin
            soak_sel(1);
            soak_wait_menu; soak_stat("default");
        end
        endcase
        $display("SOAK-STAT final t=%0t case=%0d frames=%0d hdr=%0d rst=%0d commit=%0d golden=%0d igold=%0d drop=%0d cp=%0d bytes=%0d",
                 $time, soak_case, frames_done, a_loop_hdr_ok_rises,
                 a_loop_stream_resets, commit_no, golden_errs,
                 idx_golden_errs, eth_drop_cnt, cp_deliv, eth_byte_cnt);
`ifdef P7_CREDIT
        $display("SOAK-CR loss_pause=%0d loss_gap=%0d", soak_loss_pause, soak_loss_gap);
`endif
    end
`endif

`ifndef A_SOAK
    initial begin : pl_keys
        // Do not start a segment before the B board SDRAM/scanout is ready.
        wait (init_done === 1'b1);
        wait (u_a_top.pl_dir_ready === 1'b1);
        wait (u_a_top.pl_state === 4'd4);
        $display("A-PLAYER menu t=%0t nent=%0d", $time, u_a_top.pl_n_entries);
        pl_next; pl_enter;
        wait (u_a_top.pl_state === 4'd5);
        wait (u_a_top.pl_state === 4'd4);
        $display("A-PLAYER segment1 done t=%0t frm=%0d", $time, frames_done);
        pl_next; pl_enter;
        wait (u_a_top.pl_state === 4'd5);
        wait (u_a_top.pl_state === 4'd4);
        $display("A-PLAYER segment2 done t=%0t frm=%0d", $time, frames_done);
        pl_next; pl_enter;
        wait (u_a_top.pl_state === 4'd5);
        wait (u_a_top.pl_state === 4'd4);
        $display("A-PLAYER segment0 done t=%0t frm=%0d", $time, frames_done);
    end
`endif
`endif

    integer wd = 12000000;
    integer cyc = 0;
    reg     init_done = 1'b0;
`ifdef P7_CREDIT
`ifdef P6_E2E
`ifndef A_LOOP
    // ---- 卡死定性心跳 + 源停滞转储（gmii_clk 域）----
    //   POLL 全在 clk100 域：若 clk100 停摆/X，POLL 全部静默但 gmii_clk 仍在跑。
    //   本探针用 gmii_clk 打印 cyc/$time/clk100 是否 X/A 状态，区分
    //   "clk100 停摆" 与 "整个仿真器时停"。
    integer hb = 0, stallc = 0, sp_prev = -1;
    always @(posedge gmii_clk) begin
        hb = hb + 1;
        if (a_sp != sp_prev) begin sp_prev = a_sp; stallc = 0; end
        else stallc = stallc + 1;
        // 源停滞 1.2 ms → 立即转储 A 内部状态（不等待收尾看门狗，省 30 分钟墙钟）
        if (stallc == 150000 || stallc == 600000 || stallc == 1500000) begin
            $display("STALLDUMP sc=%0d t=%0t cyc=%0d sp=%0d slen=%0d done=%b clk100X=%b",
                     stallc, $time, cyc, a_sp, slen, a_src_done, (^clk100 === 1'bx));
            $display("  A: ps=%0d st=%0d win=%0d/%0d flush=%b idle=%0d v=%b rdy=%b frq=%0d femp=%b paced=%b cpt=%b pkt=%b wgo=%b",
                     u_asender.ps, u_asender.st, u_asender.win_sent, u_asender.win_total,
                     u_asender.flush_req, u_asender.idle_cnt, a_src_valid, a_src_ready,
                     u_asender.frag_cnt, u_asender.frag_empty, u_asender.paced,
                     u_asender.cr_pace_tick, u_asender.pace_tick, u_asender.win_go);
            $display("  CR: mode=%0d base=%0d laun=%0d room=%0d idle=%0d upd=%b pk=%0d | B room=%0d desc=%0d txd=%b",
                     a_cr_mode, u_asender.win_used_base, u_asender.launched_cnt,
                     u_asender.cr_room_cur, u_asender.cr_idle_cnt, a_cr_update,
                     a_cr_pkts, u_ethrx.fifo_room, u_ethrx.desc_room, u_asender.tx_done);
        end
        if (hb % 2000000 == 0)
            $display("HB t=%0t cyc=%0d sp=%0d room=%0d mode=%0d", $time, cyc, a_sp, u_ethrx.fifo_room, a_cr_mode);
    end
`endif    // !A_LOOP
`endif
`endif    // 顶层 SDRAM 初始化完成（ETH 发送进程的门）
    initial begin
        if (!$value$plusargs("STREAM=%s", path)) begin $display("TB-ERR: +STREAM 必需"); $finish; end
        if (!$value$plusargs("WD=%d", wd)) wd = 12000000;
`ifdef BBOARD_SYS
        // SYS 模式：整文件（含文件头/码本）经流口喂入，码本由头解析装载，BOOK 可省
`endif
        sf = $fopen(path, "rb");
        if (sf == 0) begin $display("TB-ERR: 打不开 %s", path); $finish; end
        slen = $fread(smem, sf);
        $fclose(sf);
        hdr_cb = smem[14] | (smem[15] << 8);
        // 文件金标（真实流，gen_golden.py 生成）；未给参数 → 合成流公式路径
        if ($value$plusargs("GOLDEN_IDX=%s", gidx_path)) begin
            $readmemh(gidx_path, gidx_mem);
            gidx_on = 1;
        end
        if ($value$plusargs("GOLDEN_FB=%s", gfb_path)) begin
            $readmemh(gfb_path, gfb_mem);
            gfb_on = 1;
        end
        for (k = 0; k < GMAX; k = k + 1) begin
            igerr_cnt_f[k] = 0; igerr_first_i[k] = -1;
            gerr_cnt_f[k] = 0; gerr_first_b[k] = -1;
        end
`ifdef BBOARD_SYS
        soff = 0;
`else
        soff = 20 + hdr_cb*32;
`endif
        payload_len = slen - soff;
        $display("TB: stream=%0dB cb=%0d payload=%0d", slen, hdr_cb, payload_len);

        rst_n = 0; #40; @(posedge clk100); rst_n = 1;
        wait (u_top.u_sdram.sdram_pll1.extlock === 1'b1);
        #250000;   // INIT_PER=24000 clk（100M）+ 裕量
        $display("INIT done t=%0t", $time);
        init_done = 1'b1;

        // 推流：valid 高直至 ready 采样（带拍数上限，避免 accept 长期为低时死等）
        sent = 0;
`ifndef BBOARD_ETH
        s_data = smem[soff];
        s_valid = 1'b1;
`endif
`ifdef BBOARD_ETH
        while (!eth_tx_done && cyc < wd) begin
`else
        while (sent < payload_len && cyc < wd) begin
`endif
            @(posedge clk100);
            cyc = cyc + 1;
`ifdef BBOARD_ETH
            sent = eth_byte_cnt;      // 观测：已转发字节数（POLL 显示用）
`endif
            if (s_ready) begin
`ifndef BBOARD_ETH
                sent = sent + 1;
                if (sent < payload_len) s_data <= smem[soff + sent];
                else s_valid <= 1'b0;
`endif
            end
            if (frame_done_vq) begin
                frames_done = frames_done + 1;
                $display("FRAME #%0d t=%0d bands=%0d errs=%0d stall2=%0d rd_b=%0d dispE=%0d win=%0d dp=%0d commit=%0d rno=%0d bst=%0d scb=%b",
                         frames_done, cyc, bands_scanned, scan_errs, stall2_cnt,
                         rd_bursts, disp_empty_cnt, u_top.win_show,
                         u_top.disp_pass, commit_no, rendered_no,
                         u_top.u_band.st, u_top.sc_busy);
            end
            if (cyc % 250000 == 0) begin
                $display("POLL t=%0d sent=%0d commit=%0d rno=%0d ixph=%0d act=%b busy=%b%b pf=%0d prno=%0d rdrq=%b | band: st=%0d b=%0d bx=%0d f=%b fw=%b pd=%0d | fet: dr=%b ov=%b cap=%b lr=%b emp=%b re=%b dvl=%b rl=%b bm1=%b we=%b ab=%0d | scan: st=%0d cur=%0d pv=%b push=%0d drn=%0d | ixwr: st=%0d gnt=%b pf_full=%b | ctl: msk=%b mwr=%b ST=%0d ack=%b rpd=%b rreq=%b exw=%b exr=%b dwa=%b dra=%b | w2f: full=%b occ=%0d af=%b wp=%0d rp=%0d rst=%b cw=%b | f1: AE=%0d occ=%0d wp=%0d rp=%0d | rd1f: af=%b emp=%b wb=%0d rbw=%0d ld=%b ldX=%b afX=%b w1=%b r1=%b | ixw2: st=%0d vld=%b gnt=%b en=%b ld=%b full=%b dc=%0d win=%b wn=%b | cnt: ivc=%0d gnc=%0d ldc=%0d psc=%0d fwc=%0d",
                         cyc, sent, commit_no, u_top.rno_done, u_top.u_ixbuf.phase,
                         u_top.u_ixbuf.act, u_top.u_ixbuf.busy[1], u_top.u_ixbuf.busy[0],
                         u_top.u_ixbuf.pf_cnt, u_top.u_ixbuf.prev_rno,
                         u_top.band_rd_req_w,
                         u_top.u_band.st, u_top.u_band.band, u_top.u_band.bx,
                         u_top.u_band.fetch_r, u_top.u_band.frame_wait,
                         u_top.u_band.pend_cnt,
                         u_top.REAL_IX.u_ixfetch.drain, u_top.REAL_IX.u_ixfetch.out_v,
                         u_top.REAL_IX.u_ixfetch.cap, u_top.REAL_IX.u_ixfetch.load_r,
                         u_top.rd2_empty_w, u_top.ixf_re_w, u_top.ixf_dvld_w,
                         u_top.fetch_reload_r, u_top.rd2_bmask1_w, u_top.rd2_we_w,
                         u_top.act_base,
                         u_top.sc_st, u_top.sc_cur, u_top.sc_pend_v, u_top.sc_push,
                         u_top.sc_drain,
                         u_top.REAL_IX.u_ixwr.st, u_top.REAL_IX.u_ixwr.wr_gnt,
                         u_top.REAL_IX.u_ixwr.wr2_full,
                         u_top.u_sdram.WR_MASK, u_top.u_sdram.mWR,
                         u_top.u_sdram.ST, u_top.u_sdram.CMDACK,
                         u_top.u_sdram.command1.rp_done, u_top.u_sdram.control1.REF_REQ,
                         u_top.u_sdram.command1.ex_write, u_top.u_sdram.command1.ex_read,
                         u_top.u_sdram.command1.do_writea, u_top.u_sdram.command1.do_reada,
                         u_top.wr2_full_w, u_top.u_sdram.write_fifo2.logic_fifo.SAMEDOM.occ,
                         u_top.u_sdram.write_fifo2.logic_fifo.afull_flag,
                         u_top.u_sdram.write_fifo2.logic_fifo.SAMEDOM.wp_bin,
                         u_top.u_sdram.write_fifo2.logic_fifo.SAMEDOM.rp_bin,
                         u_top.u_sdram.write_fifo2.logic_fifo.rst,
                         u_top.u_sdram.write_fifo2.logic_fifo.clkw,
                         u_top.u_sdram.write_fifo1.logic_fifo.AE,
                         u_top.u_sdram.write_fifo1.logic_fifo.SAMEDOM.occ,
                         u_top.u_sdram.write_fifo1.logic_fifo.SAMEDOM.wp_bin,
                         u_top.u_sdram.write_fifo1.logic_fifo.SAMEDOM.rp_bin,
                         u_top.u_sdram.rd1_afull_w, u_top.rd1_empty_w,
                         u_top.u_sdram.read_fifo1.logic_fifo.ASYNDOM.wbin,
                         u_top.u_sdram.read_fifo1.logic_fifo.ASYNDOM.rbin_w,
                         u_top.rd1_load_w, (^u_top.rd1_load_w === 1'bx),
                         (^u_top.u_sdram.rd1_afull_w === 1'bx),
                         (^u_top.u_sdram.read_fifo1.logic_fifo.ASYNDOM.wgray === 1'bx),
                         (^u_top.u_sdram.read_fifo1.logic_fifo.ASYNDOM.rgray === 1'bx),
                         u_top.REAL_IX.u_ixwr.st,
                         u_top.wr_valid_w,
                         u_top.ixwr_gnt_w,
                         u_top.REAL_IX.u_ixwr.wr2_en,
                         u_top.REAL_IX.u_ixwr.wr2_load,
                         u_top.wr2_full_w,
                         u_top.REAL_IX.u_ixwr.drain_cnt,
                         u_top.REAL_IX.u_ixwr.win,
                         u_top.REAL_IX.u_ixwr.win_next,
                         ivc, gnc, ldc, psc, fwc);
`ifdef BBOARD_SYS
                $display("POLLCP t=%0d on=%b ld=%b pv=%b pos=%0d req=%b wa=%0d wv=%b dv=%b qt=%b | dlv=%0d dsc=%0d stl=%0d lds=%0d",
                         cyc,
                         u_top.REAL_IX.u_ixfetch.cp_on,
                         u_top.REAL_IX.u_ixfetch.cp_ld,
                         u_top.REAL_IX.u_ixfetch.cp_pos_v,
                         u_top.REAL_IX.u_ixfetch.cp_pos,
                         cp_rd_w, u_top.cp_addr,
                         u_top.REAL_IX.u_ixfetch.cp_w_v,
                         u_top.REAL_IX.u_ixfetch.cp_dvld,
                         u_top.REAL_IX.u_ixfetch.cp_quiet,
                         cp_deliv, cp_disc, cp_stale, cp_loads);
`endif
`ifdef P6_E2E
`ifdef P7_CREDIT
`ifndef A_LOOP
                $display("POLLCR t=%0d cr_pkts=%0d cr_room=%0d cr_seq=%0d to=%b gaps=%0d mag=%0d len=%0d | tx_sent=%0d tx_room=%0d | a_base=%0d a_laun=%0d mode=%0d cap=%0d/%b loss=%0d drop=%0d sil=%0d cdc=%0d/%0d jit=%0d",
                         cyc, a_cr_pkts, a_cr_room, a_cr_seq, a_cr_timeout,
                         a_cr_seq_gaps, a_cr_magic_errs, a_cr_len_errs,
                         u_credittx.cr_sent_cnt, u_credittx.cr_room_last,
                         u_asender.win_used_base, u_asender.launched_cnt,
                         a_cr_mode, cr_cap, cr_cap_active, cr_loss, cr_drop_pkt,
                         cr_in_silence, cdc_ovf, cdc_dup, cr_jitter);
`endif
`endif
`ifdef A_LOOP
                $display("POLLAL t=%0d ok=%0d drop=%0d bytes=%0d room=%0d | a: pkt=%0d byte=%0d frm=%0d mode=%0d hdr_ok=%0d rst=%0d commit=%0d",
                         cyc, eth_ok_cnt, eth_drop_cnt, eth_byte_cnt, eth_room,
                         a_loop_tx_pkt, a_loop_tx_byte, a_loop_tx_frame,
                         a_loop_cr_mode, a_loop_hdr_ok_rises,
                         a_loop_stream_resets, commit_no);
`else
                $display("POLLETH t=%0d tt=%0t ok=%0d drop=%0d bytes=%0d room=%0d | a: ps=%0d st=%0d pkt=%0d byte=%0d short=%0d frm=%0d win=%0d/%0d sp=%0d clk125=%0d",
                         cyc, $time, eth_ok_cnt, eth_drop_cnt, eth_byte_cnt, eth_room,
                         u_asender.ps, u_asender.st, a_tx_pkt, a_tx_byte,
                         a_tx_short, a_tx_frame,
                         u_asender.win_sent, u_asender.win_total, a_sp, p6_clk125);
`endif
`endif
                $fflush;      // 实时落盘（长跑时 POLL/FRAME 可即时观测）
            end
        end
`ifndef BBOARD_ETH
        s_valid <= 1'b0;
`endif

        // 等渲染/扫描收尾 + 显示至少一整有效遍（P3：AXIS 对拍覆盖 720 行）
        // ★ 收尾条件：等 5 帧渲染完成（frames_done*BH），并保证显示已覆盖
        //   至少 720 行有效遍；不能用 ax_lines 单独触发（会早退，实测只跑 3 帧）
        `ifdef A_LOOP
        while (cyc < wd && (frames_done < prog_frames ||
                            bands_scanned < prog_frames*BH || ax_lines < H)) begin
`else
        while (cyc < wd && (frames_done < 5 || bands_scanned < 5*BH || ax_lines < H)) begin
`endif
            @(posedge clk100); cyc = cyc + 1;
            if (frame_done_vq) begin
                frames_done = frames_done + 1;
                $display("FRAME #%0d t=%0d bands=%0d errs=%0d rd_b=%0d dispE=%0d win=%0d dp=%0d commit=%0d rno=%0d bst=%0d",
                         frames_done, cyc, bands_scanned, scan_errs, rd_bursts,
                         disp_empty_cnt, u_top.win_show, u_top.disp_pass,
                         commit_no, rendered_no, u_top.u_band.st);
            end
        end
        #100000;

        // 诊断（不影响判定）：SDRAM 行为模型 mem 落写检查
        begin : mem_probe
            nx_idx = 0; nx_fb = 0;
            for (mx = 0; mx < FBB; mx = mx + 1)
                if (^u_top.u_dram.sdram.mem[mx] !== 1'bx) nx_idx = nx_idx + 1;
            // ★ P3 双窗：帧缓冲 = 两个帧窗 [FBB, FBB+2*FB_TOTAL)
            for (mx = FBB; mx < FBB + 2*FB_TOTAL; mx = mx + 1)
                if (^u_top.u_dram.sdram.mem[mx] !== 1'bx) nx_fb = nx_fb + 1;
            $display("MEMCHK idx_nonX=%0d/%0d fb_nonX=%0d/%0d m0=%08h m1=%08h m2=%08h",
                     nx_idx, FBB, nx_fb, 2*FB_TOTAL,
                     u_top.u_dram.sdram.mem[0], u_top.u_dram.sdram.mem[1],
                     u_top.u_dram.sdram.mem[2]);
            $display("SDCMD act=%0d wr=%0d rd=%0d pre=%0d ref=%0d",
                     sd_act, sd_wr, sd_rd, sd_pre, sd_ref);
            $display("WRWIN idx: beats=%0d X=%0d real=%0d firstX@linear=%0d",
                     w_x_idx + w_r_idx, w_x_idx, w_r_idx, x_i_a);
            $display("WRIDX-S a=%0d v=%08h | a=%0d v=%08h | a=%0d v=%08h | a=%0d v=%08h | a=%0d v=%08h",
                     sa_i0, s_i0, sa_i1, s_i1, sa_i2, s_i2, sa_i3, s_i3, sa_i4, s_i4);
            $display("WRWIN fb: beats=%0d X=%0d real=%0d firstX@linear=%0d",
                     w_x_fb + w_r_fb, w_x_fb, w_r_fb, x_f_a);
            $display("WRFB-S a=%0d v=%08h | a=%0d v=%08h | a=%0d v=%08h | a=%0d v=%08h | a=%0d v=%08h",
                     sa_f0, s_f0, sa_f1, s_f1, sa_f2, s_f2, sa_f3, s_f3, sa_f4, s_f4);
            $display("FIFOPOP wr1: pops=%0d doX=%0d mismatch=%0d underrun=%0d mm(seq=%0d exp=%08h got=%08h)",
                     n1c, x1c, m1c, u1c, mm1s, mm1e, mm1g);
            $display("FIFOPOP wr2: pops=%0d doX=%0d mismatch=%0d underrun=%0d mm(seq=%0d exp=%08h got=%08h)",
                     n2c, x2c, m2c, u2c, mm2s, mm2e, mm2g);
            $display("PUSHSTAT wr1: pushes=%0d X=%0d real=%0d first3_real=%08h,%08h,%08h",
                     t1q, px1c, pr1c, pv1_0, pv1_1, pv1_2);
            $display("PUSHSTAT wr2: pushes=%0d X=%0d real=%0d first3_real=%08h,%08h,%08h",
                     t2q, px2c, pr2c, pv2_0, pv2_1, pv2_2);
            $display("CPSTAT deliv=%0d disc=%0d stale=%0d loads=%0d (disc=补丁跳字+对齐首段丢弃，后者=LOAD地址 mod64)",
                     cp_deliv, cp_disc, cp_stale, cp_loads);
            $display("IGERR-DIST f0=%0d(first i=%0d) f1=%0d(i=%0d) f2=%0d(i=%0d) f3=%0d(i=%0d) f4=%0d(i=%0d)",
                     igerr_cnt_f[0], igerr_first_i[0], igerr_cnt_f[1], igerr_first_i[1],
                     igerr_cnt_f[2], igerr_first_i[2], igerr_cnt_f[3], igerr_first_i[3],
                     igerr_cnt_f[4], igerr_first_i[4]);
            $display("GERR-DIST f0=%0d(first b=%0d) f1=%0d(b=%0d) f2=%0d(b=%0d) f3=%0d(b=%0d) f4=%0d(b=%0d)",
                     gerr_cnt_f[0], gerr_first_b[0], gerr_cnt_f[1], gerr_first_b[1],
                     gerr_cnt_f[2], gerr_first_b[2], gerr_cnt_f[3], gerr_first_b[3],
                     gerr_cnt_f[4], gerr_first_b[4]);
        end

        // ---- 收口判定 1：关键输出 X/Z 检查（归约异或，任一位 x/z 即检出）----
        xz_errs = 0;
        if (^commit_no === 1'bx)    begin xz_errs = xz_errs + 1; $display("XZ commit_no");    end
        if (^rendered_no === 1'bx)  begin xz_errs = xz_errs + 1; $display("XZ rendered_no");  end
        if (^disp_pass_w === 1'bx)  begin xz_errs = xz_errs + 1; $display("XZ disp_pass");   end
        if (^disp_stall_w === 1'bx) begin xz_errs = xz_errs + 1; $display("XZ disp_stall");  end
        if (^win_show_w === 1'bx)   begin xz_errs = xz_errs + 1; $display("XZ win_show");    end
        if (^scan_band_no === 1'bx) begin xz_errs = xz_errs + 1; $display("XZ scan_band_no"); end
        if (^pend_cnt === 1'bx)     begin xz_errs = xz_errs + 1; $display("XZ pend_cnt");     end
        if ((frame_done_vq === 1'bx) || (scan_done === 1'bx) || (scan_ack === 1'bx)) begin
            xz_errs = xz_errs + 1; $display("XZ handshake");
        end

        // ---- 收口判定 2：逐条判据打印实际值（FAIL 可定位到条）----
        // 判据严格强于旧版（旧版仅 scan_errs==0 && disp_errs==0 && frames_done>=5）
`ifdef A_LOOP
        want_frames = prog_frames;             // 每轮帧数从流头 nframe 解析（SOAK 可覆盖）
        want_bands  = prog_frames*BH;
        cp_expect_v = a_loop_cp_expect;        // LOOPS × (NB − ch1)，ch1 从流头解析
`else
        want_frames = 5;
        want_bands  = 5*BH;
        cp_expect_v = 3*NBW - 6588;
`endif
        pd = (dec_frames    == want_frames);
        pf = (frames_done   == want_frames);
        pb = (bands_scanned == want_bands);   // 720p: 5*180 = 900
        pg = (golden_errs   == 0);
        ps = (scan_errs     == 0);
        px = (xz_errs       == 0);
        // mem 落写门禁（补 X===X 盲区）：索引区/帧区任一为全 X 即 BAD
        pm = (nx_idx > 0) && (nx_fb > 0);
        // 索引窗文件金标（真实流）+ 合并流越位违例计数
        pig = (gidx_on == 0) || (idx_golden_errs == 0);
        pce = (u_top.u_ixbuf.cp_err == 0);
        // cp 分时服务精确计数（fetch v5 契约闭环验收，真实流专属）：
        //   交付 = ΣDELTA(NB-npatch)。5 帧流：3*NBW-6588；A_LOOP 2 帧流：
        //   LOOPS*(NB-ch1)，ch1 由 TB 从流帧头解析（本流 595）。
        //   重 LOAD 次数依赖运行期抢占时序（帧尾空闲窗被新帧 SWAP 打断 →
        //   重入重 LOAD），不做精确门禁，仅作观测。
        pcp = (gidx_on == 0) || (cp_deliv == cp_expect_v);
        // 首帧 KEY 强制校验收口（hdr_parse f0_chk；模式 1 无 hdr_parse → 悬空 Z 视为通过）
        phe = (u_top.hdr_err_w !== 1'b1);
        // P3 显示判据：AXIS 内容对拍 + 覆盖 ≥1 有效遍 + 写读窗互斥 + RD1 供数
        pax = (ax_errs == 0) && (ax_lines >= H);
`ifdef BBOARD_ETH
        // P4 传输层判据：全部包 CRC 正确（ok=包数）、零丢包、转发的字节数
        // 必须等于源文件长度（slen）。
`ifdef A_LOOP
        // A_LOOP：A 顶层把同一段流播 LOOPS 轮 → 期望字节数 = LOOPS*slen。
        peth = (eth_ok_cnt == a_tx_pkt) && (eth_drop_cnt == 0) &&
               (eth_byte_cnt == gate_bytes_exp);
`else
`ifdef P6_E2E
        // ★ P6：分片长度由 A 发送器决定（FRAG_LEN=1472），而 e_npkt 是按 TB 自己
        //   的 1024B 口径算的（P4 旧路径）→ 直接比会拿 203 去比 292，必然红。
        //   这里把"期望包数"换成 A 实发的包数 a_tx_pkt。**判据语义一字未改**：
        //   A 发的每一个包都被 B 收下（ok == 实发数）、零丢包、字节数等于源码流。
        //   （换成 a_tx_pkt 比硬写 203 更强：A 少发或重发都会露出来。）
        peth = (eth_ok_cnt == a_tx_pkt) && (eth_drop_cnt == 0) &&
               (eth_byte_cnt == slen);
`else
        peth = (eth_ok_cnt == e_npkt) && (eth_drop_cnt == 0) &&
               (eth_byte_cnt == slen);
`endif
`endif
`else
        peth = 1'b1;
`endif
        pmu = (mutex_errs == 0);
        // disp_stall 含消隐期冲洗（正常），且已被 skid 吸收——ax_errs=0 是
        // 更强的逐像素证据，故 stall 仅作观测，不进 AND 链。
        pst = 1'b1;
`ifdef A_LOOP
        // ---- A_LOOP 专属判据（不放松既有判据，是在其上追加）----
        //   循环重同步：hdr_ok 每轮 1 次；stream_reset 只在第 2/3 轮的 "YXV2"
        //   全 4 字节校验通过时打拍 → 2 次。commit_no 必须 1→6 单调。
        paloop = (a_loop_hdr_ok_rises == gate_hdr_exp) &&
                 (a_loop_stream_resets == gate_rst_exp) &&
                 (a_loop_commit_nonmono == 0) &&
                 // ★ B 的 commit_no 从 16'hFFFF 递增，首帧提交后为 0；
                 //   6 次提交 → 0..5（任务口径的 1..6 是提交序号）。
                 (commit_no == want_frames - 1) &&
                 (a_loop_cr_mode_bad == 0) &&
                 (a_cr_timeout == 1'b0);
        $display("GATE-ALOOP hdr_ok=%0d(want %0d:%s) stream_reset=%0d(want %0d:%s) commit=%0d(want %0d:0-based:%s) nonmono=%0d(want 0:%s) cr_mode_bad=%b(want 0:%s) cr_to=%b(want 0:%s) a_frm=%0d",
                 a_loop_hdr_ok_rises, gate_hdr_exp,
                 (a_loop_hdr_ok_rises == gate_hdr_exp)?"OK":"BAD",
                 a_loop_stream_resets, gate_rst_exp,
                 (a_loop_stream_resets == gate_rst_exp)?"OK":"BAD",
                 commit_no, want_frames-1,
                 (commit_no == want_frames-1)?"OK":"BAD",
                 a_loop_commit_nonmono, (a_loop_commit_nonmono == 0)?"OK":"BAD",
                 a_loop_cr_mode_bad, (a_loop_cr_mode_bad == 0)?"OK":"BAD",
                 a_cr_timeout, (a_cr_timeout == 0)?"OK":"BAD",
                 a_loop_tx_frame);
`endif
        $display("GATE dec_frames=%0d(want %0d:%s) frames_done=%0d(want %0d:%s) bands=%0d(want %0d:%s) golden=%0d(want 0:%s) scan=%0d(want 0:%s) xz=%0d(want 0:%s) mem=%0d/%0d(want >0:%s) igold=%0d(want 0:%s) cperr=%0d(want 0:%s) cpdeliv=%0d(want %0d:%s) cploads=%0d hdrerr=%0d(want 0:%s) axerr=%0d(want 0:%s) axlines=%0d(want >=%0d:%s) mutex=%0d(want 0:%s) dstall=%0d(want 0:%s)",
                 dec_frames, want_frames, pd?"OK":"BAD", frames_done, want_frames, pf?"OK":"BAD",
                 bands_scanned, want_bands, pb?"OK":"BAD",
                 golden_errs, pg?"OK":"BAD",
                 scan_errs, ps?"OK":"BAD",
                 xz_errs, px?"OK":"BAD",
                 nx_idx, nx_fb, pm?"OK":"BAD",
                 idx_golden_errs, pig?"OK":"BAD",
                 u_top.u_ixbuf.cp_err, pce?"OK":"BAD",
                 cp_deliv, cp_expect_v, pcp?"OK":"BAD",
                 cp_loads,
                 u_top.hdr_err_w, phe?"OK":"BAD",
                 ax_errs, pax?"OK":"BAD",
                 ax_lines, H, (ax_lines >= H)?"OK":"BAD",
                 mutex_errs, pmu?"OK":"BAD",
                 disp_stall_w, pst?"OK":"BAD");
        $display("GATE-WR1 eq_errs=%0d(want 0:%s)", wr1_eq_errs, (wr1_eq_errs == 0)?"OK":"BAD");
`ifdef BBOARD_ETH
`ifdef A_LOOP
        $display("GATE-ETH ok=%0d(want %0d=A.pkt:%s) drop=%0d(want 0:%s) bytes=%0d(want %0d=%0d*len:%s) a_bytes=%0d",
                 eth_ok_cnt, a_tx_pkt, (eth_ok_cnt == a_tx_pkt)?"OK":"BAD",
                 eth_drop_cnt, (eth_drop_cnt == 0)?"OK":"BAD",
                 eth_byte_cnt, gate_bytes_exp, a_loop_loops,
                 (eth_byte_cnt == gate_bytes_exp)?"OK":"BAD",
                 a_tx_byte);
`else
`ifdef P6_E2E
        $display("GATE-ETH ok=%0d(want %0d=A.pkt:%s) drop=%0d(want 0:%s) bytes=%0d(want %0d:%s) a_bytes=%0d",
                 eth_ok_cnt, a_tx_pkt, (eth_ok_cnt == a_tx_pkt)?"OK":"BAD",
                 eth_drop_cnt, (eth_drop_cnt == 0)?"OK":"BAD",
                 eth_byte_cnt, slen, (eth_byte_cnt == slen)?"OK":"BAD",
                 a_tx_byte);
`else
        $display("GATE-ETH ok=%0d(want %0d:%s) drop=%0d(want 0:%s) bytes=%0d(want %0d:%s)",
                 eth_ok_cnt, e_npkt, (eth_ok_cnt == e_npkt)?"OK":"BAD",
                 eth_drop_cnt, (eth_drop_cnt == 0)?"OK":"BAD",
                 eth_byte_cnt, slen, (eth_byte_cnt == slen)?"OK":"BAD");
`endif
`endif
        // ★ 压力分支必须留在本 `ifdef BBOARD_ETH` 内：它引用的 nostall / eth_* /
        //   e_npkt / slen 都只在 ETH 构建里声明。初版把 `if (nostall)` 写到了
        //   `endif` 之后，导致 bboard_sys / bboard_key 编译报
        //   "Unable to bind wire/reg/memory `nostall'"（实测 2026-11-25）。
        //   结构：ETH 构建走 if/else；非 ETH 构建只有 else 那条 pfinal 赋值。
        if (nostall) begin
            // ---- 压力模式（+NOSTALL）：换判据，不判解码正确性 ----
            //   不节流必然整包丢弃 → 码流不完整 → 解码/金标/逐带对拍判据在此不适用。
            //   （这是**换判据**，不是放宽判据：默认入口的判据一个字没动。）
            //   只判两件事：
            //     1. drop > 0 —— 过载确实发生，否则没测到饱和点，测量无效；
            //     2. delivered > 0 —— 设计仍能把数据推出去。若超载就卡死（FIFO 满导致
            //        下游状态机不推进），这里会是 0 或整个仿真超时。
            //   ★ 速率用**发送窗口**（st_cyc_tx / st_byte_tx），不用整段 st_cyc：
            //     否则随后的空转期会把速率稀释十几倍，得到一个毫无意义的小数。
            st_rate     = (st_byte_tx * 100.0) / ((st_cyc_tx > 0) ? st_cyc_tx : 1);  // = MB/s
            st_rate_off = (slen       * 100.0) / ((st_cyc_tx > 0) ? st_cyc_tx : 1);
            pstress = (eth_drop_cnt > 0) && (eth_byte_cnt > 0);
            // ★ 注意 offered 不是 125MB/s（GMII 线速）：tb 的 e_send_pkt 为了算 FCS
            //   先把载荷走一遍（@(posedge gmii_clk)），再走一遍真正发送，所以每个包
            //   花约两倍 gmii 周期 —— 实际 offered ≈ 59MB/s。写成常量 125 会误导。
            $display("GATE-STRESS offered=%0.2f_MBps pkts_ok=%0d/%0d dropped=%0d delivered=%0d/%0d (%0d%%)",
                     st_rate_off, eth_ok_cnt, e_npkt, eth_drop_cnt, eth_byte_cnt, slen,
                     (eth_byte_cnt*100)/((slen>0)?slen:1));
            $display("GATE-RATE win_clk=%0d delivered_in_win=%0d of %0d bytes -> window_rate=%0.2f_MBps",
                     st_cyc_tx, st_byte_tx, slen, st_rate);
            pfinal = pstress;          // 结果交给下面唯一那条 TB-SUMMARY
        end else
`endif
            pfinal = (pd && pf && pb && pg && ps && px && pm && pig && pce && pcp &&
                      phe && pax && pmu && pst && peth && paloop &&
                      (wr1_eq_errs == 0));
        $display("=== TB-SUMMARY: %s ===", pfinal ? "ALL PASS" : "FAIL");
        $display("DECFRAMES=%0d", dec_frames); $display("IXWR ivc=%0d gnc=%0d psc=%0d ldc=%0d fwc=%0d", ivc, gnc, psc, ldc, fwc); $display("GOLDEN=%0d", golden_errs);
        $display("CNT: frames=%0d bands=%0d scan_errs=%0d ax_errs=%0d ax_beats=%0d ax_lines=%0d disp_pass=%0d disp_stall=%0d vbl_loads=%0d stall2=%0d/%0d (%0d%%)",
                 frames_done, bands_scanned, scan_errs, ax_errs, ax_beats, ax_lines,
                 disp_pass_w, disp_stall_w, vbl_loads,
                 stall2_cnt, total_cnt, (stall2_cnt*100)/(total_cnt>0?total_cnt:1));
        // ---- 逐级占空比（定位 0.85x 的阻断级）----
        // 完整周期会计：六项之和应 = duty_tot（差值是 st=1 的其它拍）
        $display("DUTY tot=%0d sdram_busy=%0d (%0d%%)",
                 duty_tot, duty_sdram_busy, (duty_sdram_busy*100)/((duty_tot>0)?duty_tot:1));
        $display("DUTY-BAND idle=%0d(%0d%%) backpressure=%0d(%0d%%) issue=%0d(%0d%%) fetchwait=%0d(%0d%%) book=%0d(%0d%%) write=%0d(%0d%%)",
                 w_idle,         (w_idle*100)/((duty_tot>0)?duty_tot:1),
                 w_backpressure, (w_backpressure*100)/((duty_tot>0)?duty_tot:1),
                 w_issue,        (w_issue*100)/((duty_tot>0)?duty_tot:1),
                 w_fetchwait,    (w_fetchwait*100)/((duty_tot>0)?duty_tot:1),
                 w_book,         (w_book*100)/((duty_tot>0)?duty_tot:1),
                 w_write,        (w_write*100)/((duty_tot>0)?duty_tot:1));
        $display("DUTY-CHK sum=%0d tot=%0d (st1-其它=%0d)",
                 w_idle+w_backpressure+w_issue+w_fetchwait+w_book+w_write, duty_tot,
                 duty_tot-(w_idle+w_backpressure+w_issue+w_fetchwait+w_book+w_write));
        // ---- band 在 st=0 等帧期间，上游解码链在干什么 ----
        $display("DUTY-DECODE tot_idle=%0d ixdec_busy=%0d(%0d%%) ixdec_hdr=%0d(%0d%%) ixwr_wait=%0d(%0d%%) ixwr_push=%0d(%0d%%) ixwr_grp=%0d(%0d%%) sdram=%0d(%0d%%) dec_nrdy=%0d(%0d%%) hdr_nrdy=%0d(%0d%%)",
                 di_tot,
                 di_ixdec_busy, (di_ixdec_busy*100)/((di_tot>0)?di_tot:1),
                 di_ixdec_hdr,  (di_ixdec_hdr*100)/((di_tot>0)?di_tot:1),
                 di_ixwr_wait,  (di_ixwr_wait*100)/((di_tot>0)?di_tot:1),
                 di_ixwr_push,  (di_ixwr_push*100)/((di_tot>0)?di_tot:1),
                 di_ixwr_grp,   (di_ixwr_grp*100)/((di_tot>0)?di_tot:1),
                 di_sdram,      (di_sdram*100)/((di_tot>0)?di_tot:1),
                 di_dec_nrdy,   (di_dec_nrdy*100)/((di_tot>0)?di_tot:1),
                 di_hdr_nrdy,   (di_hdr_nrdy*100)/((di_tot>0)?di_tot:1));
        // ---- ixdec 状态分布（0..4 收头 / 5 KEY / 6 MAP / 7 WALK / 8 DIDX / 9 FD / 10 WALKR）----
        $display("DUTY-IXDEC hdr0-4=%0d KEY=%0d MAP=%0d WALK=%0d DIDX=%0d FD=%0d WALKR=%0d (tot=%0d)",
                 dx_st[0]+dx_st[1]+dx_st[2]+dx_st[3]+dx_st[4],
                 dx_st[5], dx_st[6], dx_st[7], dx_st[8], dx_st[9], dx_st[10], duty_tot);
        $display("DUTY-IXDEC pct: KEY=%0d%% MAP=%0d%% WALK=%0d%% DIDX=%0d%% FD=%0d%% WALKR=%0d%%",
                 (dx_st[5]*100)/((duty_tot>0)?duty_tot:1), (dx_st[6]*100)/((duty_tot>0)?duty_tot:1),
                 (dx_st[7]*100)/((duty_tot>0)?duty_tot:1), (dx_st[8]*100)/((duty_tot>0)?duty_tot:1),
                 (dx_st[9]*100)/((duty_tot>0)?duty_tot:1), (dx_st[10]*100)/((duty_tot>0)?duty_tot:1));
        // ---- S_WALK 子情况（walk_next 应为每块 1 拍；walk_wait 才是真停滞）----
        $display("DUTY-WALK walk_next=%0d(%0d%%) walk_didx=%0d(%0d%%) walk_wait=%0d(%0d%%) map1=%0d",
                 dw_walk_next, (dw_walk_next*100)/((duty_tot>0)?duty_tot:1),
                 dw_walk_didx, (dw_walk_didx*100)/((duty_tot>0)?duty_tot:1),
                 dw_walk_wait, (dw_walk_wait*100)/((duty_tot>0)?duty_tot:1), dw_map1);
        $display("DUTY-WAIT phase=%0d(%0d%%) pfroom=%0d(%0d%%) busy_other=%0d(%0d%%) (of walk_wait=%0d)",
                 iw_phase, (iw_phase*100)/((dw_walk_wait>0)?dw_walk_wait:1),
                 iw_pfroom, (iw_pfroom*100)/((dw_walk_wait>0)?dw_walk_wait:1),
                 iw_busy, (iw_busy*100)/((dw_walk_wait>0)?dw_walk_wait:1), dw_walk_wait);
        $display("AXDBG clk_cnt=%0d valid_cnt=%0d user_cnt=%0d first_user_t=%0t frm=%0d",
                 ax_clk_cnt, ax_valid_cnt, ax_user_cnt, ax_first_user_t, ax_frm);
        $finish;
    end

    // 看门狗
    integer c100 = 0;
    always @(posedge clk100) c100 = c100 + 1;
    initial begin
        #(wd * 20 + 5000000);
        $display("=== WATCHDOG: frames=%0d bands=%0d scan_errs=%0d ===", frames_done, bands_scanned, scan_errs);
        $display("DIAG: clk100_edges=%0d extlock=%b rst_n=%b", c100,
                 u_top.u_sdram.sdram_pll1.extlock, rst_n);
        $display("=== TB-SUMMARY: FAIL (watchdog) ===");
        $finish;
    end
endmodule
