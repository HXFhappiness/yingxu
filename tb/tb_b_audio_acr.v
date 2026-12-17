`timescale 1ns/1ps
// F-6：ACR 公式核对（P8 §3.4 / §4.1）
//   B 侧 f_pixel=73.33MHz、fs=48kHz、N=6144
//   手算 CTS = f_pixel × N / (128 × fs) = 73_333_333 × 6144 / 6_144_000 ≈ 73_333
module tb_b_audio_acr;
    reg clk = 0, rst = 1;
    always #6.818 clk = ~clk;          // 73.33 MHz

    reg  av = 0;
    wire acr_v;
    wire [19:0] cts, n;

    audio_arc_calculate #(.ACR_N(6144)) u_dut (
        .I_clk(clk), .I_rst(rst), .I_audio_valid(av),
        .O_acr_valid(acr_v), .O_acr_cts(cts), .O_acr_n(n));

    // 每 1528 拍一个 48 kHz 样本脉冲
    integer i;
    reg [19:0] got_cts, got_n;
    integer acr_cnt = 0;
    always @(posedge clk) if (acr_v) begin
        acr_cnt = acr_cnt + 1;
        // O_acr_cts / O_acr_n 只在 acr_valid 有效拍给值
        if (acr_cnt == 2) begin got_cts = cts; got_n = n; end
    end

    initial begin
        repeat (4) @(posedge clk); rst = 0;
        for (i = 0; i < 160; i = i + 1) begin
            @(posedge clk); av <= 1; 
            @(posedge clk); av <= 0;
            repeat (1526) @(posedge clk);
        end
        repeat (200) @(posedge clk);
        $display("ACR acr_cnt=%0d cts=%0d n=%0d (want cts≈73333 n=6144)", acr_cnt, got_cts, got_n);
        if (got_n == 20'd6144 && got_cts > 20'd72600 && got_cts < 20'd74100)
            $display("=== TB-B-AUDIO-ACR: PASS (F-6) ===");
        else
            $display("=== TB-B-AUDIO-ACR: FAIL (F-6) ===");
        $finish;
    end
endmodule
