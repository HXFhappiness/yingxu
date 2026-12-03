// tb_rgmii_loop.v — P7-e2 任务 B：RGMII 打包/解包字节级环回
//
//   GMII 源(125M) → gmii_to_rgmii → rgmii_txd/txen/txc
//                                      │ TB：rx_clk = txc 移相 90°（2 ns），rxd/rxdv 直连
//                                      ▼
//                     rgmii_to_gmii → GMII 目的 → 与源逐字节比对
//
// ★ 只改测试基础设施（必要时改 tb/bshims），不改厂商 gmii_to_rgmii/rgmii_to_gmii。
// ★ 判据：全 0 / 全 F / 4B 图案 / 32B 递增 / 伪随机，逐字节一致；背靠背包
//   （txen 低 ≥1 拍）不丢不吐；输出字节数 == 输入字节数。
`timescale 1ns / 1ps

module tb_rgmii_loop;
    reg clk125 = 1'b0;
    always #4.0 clk125 = ~clk125;          // 125 MHz，8 ns

    reg rst = 1'b1;
    wire rst_n = ~rst;
    initial begin #100; rst = 1'b0; end

    // ---- GMII 源 ----
    reg  [7:0] gmii_txd = 8'd0;
    reg        gmii_txen = 1'b0;

    // ---- RGMII 线 ----
    wire [3:0] rgmii_txd;
    wire       rgmii_txen, rgmii_txc;
    wire       rgmii_rxc;
    // 90°：RGMII TXC 与数据同沿，采样钟移半拍（2 ns）
    assign #2.0 rgmii_rxc = rgmii_txc;

    // ---- GMII 目的 ----
    wire        gmii_rx_clk;
    wire [7:0]  gmii_rxd;
    wire        gmii_rxdv, gmii_rxer;

    gmii_to_rgmii u_tx (
        .reset_n      (rst_n),
        .gmii_tx_clk  (clk125),
        .gmii_txd     (gmii_txd),
        .gmii_txen    (gmii_txen),
        .gmii_txer    (1'b0),
        .rgmii_tx_clk (rgmii_txc),
        .rgmii_txd    (rgmii_txd),
        .rgmii_txen   (rgmii_txen)
    );

    rgmii_to_gmii u_rx (
        .reset        (rst),
        .rgmii_rx_clk (rgmii_rxc),
        .rgmii_rxd    (rgmii_txd),
        .rgmii_rxdv   (rgmii_txen),
        .gmii_rx_clk  (gmii_rx_clk),
        .gmii_rxd     (gmii_rxd),
        .gmii_rxdv    (gmii_rxdv),
        .gmii_rxer    (gmii_rxer)
    );

    // ---- 期望序列 / 比对 ----
    reg  [7:0] exp_mem [0:511];
    integer    exp_n = 0;
    integer    out_idx = 0;
    integer    errs = 0;

    always @(posedge gmii_rx_clk) begin
        if (!rst && gmii_rxdv) begin
            if (gmii_rxd !== exp_mem[out_idx]) begin
                if (errs < 8)
                    $display("RGMII-ERR @%0d exp=%02x got=%02x", out_idx,
                             exp_mem[out_idx], gmii_rxd);
                errs = errs + 1;
            end
            out_idx = out_idx + 1;
        end
    end

    // ---- 源驱动 ----
    // ★ 源在 negedge 预置：gmii_to_rgmii 的 ODDR 在 posedge 采 d0、negedge 采 d1，
    //   同沿驱动会和 ODDR 抢同一拍（d0 采到旧字节）。negedge 预置后：
    //   negedge 写下一字节 ← d1 同沿采当前字节高 nibble；posedge d0 采新字节低 nibble。
    task send_byte(input [7:0] b);
        begin
            @(negedge clk125);
            gmii_txd  <= b;
            gmii_txen <= 1'b1;
            exp_mem[exp_n] = b;
            exp_n = exp_n + 1;
        end
    endtask

    task gap;
        begin
            @(negedge clk125);
            gmii_txen <= 1'b0;
            repeat (3) @(negedge clk125);
        end
    endtask

    integer i;
    reg [7:0] lfsr;
    initial begin
        // 等复位释放
        wait (rst === 1'b0);
        repeat (4) @(posedge clk125);

        // 1) 全 0
        for (i = 0; i < 4; i = i + 1) send_byte(8'h00);
        gap;
        // 2) 全 F
        for (i = 0; i < 4; i = i + 1) send_byte(8'hFF);
        gap;
        // 3) 4B 图案
        send_byte(8'h55); send_byte(8'hAA); send_byte(8'h12); send_byte(8'h34);
        gap;
        send_byte(8'hDE); send_byte(8'hAD); send_byte(8'hBE); send_byte(8'hEF);
        gap;
        // 4) 32B 递增
        for (i = 0; i < 32; i = i + 1) send_byte(i[7:0]);
        gap;
        // 5) 64B LFSR 伪随机
        lfsr = 8'hA5;
        for (i = 0; i < 64; i = i + 1) begin
            lfsr = {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
            send_byte(lfsr);
        end
        gap;
        // 6) 背靠背小包（1B 包 × 4，间隔 1 拍）
        send_byte(8'h5A); gap; send_byte(8'hC3); gap;
        send_byte(8'h00); gap; send_byte(8'hFF); gap;

        // 收尾：等目的端把最后字节吐出
        repeat (20) @(posedge clk125);

        $display("RGMII exp_n=%0d out_idx=%0d errs=%0d rxer_last=%b",
                 exp_n, out_idx, errs, gmii_rxer);
        if (out_idx === exp_n && errs == 0)
            $display("TB-SUMMARY: ALL PASS");
        else
            $display("TB-SUMMARY:     FAIL");
        $finish;
    end
endmodule