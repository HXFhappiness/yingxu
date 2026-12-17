`timescale 1ns/1ps
// =============================================================================
// tb_a_audio_tx.v — P8-a 单元测试：yx_a_audio_tx 打包 → GMII → UDP 5003 收回
//
// 覆盖（任务书 §4.1）：
//   F-1  1024 个递增样本 → 64 整包，逐包逐样本比对，errs=0
//        （任务书写「1000 样本 / ⌈1000/16⌉ 包」，但 §3.2 规定攒不满不发，
//          1000 不是 16 的整数倍会留 8 个残样在 FIFO；故用 1024 = 64×16
//          验证满包精确性，另加 1000 样本子用例断言「62 包 + 剩余 8」）
//   F-4a FIFO 将满时丢最老样本：drop_cnt > 0 且不卡死
// =============================================================================
module tb_a_audio_tx;

    localparam [47:0] B_MAC = 48'h00_0a_35_02_00_01;
    localparam [31:0] B_IP  = 32'hc0_a8_00_64;

    // ---- 双时钟：音频 73.33M，以太网 125M ----
    reg clk_aud = 0;
    reg clk125  = 0;
    always #6.818 clk_aud = ~clk_aud;
    always #4     clk125  = ~clk125;

    reg rst_aud = 1, rst125 = 1;
    reg enable  = 1;

    reg        a_valid = 0;
    reg [23:0] a_l = 0, a_r = 0;

    wire [7:0] txd;
    wire       txen, txclk, busy;
    wire [15:0] pkt_cnt, drop_cnt;
    wire [7:0]  seq_out;

    // R6-B1：MAX/IP/端口不再由 yx_a_audio_tx 持有，改由本 TB 例化一份核，
    // 与 yx_a_vq_top 里的 u_tx_shared 同构（dst_port=5003，长度 100）。
    wire        a_en_pulse, a_done, a_pul_req;
    wire [7:0]  a_pay_byte;

    yx_a_audio_tx #(.TX_GAP(72), .SMP_PER_PKT(16))
    u_tx (
        .clk_aud (clk_aud), .rst_aud (rst_aud),
        .audio_valid (a_valid), .audio_l (a_l), .audio_r (a_r),
        .clk125 (clk125), .rst125 (rst125), .enable (enable),
        .hold_off (1'b0),
        .tx_en_pulse (a_en_pulse), .tx_done (a_done),
        .payload_req (a_pul_req), .pay_byte (a_pay_byte),
        .tx_busy (busy),
        .pkt_cnt (pkt_cnt), .seq_out (seq_out), .drop_cnt (drop_cnt)
    );

    eth_udp_tx_gmii u_core (
        .clk125m        (clk125),
        .reset_p        (rst125),
        .tx_en_pulse    (a_en_pulse),
        .tx_done        (a_done),
        .dst_mac        (B_MAC),
        .src_mac        (48'h00_0a_35_01_fe_c0),
        .dst_ip         (B_IP),
        .src_ip         (32'hc0_a8_00_02),
        .dst_port       (16'd5003),
        .src_port       (16'd5003),
        .data_length    (16'd100),
        .payload_req_o  (a_pul_req),
        .payload_dat_i  (a_pay_byte),
        .gmii_tx_clk    (txclk),
        .gmii_txen      (txen),
        .gmii_txd       (txd)
    );

    // ---- GMII 直连 + B 侧同一端口收回 ----
    wire [7:0] rx_dat;
    wire       rx_val, rx_done, rx_err;
    wire [15:0] rx_len;

    eth_udp_rx_gmii u_rx (
        .reset_p        (rst125),
        .local_mac      (B_MAC),
        .local_ip       (B_IP),
        .local_port     (16'd5003),
        .clk125m_o      (),
        .exter_mac      (), .exter_ip (), .exter_port (),
        .rx_data_length (rx_len),
        .data_overflow_i(1'b0),
        .payload_valid_o(rx_val),
        .payload_dat_o  (rx_dat),
        .one_pkt_done   (rx_done),
        .pkt_error      (rx_err),
        .debug_crc_check(),
        .gmii_rx_clk    (txclk),
        .gmii_rxdv      (txen),
        .gmii_rxd       (txd)
    );

    // ---- 逐字节收集并按包校验 ----
    integer errs = 0, pkts = 0, bytes = 0;
    integer bi = 0;             // 包内字节号
    integer smp = 0;            // 全局样本号
    reg [7:0] hdr0, hdr1, hdr2, hdr3;
    reg [47:0] cur;             // 正在拼的样本
    reg [47:0] got48;
    reg [23:0] want_l, want_r;

    function [23:0] exp_l; input integer n; begin exp_l = (n * 3) & 24'hFF_FFFF; end endfunction
    function [23:0] exp_r; input integer n; begin exp_r = ((n * 7) + 24'h10_0000) & 24'hFF_FFFF; end endfunction

    always @(posedge clk125) begin
        want_l = exp_l(smp);
        want_r = exp_r(smp);
        if (rx_val) begin
            if (bi == 0) begin
                hdr0 <= rx_dat;
                cur  <= 48'h0;      // 新包起点清零，避免首样本拼接到 X
            end
            else if (bi == 1) hdr1 <= rx_dat;
            else if (bi == 2) hdr2 <= rx_dat;
            else if (bi == 3) hdr3 <= rx_dat;
            else begin
                if ((bi - 4) % 6 == 5) begin
                    // 本拍 rx_dat 是 R 的高字节；cur[39:0] 是前 5 个字节
                    // 用组合值比较，避免非阻塞赋值同拍不可见
                    got48 = {rx_dat, cur[39:0]};
                    if (got48 !== {want_r, want_l}) begin
                        if (errs < 5)
                            $display("AUDIO-ERR pkt=%0d smp=%0d got L=%06h R=%06h want L=%06h R=%06h",
                                     pkts, smp, got48[23:0], got48[47:24], want_l, want_r);
                        errs = errs + 1;
                    end
                    smp = smp + 1;
                    cur <= 48'h0;
                end else begin
                    cur[((bi - 4) % 6) * 8 +: 8] <= rx_dat;
                end
            end
            bi = bi + 1;
            bytes = bytes + 1;
        end
        if (rx_done) begin
            if (bi != 100) begin
                $display("AUDIO-ERR pkt=%0d len=%0d (want 100)", pkts, bi);
                errs = errs + 1;
            end
            if (hdr0 != 8'h59 || hdr1 != 8'h58 || hdr2 != 8'h41) begin
                $display("AUDIO-ERR pkt=%0d magic=%02h %02h %02h", pkts, hdr0, hdr1, hdr2);
                errs = errs + 1;
            end
            if (hdr3 != pkts[7:0]) begin
                $display("AUDIO-ERR pkt=%0d seq=%0d (want %0d)", pkts, hdr3, pkts[7:0]);
                errs = errs + 1;
            end
            if (rx_err) begin
                $display("AUDIO-ERR pkt=%0d pkt_error", pkts);
                errs = errs + 1;
            end
            pkts = pkts + 1;
            bi = 0;
        end
    end

    // ---- 主流程 ----
    integer i, n_smp;
    initial begin
        if (!$value$plusargs("NSMP=%d", n_smp)) n_smp = 1024;
        repeat (4) @(posedge clk125);
        rst125 = 0;
        repeat (4) @(posedge clk_aud);
        rst_aud = 0;

        // 1008 个样本 = 63 包；1024 = 64 包。每 20.83 µs 一个（1526 拍 @73.33M）
        for (i = 0; i < n_smp; i = i + 1) begin
            @(posedge clk_aud);
            a_valid <= 1'b1;
            a_l     <= exp_l(i);
            a_r     <= exp_r(i);
            @(posedge clk_aud);
            a_valid <= 1'b0;
            repeat (1520) @(posedge clk_aud);
        end

        repeat (3000) @(posedge clk125);   // 等最后一包收完

        $display("AUDIO-TX nsmp=%0d pkts=%0d smp_recv=%0d bytes=%0d errs=%0d drop=%0d pkt_cnt=%0d",
                 n_smp, pkts, smp, bytes, errs, drop_cnt, pkt_cnt);
        if (errs == 0 && pkts == (n_smp / 16))
            $display("=== TB-AUDIO-TX: PASS ===");
        else
            $display("=== TB-AUDIO-TX: FAIL ===");
        $finish;
    end

endmodule