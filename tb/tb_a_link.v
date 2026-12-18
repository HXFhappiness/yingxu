// tb_a_link.v — A 板 P7-e2 链路单测（SRC_MEM 源 + GMII 层逐字节比对）
//
// 架构：
//   TB 文件字节 → yx_a_vq_top.mem_* (50M) → 异步 FIFO → sender (125M)
//                                                        │
//                                      dbg_gmii_txd/txen (GMII)
//                                                        │
//                                      eth_udp_rx_gmii（TB 内）
//                                                        │
//                                      payload_valid/data → rmem
//
// ★ 为什么不在 RGMII 引脚做环回：
//   tb/bshims/ODDR_0.v / IDDR_0.v 明确只保证"能例化、不产生 X"，
//   RGMII 的字节级正确性由既有 IP + TD/板级保证。这里的"线序"取 sender
//   的 GMII 输出（RGMII 之前的最后一级 SDR 字节），与 p6_e2e 的判据同口径。
//
// 判据：
//   1. RX 侧重组 payload 与源 .yxv2 逐字节一致，字节数 == 文件长度；
//   2. 帧数 == 文件头 nframe（默认 5），点对点包数 == sender tx_pkt_cnt；
//   3. pkt_error == 0（CRC/长度）；
//   4. credit 模式：正常注入 → cr_mode==CREDIT(0)；
//      +NOCREDIT → cr_mode==DEGRADED(1) 且仍能发完（不冻结）；
//   5. exter_mac/ip/port == sender 的 SRC 身份。
//
// 运行：
//   vvp a_link.vvp +STREAM=out/vp_720_5f.yxv2
//   vvp a_link.vvp +STREAM=out/vp_720_5f.yxv2 +NOCREDIT
`timescale 1ns/1ps

module tb_a_link;
    localparam [47:0] DST_MAC  = 48'h00_0a_35_02_00_01;
    localparam [31:0] DST_IP   = 32'hc0_a8_00_64;
    localparam [15:0] DST_PORT = 16'd5000;
    localparam [47:0] SRC_MAC  = 48'h00_0a_35_02_00_02;
    localparam [31:0] SRC_IP   = 32'hc0_a8_00_65;
    localparam [15:0] SRC_PORT = 16'd5001;

    reg clk50 = 1'b0;
    always #10 clk50 = ~clk50;          // 50 MHz

    reg rst_n = 1'b0;
    initial begin #200; rst_n = 1'b1; end

    // ---- 源文件 ----
    reg  [7:0] smem [0:1048575];
    reg  [7:0] rmem [0:1048575];
    integer slen, sf, rn, i;
    reg [255:0] path;
    integer no_credit = 0;

    initial begin
        if (!$value$plusargs("STREAM=%s", path)) begin
            $display("TB-ERR: +STREAM required"); $finish;
        end
        if ($test$plusargs("NOCREDIT")) no_credit = 1;
        sf = $fopen(path, "rb");
        if (sf == 0) begin $display("TB-ERR: cannot open %0s", path); $finish; end
        slen = $fread(smem, sf);
        $fclose(sf);
        rn = 0;
        $display("LINK stream=%0s bytes=%0d no_credit=%0d", path, slen, no_credit);
    end

    // ---- DUT ----
    reg         mem_valid;
    reg  [7:0]  mem_data;
    wire        mem_ready;

    reg         inj_update;
    wire        clk125 = u_dut.clk125;

    wire [31:0] tx_byte_cnt;
    wire [15:0] tx_pkt_cnt, tx_frame_cnt;
    wire [1:0]  cr_mode;
    wire        cr_timeout_seen;
    wire        phy_cfg_done, phy_cfg_skip;
    wire [15:0] phy_rxcr;

    wire [7:0]  dbg_txd;
    wire        dbg_txen;

    yx_a_vq_top #(
        .SRC_MEM      (1),
        .CR_TMO_MS    (1),          // 仿真加速：1 ms 超时
        .DEGRADED_KBPS(50000),      // 仿真加速：DEGRADED 50 MB/s
        .CR_PACE_DIV  (1),
        .T_KEY_CYC    (200000),     // 仿真加速：开环帧节流（≥ 窗口字节数）
        .T_DELTA_CYC  (100000),
        .PRO_CYC      (100000)
    ) u_dut (
        .clk50        (clk50),
        .rst_n        (rst_n),
        .sd_mosi      (),
        .sd_sclk      (),
        .sd_cs_n      (),
        .sd_miso      (1'b0),
        .mem_valid    (mem_valid),
        .mem_data     (mem_data),
        .mem_ready    (mem_ready),
        .key_next     (1'b0),
        .key_prev     (1'b0),
        .key_enter    (1'b0),
        .key_play_pause(1'b0),
        .key_back     (1'b0),
        .sw_loop      (1'b0),
        .force_degraded(1'b0),
        .menu_addr    (9'd0),
        .eth_rxc      (1'b0),
        .eth_rxd      (4'd0),
        .eth_rxdv     (1'b0),
        .eth_gtxc     (),
        .eth_txd      (),
        .eth_txen     (),
        .eth_mdc      (),
        .eth_mdio     (),
        .eth_rst_n    (),
        .inj_cr_update(inj_update),
        .inj_cr_room  (16'd8192),
        .inj_cr_en    (1'b1),
        .tx_byte_cnt  (tx_byte_cnt),
        .tx_pkt_cnt   (tx_pkt_cnt),
        .tx_frame_cnt (tx_frame_cnt),
        .cr_mode      (cr_mode),
        .cr_timeout_seen(cr_timeout_seen),
        .phy_cfg_done (phy_cfg_done),
        .phy_cfg_skip (phy_cfg_skip),
        .phy_rxcr_r   (phy_rxcr),
        .dbg_gmii_txd (dbg_txd),
        .dbg_gmii_txen(dbg_txen),
        // ★ R8：P8-f 新增的音频端口必须接死。悬空会让 u_audio_tx 的
        //   audio_valid/clk 变 X，经 line_busy_w 干扰视频发送。
        //   本 TB 不测音频：audio_valid 恒 0 → 永远攒不满 → 对线上完全透明。
        .audio_valid  (1'b0),
        .audio_l      (24'd0),
        .audio_r      (24'd0),
        .audio_clk    (clk125)
    );

    // ---- 源驱动：50M 域，握手拍预取下一字节 ----
    integer sp;
    reg     src_done = 1'b0;        // ★ R8：源已送完（原逻辑会在 mem_valid 拉低后
                                    //   重生 smem[0]，形成无限重播 → rn 涨 10.7 倍）
    always @(posedge clk50) begin
        if (!rst_n) begin
            sp        <= 0;
            mem_valid <= 1'b0;
            mem_data  <= 8'd0;
            src_done  <= 1'b0;
        end else if (slen == 0) begin
            mem_valid <= 1'b0;
        end else if (src_done) begin
            mem_valid <= 1'b0;
        end else if (!mem_valid) begin
            mem_data  <= smem[0];
            mem_valid <= 1'b1;
            sp        <= 1;
        end else if (mem_ready) begin
            if (sp < slen) begin
                mem_data <= smem[sp];
                sp       <= sp + 1;
            end else begin
                mem_valid <= 1'b0;
                src_done  <= 1'b1;      // ★ R8：源只送一遍，不许绕回
            end
        end
    end

    // ---- credit 注入：正常模式每 128 拍给 8 KB；+NOCREDIT 从不给 ----
    integer cr_div;
    always @(posedge clk125) begin
        if (u_dut.rst_p) begin
            cr_div     <= 0;
            inj_update <= 1'b0;
        end else begin
            cr_div <= cr_div + 1;
            if (!no_credit && (cr_div % 128 == 0))
                inj_update <= 1'b1;
            else
                inj_update <= 1'b0;
        end
    end

    // ---- UDP 接收（GMII 层，不经过 RGMII shim）----
    wire        rx_clk;
    wire        pvalid;
    wire [7:0]  pdata;
    wire        pkt_done, pkt_err;
    wire [47:0] ext_mac;
    wire [31:0] ext_ip;
    wire [15:0] ext_port;
    wire [15:0] rx_len;

    eth_udp_rx_gmii u_udprx (
        .reset_p        (u_dut.rst_p),
        .local_mac      (DST_MAC),
        .local_ip       (DST_IP),
        .local_port     (DST_PORT),
        .clk125m_o      (rx_clk),
        .exter_mac      (ext_mac),
        .exter_ip       (ext_ip),
        .exter_port     (ext_port),
        .rx_data_length (rx_len),
        .data_overflow_i(1'b0),
        .payload_valid_o(pvalid),
        .payload_dat_o  (pdata),
        .one_pkt_done   (pkt_done),
        .pkt_error      (pkt_err),
        .debug_crc_check(),
        .gmii_rx_clk    (clk125),
        .gmii_rxdv      (dbg_txen),
        .gmii_rxd       (dbg_txd)
    );

    integer npkt = 0, nerr = 0;
    always @(posedge rx_clk) begin
        if (pvalid) begin
            rmem[rn] <= pdata;
            rn <= rn + 1;
        end
        if (pkt_done) npkt <= npkt + 1;
        if (pkt_err)  nerr <= nerr + 1;
    end

    // ---- 收尾与判据 ----
    integer exp_frames, max_cyc, cyc, idle, errs, checks;
    integer first_bad;
    reg     done_seen;

    task chk;
        input cond;
        input [8*64-1:0] name;
        begin
            checks = checks + 1;
            if (!cond) begin
                errs = errs + 1;
                $display("  FAIL: %0s", name);
            end else
                $display("  ok  : %0s", name);
        end
    endtask

    initial begin
        // 等文件读完（initial 里的 $fread 在 time 0 完成；双保险）
        wait (slen > 0);
        wait (rst_n === 1'b1);
        repeat (200) @(posedge clk125);

        exp_frames = smem[12] | (smem[13] << 8);
        $display("LINK expect frames=%0d bytes=%0d", exp_frames, slen);

        // 等到 payload 收齐且发送侧空闲；最多 20M clk125（160 ms）
        done_seen = 1'b0;
        idle      = 0;
        for (cyc = 0; cyc < 8_000_000; cyc = cyc + 1) begin
            @(posedge clk125);
            if ((cyc % 250000) == 0)
                $display("PROG cyc=%0d rn=%0d npkt=%0d txp=%0d txf=%0d mode=%0d smode=%0d st=%0d sp=%0d mv=%0d mr=%0d",
                         cyc, rn, npkt, tx_pkt_cnt, tx_frame_cnt, cr_mode,
                         u_dut.u_sender.mode, u_dut.u_sender.st, sp, mem_valid, mem_ready);
            if ((rn >= slen) && (npkt >= tx_pkt_cnt) && (u_dut.u_sender.st === 2'd0)) begin
                idle = idle + 1;
                if (idle > 20000) begin done_seen = 1'b1; cyc = 8_000_000; end
            end else
                idle = 0;
        end

        $display("LINK rn=%0d npkt=%0d tx_pkt=%0d tx_frame=%0d rxerr=%0d cr_mode=%0d tmo=%0d ext=%02x%02x%02x%02x%02x%02x ip=%08x port=%0d",
                 rn, npkt, tx_pkt_cnt, tx_frame_cnt, nerr, cr_mode, cr_timeout_seen,
                 ext_mac[47:40], ext_mac[39:32], ext_mac[31:24], ext_mac[23:16],
                 ext_mac[15:8], ext_mac[7:0], ext_ip, ext_port);

        errs = 0; checks = 0; first_bad = -1;
        for (i = 0; i < slen; i = i + 1)
            if (rmem[i] !== smem[i]) begin
                if (first_bad < 0) first_bad = i;
                errs = errs + 1;
            end

        chk(done_seen === 1'b1, "run finished (payload complete + sender idle)");
        chk(rn === slen, "payload byte count == source length");
        chk(errs === 0, "payload bytes equal source (first_bad reported below)");
        if (first_bad >= 0)
            $display("LINK first_bad=%0d exp=%02x got=%02x", first_bad, smem[first_bad], rmem[first_bad]);
        chk(tx_frame_cnt === exp_frames[15:0], "frame count == header nframe");
        chk(npkt === tx_pkt_cnt, "RX packet count == sender tx_pkt_cnt");
        chk(nerr === 0, "no packet errors (CRC/length)");
        if (no_credit) begin
            chk(cr_mode === 2'd1, "DEGRADED mode after credit silence");
            chk(cr_timeout_seen === 1'b1, "cr_timeout_seen sticky");
        end else begin
            chk(cr_mode === 2'd0, "CREDIT mode");
            chk(cr_timeout_seen === 1'b0, "no credit timeout");
        end
        chk(ext_mac === SRC_MAC, "exter_mac == A source MAC");
        chk(ext_ip === SRC_IP, "exter_ip == A source IP");
        chk(ext_port === SRC_PORT, "exter_port == A source port");

        $display("LINK checks=%0d errs=%0d", checks, errs);
        if (errs == 0) $display("TB-SUMMARY: ALL PASS");
        else           $display("TB-SUMMARY:     FAIL");
        $finish;
    end
endmodule