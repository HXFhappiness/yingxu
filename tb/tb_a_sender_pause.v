`timescale 1ns/1ps
// tb_a_sender_pause.v — P7-g2b：A 发送器"帧体暂停→恢复"单元验收
//
// 判据：
//   1. 帧体中间暂停 2 ms / 20 ms 后恢复，UDP 载荷字节与源文件**逐字节一致**
//      （等于"没有丢字节、没有跳段"）；
//   2. 暂停期间解析器**不进 PS_DONE**（旧实现的致命路径：暂停被当段尾，
//      恢复后只认新段 'Y'，永久停发）；
//   3. 暂停期间 src_ready 不为 1 的"空推"：源不前进、frag_mem 不清。
//
// 用法：+STREAM=out/soak_720_dbg0.yxv2 +PAUSE_AT=150000 +PAUSE_MS=2
//   PAUSE_AT 落在帧体（f1 帧头 147993..147997，帧体从 147998 起）。
module tb_a_sender_pause;
    reg clk125 = 1'b0;
    always #4.0 clk125 = ~clk125;

    reg rst_p = 1'b1;
    initial begin #100; rst_p = 1'b0; end

    localparam [47:0] B_MAC = 48'h00_0a_35_02_00_01;
    localparam [31:0] B_IP  = 32'hc0_a8_00_64;
    localparam [47:0] A_MAC = 48'h00_0a_35_02_00_02;
    localparam [31:0] A_IP  = 32'hc0_a8_00_65;

    // ---- 源文件 ----
    localparam SMAX = 1<<20;
    reg [7:0] smem [0:SMAX-1];
    integer slen, sp;

    // ---- 源：按握手喂字节；到 PAUSE_AT 暂停 PAUSE_LEN 拍 ----
    reg [7:0] src_data_r;
    reg       src_valid_r;
    reg       src_paused_r = 1'b0;
    wire      src_ready;
    integer   pause_at = 150000, pause_ms = 2, pause_len = 0;
    integer   pause_cnt = 0;
    reg       pause_done = 0;
    integer   ps_done_during_pause = 0;

    always @(posedge clk125) begin
        if (rst_p) begin
            src_valid_r <= 1'b0;
            src_paused_r <= 1'b0;
            sp <= 0; pause_cnt <= 0; pause_done <= 1'b0;
        end else if (src_paused_r) begin
            // 暂停：不喂新字节（对应播放器暂停后 src_valid=0）
            src_valid_r <= 1'b0;
            pause_cnt <= pause_cnt + 1;
            // 旧实现会在这里跳 PS_DONE —— 直接抓
            if (u_snd.ps == 3'd4) ps_done_during_pause = ps_done_during_pause + 1;   // PS_DONE=4
            if (pause_cnt >= pause_len) begin
                src_paused_r <= 1'b0;
                pause_done   <= 1'b1;
                $display("PAUSE-DONE t=%0t sp=%0d paused_cyc=%0d ps=%0d",
                         $time, sp, pause_cnt, u_snd.ps);
            end
        end else if (!pause_done && (sp >= pause_at)) begin
            src_valid_r  <= 1'b0;
            src_paused_r <= 1'b1;
            pause_cnt    <= 0;
            $display("PAUSE-START t=%0t sp=%0d ps=%0d", $time, sp, u_snd.ps);
        end else if (sp < slen) begin
            if (!src_valid_r) begin
                src_data_r  <= smem[sp];
                src_valid_r <= 1'b1;
            end else if (src_ready) begin
                sp         <= sp + 1;
                src_data_r <= smem[sp + 1];
            end
        end else
            src_valid_r <= 1'b0;
    end

    // ---- credit 注入（宽松）：每 128 拍 8 KB ----
    reg     inj_update = 1'b0;
    integer cr_div = 0;
    always @(posedge clk125) begin
        if (rst_p) begin cr_div <= 0; inj_update <= 1'b0; end
        else begin
            cr_div <= cr_div + 1;
            inj_update <= ((cr_div % 128) == 0);
        end
    end

    wire [31:0] tx_byte;
    wire [15:0] tx_pkt, tx_short, tx_frame;
    wire [1:0]  cr_mode;
    wire        cr_timeout;
    // +NOPROTO：模拟修复前行为（src_paused 恒 0），用于 RED 对照
    reg  noproto = 1'b0;
    initial if ($test$plusargs("NOPROTO")) noproto = 1'b1;
    wire src_paused_w = noproto ? 1'b0 : src_paused_r;

    wire [7:0]  gmii_txd;
    wire        gmii_txen;

    yx_a_vq_sender #(.USE_CREDIT (1), .CR_TMO_MS (10)) u_snd (
        .clk125       (clk125),
        .rst_p        (rst_p),
        .src_valid    (src_valid_r),
        .src_data     (src_data_r),
        .src_ready    (src_ready),
        .src_paused   (src_paused_w),
        .ctrl_busy    (1'b0),
        .tx_busy      (),
        .gmii_tx_clk  (),
        .gmii_txd     (gmii_txd),
        .gmii_txen    (gmii_txen),
        .tx_byte_cnt  (tx_byte),
        .tx_pkt_cnt   (tx_pkt),
        .tx_short_cnt (tx_short),
        .tx_frame_cnt (tx_frame),
        .cr_update    (inj_update),
        .cr_room      (16'd8192),
        .cr_timeout_seen (cr_timeout),
        .cr_mode      (cr_mode)
    );

    // ---- 收侧：厂商 RX 解出 UDP 载荷，与源逐字节比对 ----
    wire        pv;
    wire [7:0]  pdat;
    wire [15:0] rx_len;
    wire        op_done, pkt_err;
    wire [31:0] crc_dbg;

    eth_udp_rx_gmii u_rx (
        .reset_p         (rst_p),
        .local_mac       (B_MAC),
        .local_ip        (B_IP),
        .local_port      (16'd5000),
        .clk125m_o       (),
        .exter_mac       (),
        .exter_ip        (),
        .exter_port      (),
        .rx_data_length  (rx_len),
        .data_overflow_i (1'b0),
        .payload_valid_o (pv),
        .payload_dat_o   (pdat),
        .one_pkt_done    (op_done),
        .pkt_error       (pkt_err),
        .debug_crc_check (crc_dbg),
        .gmii_rx_clk     (clk125),
        .gmii_rxdv       (gmii_txen),
        .gmii_rxd        (gmii_txd)
    );

    integer rx_idx = 0, rx_errs = 0, pkts = 0, badpkt = 0;
    always @(posedge clk125) begin
        if (pv) begin
            if (rx_idx < slen) begin
                if (pdat !== smem[rx_idx]) begin
                    rx_errs = rx_errs + 1;
                    if (rx_errs <= 8)
                        $display("PAUSE-BYTE-ERR idx=%0d got=%02x want=%02x", rx_idx, pdat, smem[rx_idx]);
                end
            end
            rx_idx = rx_idx + 1;
        end
        if (op_done) begin
            pkts = pkts + 1;
            if (pkt_err) badpkt = badpkt + 1;
        end
    end

    // ---- 收口 ----
    integer wait_cnt = 0;
    integer rx_last = -1, rx_stall = 0;
    reg [255:0] path;
    initial begin : done
        integer f;
        if (!$value$plusargs("STREAM=%s", path)) begin
            $display("TB-ERR: +STREAM 必需"); $finish;
        end
        if (!$value$plusargs("PAUSE_AT=%d", pause_at)) pause_at = 150000;
        if (!$value$plusargs("PAUSE_MS=%d", pause_ms)) pause_ms = 2;
        pause_len = pause_ms * 125000;      // ms → clk125 拍
        f = $fopen(path, "rb");
        if (f == 0) begin $display("TB-ERR: 打不开 %0s", path); $finish; end
        slen = $fread(smem, f);
        $fclose(f);
        $display("SENDER-PAUSE stream=%0dB pause_at=%0d pause=%0d ms (%0d cyc)",
                 slen, pause_at, pause_ms, pause_len);

        wait (pause_done === 1'b1);
        // 等全部字节收完；若 20 万拍内没有任何新字节 → 判卡死（修复前行为）
        rx_last = -1; rx_stall = 0;
        while ((rx_idx < slen) && (wait_cnt < 20000000)) begin
            @(posedge clk125); wait_cnt = wait_cnt + 1;
            if (rx_idx == rx_last) rx_stall = rx_stall + 1;
            else begin rx_stall = 0; rx_last = rx_idx; end
            if (rx_stall > 200000) begin
                $display("SENDER-PAUSE: RX STALLED at %0d/%0d (no new bytes for 200k cycles)",
                         rx_idx, slen);
                wait_cnt = 20000000;   // 跳出
            end
        end
        repeat (2000) @(posedge clk125);
        $display("SENDER-PAUSE rx_idx=%0d(want %0d) errs=%0d pkts=%0d badpkt=%0d tx_byte=%0d ps_done_during_pause=%0d",
                 rx_idx, slen, rx_errs, pkts, badpkt, tx_byte, ps_done_during_pause);
        if ((rx_idx == slen) && (rx_errs == 0) && (badpkt == 0) && (ps_done_during_pause == 0))
            $display("=== TB-SENDER-PAUSE: PASS ===");
        else
            $display("=== TB-SENDER-PAUSE: FAIL ===");
        $finish;
    end

    initial begin
        #800000000;   // 800 ms 兜底
        $display("=== TB-SENDER-PAUSE: FAIL (watchdog) rx_idx=%0d sp=%0d ps=%0d ===", rx_idx, sp, u_snd.ps);
        $finish;
    end
endmodule
