`timescale 1ns/1ps
// tb_pause_proto.v — P7-g2b 控制通道单元测试（A 编码 → GMII → B 解码 → hold）
//
// 覆盖：
//   1. 空闲不发包；
//   2. PAUSE → pause_lvl/hold 置位，延迟可测；
//   3. 暂停期间每 REPEAT_CYC 重发（计数 + 时间隔）；
//   4. RESUME → 电平清零；
//   5. 丢 PAUSE：整包被丢弃时 B 收不到（计数不增、hold=0）——这是"不发
//      PAUSE 必须 FAIL"负对照的等效证明；
//   6. 丢 RESUME：hold 保持，但**任一数据字节到达**即解除（自动恢复）；
//   7. seq 递增与 8 位回绕：多包后 A 的 ctrl_seq 与 B 的 last_seq 一致。
//
// 说明：GMII 线上插一个"丢弃闸门"（drop_en），只在 TB 内使用，不改 RTL。
module tb_pause_proto;
    localparam [47:0] A_MAC = 48'h00_0a_35_01_fe_c0;
    localparam [31:0] A_IP  = 32'hc0_a8_00_02;
    localparam [47:0] B_MAC = 48'h00_0a_35_02_00_01;
    localparam [31:0] B_IP  = 32'hc0_a8_00_64;

    reg clk = 0;
    always #4 clk = ~clk;                  // 125 MHz
    reg rst_p = 1;
    reg rst_n = 0;

    // ---------------- A 侧 ----------------
    reg  paused = 0, enable = 1, data_busy = 0;
    wire [7:0] ctl_txd;
    wire ctl_txen, ctl_clk, ctrl_busy;
    wire [15:0] ctl_pkt_cnt, ctl_pause_cnt, ctl_resume_cnt;
    wire [7:0]  ctl_seq;

    // R6-B1：核提到顶层共用后，本 TB 自己例化一份（24 B / 5002）。
    wire        ctl_en_pulse, ctl_done, ctl_pul_req;
    wire [7:0]  ctl_pay_byte;

    yx_a_ctrl_tx #(
        .REPEAT_CYC (2_000)          // 16 us @125M（单元测试缩短；板上默认 10 ms）
    ) u_tx (
        .clk125 (clk), .rst_p (rst_p),
        .paused (paused), .enable (enable), .data_busy (data_busy),
        .buf_empty (1'b1),           // R6-B1：单元测试里无分片 FIFO，视为已排空
        .tx_en_pulse (ctl_en_pulse), .tx_done (ctl_done),
        .payload_req (ctl_pul_req), .pay_byte (ctl_pay_byte),
        .ctrl_busy (ctrl_busy),
        .ctrl_pkt_cnt (ctl_pkt_cnt), .ctrl_seq (ctl_seq),
        .pause_tx_cnt (ctl_pause_cnt), .resume_tx_cnt (ctl_resume_cnt)
    );

    // R6-B1：核提到顶层共用后，本 TB 自己例化一份（24 B / 5002）。
    eth_udp_tx_gmii u_core (
        .clk125m        (clk),
        .reset_p        (rst_p),
        .tx_en_pulse    (ctl_en_pulse),
        .tx_done        (ctl_done),
        .dst_mac        (B_MAC),
        .src_mac        (A_MAC),
        .dst_ip         (B_IP),
        .src_ip         (A_IP),
        .dst_port       (16'd5002),
        .src_port       (16'd5002),
        .data_length    (16'd24),
        .payload_req_o  (ctl_pul_req),
        .payload_dat_i  (ctl_pay_byte),
        .gmii_tx_clk    (ctl_clk),
        .gmii_txen      (ctl_txen),
        .gmii_txd       (ctl_txd)
    );

    // ---------------- GMII 丢弃闸门 ----------------
    reg drop_en = 0;
    wire [7:0] rx_txd;
    assign rx_txd = ctl_txd;   // ★ 必须显式 8 位：带初值的 wire 在 Verilog 里是 1 位
    wire rx_txen = ctl_txen & ~drop_en;

    // ---------------- B 侧 ----------------
    wire pause_lvl, pause_pulse;
    wire [15:0] b_pause_cnt, b_resume_cnt, b_hb_cnt, b_bad_cnt;
    wire [7:0]  b_last_seq;

    yx_b_ctrl_rx #(.LOCAL_PORT (16'd5002)) u_rx (
        .rst_n       (rst_n),
        .gmii_rx_clk (clk),
        .gmii_rxd    (rx_txd),
        .gmii_rxdv   (rx_txen),
        .local_mac   (B_MAC),
        .local_ip    (B_IP),
        .pause_lvl   (pause_lvl),
        .pause_pulse (pause_pulse),
        .pause_cnt   (b_pause_cnt),
        .resume_cnt  (b_resume_cnt),
        .hb_cnt      (b_hb_cnt),
        .bad_cnt     (b_bad_cnt),
        .last_seq    (b_last_seq),
        .rx_clk125   ()
    );

    reg data_valid = 0;
    wire hold;
    yx_b_pause_hold u_hold (
        .clk        (clk),
        .rst_n      (rst_n),
        .pause_lvl   (pause_lvl),
        .pause_pulse (pause_pulse),
        .data_valid  (data_valid),
        .pause_hold (hold)
    );

    integer errors = 0;
    integer n_pause0 = 0, n_resume0 = 0;
    integer tmo;
    task chk;
        input cond;
        input [8*40-1:0] msg;
        begin
            if (!cond) begin
                errors = errors + 1;
                $display("PAUSE-PROTO-ERR: %0s (t=%0t)", msg, $time);
            end
        end
    endtask

    task wait_hold;
        input want;
        begin
            tmo = 0;
            while (hold !== want && tmo < 200000) begin @(posedge clk); tmo = tmo + 1; end
        end
    endtask

    // ★ 驱动必须错开 posedge：initial 块在 posedge 上恢复时用阻塞赋值改
    //   paused/drop_en，会与 DUT 的 posedge 采样竞争（实测脉冲被吞）。
    task set_paused;
        input v;
        begin @(negedge clk); paused <= v; end
    endtask
    task set_drop;
        input v;
        begin @(negedge clk); drop_en <= v; end
    endtask

    task pulse_data;            // 模拟一个视频字节到达
        begin
            @(posedge clk); data_valid <= 1'b1;
            @(posedge clk); data_valid <= 1'b0;
        end
    endtask

    initial begin
        repeat (10) @(posedge clk);
        rst_p = 0; rst_n = 1;
        repeat (20) @(posedge clk);

        // ---- 1) 空闲不发包 ----
        repeat (5000) @(posedge clk);
        chk(ctl_pkt_cnt == 0, "idle must not send");
        chk(b_pause_cnt == 0 && b_resume_cnt == 0, "idle must not decode");

        // ---- 2) PAUSE ----
        set_paused(1'b1);
        wait_hold(1'b1);
        chk(hold === 1'b1, "PAUSE did not raise hold");
        chk(b_pause_cnt == 1, "PAUSE count after first pause");
        chk(b_bad_cnt == 0, "no bad control packet");

        // ---- 3) 重发：REPEAT_CYC=2000 拍（16 us），等 240 us ----
        repeat (30000) @(posedge clk);
        chk(b_pause_cnt >= 3, "PAUSE not retransmitted");
        // 对齐到线上空闲再比计数（避免正在传的那一包造成 off-by-one）
        tmo = 0;
        while (ctl_txen && tmo < 100000) begin @(posedge clk); tmo = tmo + 1; end
        repeat (10) @(posedge clk);
        chk(ctl_pause_cnt == b_pause_cnt, "A/B PAUSE count mismatch");

        // ---- 4) RESUME ----
        set_paused(1'b0);
        wait_hold(1'b0);
        chk(hold === 1'b0, "RESUME did not clear hold");
        chk(b_resume_cnt == 1, "RESUME count");

        // ---- 5) 丢 PAUSE：闸门关闭期间暂停，B 收不到 ----
        n_pause0 = b_pause_cnt;
        set_drop(1'b1);
        set_paused(1'b1);
        repeat (20000) @(posedge clk);      // 足够发 1 个 PAUSE
        chk(hold === 1'b0, "dropped PAUSE must not raise hold");
        chk(b_pause_cnt == n_pause0, "dropped PAUSE must not be counted");
        set_drop(1'b0);
        // 闸门关闭后重发到达
        repeat (8000) @(posedge clk);
        chk(hold === 1'b1, "retransmitted PAUSE after gate close");
        chk(b_pause_cnt > n_pause0, "retransmit after gate close counted");

        // ---- 6) 丢 RESUME：hold 保持，数据到达自动解除 ----
        n_resume0 = b_resume_cnt;
        set_drop(1'b1);                     // 让 RESUME 整包丢失
        set_paused(1'b0);
        repeat (20000) @(posedge clk);
        chk(b_resume_cnt == n_resume0, "dropped RESUME must not be counted");
        set_drop(1'b0);
        chk(hold === 1'b1, "hold should stay after dropped RESUME");
        // 少量数据（B FIFO 里残留的旧数据）不足以解除 hold
        repeat (200) @(posedge clk) begin data_valid <= 1'b1; @(posedge clk); data_valid <= 1'b0; end
        repeat (4) @(posedge clk);
        chk(hold === 1'b1, "few bytes must NOT clear hold (old FIFO backlog)");
        // 超过 DATA_GUARD 的数据流 = 暂停已结束（RESUME 丢失恢复）
        repeat (21000) @(posedge clk) begin data_valid <= 1'b1; @(posedge clk); data_valid <= 1'b0; end
        repeat (4) @(posedge clk);
        chk(hold === 1'b0, ">DATA_GUARD bytes must clear hold (RESUME lost)");

        // ---- 7) seq 递增与回绕：REPEAT_CYC 下连续发多包 ----
        set_drop(1'b0);
        set_paused(1'b1);
        repeat (400 * 2000) @(posedge clk);    // > 256 包（8 位回绕）
        set_paused(1'b0);
        repeat (3000) @(posedge clk);
        chk(ctl_pause_cnt > 260, "seq wrap test needs >260 packets");
        chk(ctl_seq === b_last_seq, "A ctrl_seq must equal B last_seq after wrap");
        chk(b_bad_cnt == 0, "no bad packet in wrap test");

        if (errors == 0) $display("=== TB-PAUSE-PROTO: PASS (a_pause=%0d b_pause=%0d a_pkt=%0d b_resume=%0d seq=%0d) ===",
                                  ctl_pause_cnt, b_pause_cnt, ctl_pkt_cnt, b_resume_cnt, ctl_seq);
        else             $display("=== TB-PAUSE-PROTO: FAIL errors=%0d ===", errors);
        $finish;
    end

    // 看门狗：防止卡死
    initial begin
        #20_000_000;
        $display("=== TB-PAUSE-PROTO: FAIL (timeout) ===");
        $finish;
    end
endmodule
