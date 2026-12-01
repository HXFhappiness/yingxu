`timescale 1ns / 1ps
// pll_eth_tx_125m 仿真 shim（tb/bshims/）——TD 构建换 al_ip/pll_eth_tx_125m 的真 PLL。
//
// 为什么需要 shim（而不是直接用真 PLL 的 RTL）：
//   真 PLL 是 `EG_PHY_PLL` 的参数化例化；本设计里已有 Sdram_PLL 与 pll_hdmi1_4b
//   两只，再加第三只不同参数集的 EG_PHY_PLL 会让 **iverilog 崩在
//   net_design.cc:700 (param_type) 断言**（已最小复现：三只 wrapper 同编即崩，
//   任意两只正常）。这与既有工程"sim 用 shim / TD 用 IP"的惯例一致。
//
// 端口与 al_ip/pll_eth_tx_125m/pll_eth_tx_125m.v 一致：
//   clk0_out = 125.000 MHz（半周期 4.000 ns）
//   extlock  = 复位后 ~8 个 refclk 置 1（credit TX 域的复位释放依据）
module pll_eth_tx_125m (
    input  wire refclk,
    input  wire reset,
    output wire extlock,
    output reg  clk0_out
);
    initial clk0_out = 1'b0;
    always #(4.000) clk0_out = ~clk0_out;

    reg [3:0] lock_cnt = 4'd0;
    always @(posedge refclk or posedge reset) begin
        if (reset) begin
            lock_cnt <= 4'd0;
        end else if (lock_cnt != 4'd8) begin
            lock_cnt <= lock_cnt + 4'd1;
        end
    end
    assign extlock = (lock_cnt == 4'd8);
endmodule
