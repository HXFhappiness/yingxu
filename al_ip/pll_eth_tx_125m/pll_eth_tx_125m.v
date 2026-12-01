/************************************************************\
 ** 映序 B 板 —— 以太网 TX 125 MHz 时钟（RGMII TXC）
 **
 ** 与 al_ip/ 下其它文件同源风格（Anlogic IP Generator 生成物），
 ** 但本文件是**手写**的：工程里没有对应 .ipc，参数按 Sdram_PLL 的
 ** 已知可用组合推导：
 **   FIN=50 MHz, REFCLK_DIV=1, FBCLK_DIV=20 → VCO = 1000 MHz（与 Sdram_PLL 同）
 **   CLKC0_DIV=8 → 1000/8 = 125.000 MHz
 **   CLKC0_CPHASE=7 = DIV-1 → 0°（与 Sdram_PLL 的 CPHASE=9/DIV=10 同理）
 ** 比率 = 5/2 = 2.5，即 50 → 125 MHz。
 **
 ** ★ 不手工插 BUFG：FEEDBK_PATH="VCO_PHASE_0" 为内部反馈，TD 会为该时钟网
 **   自动插时钟缓冲；手工再叠一只 BUFG 会多驱动（P5 实测 SYN-5066 → 整块
 **   逻辑被当死逻辑裁掉）。
 ** ★ 不改 pll_hdmi1_4b（加密 .ipc）。
 \************************************************************/
`timescale 1 ns / 100 fs

module pll_eth_tx_125m (
  refclk,
  reset,
  extlock,
  clk0_out
);

  input  refclk;
  input  reset;
  output extlock;
  output clk0_out;

  EG_PHY_PLL #(
    .DPHASE_SOURCE("DISABLE"),
    .DYNCFG("DISABLE"),
    .FIN("50.000000"),
    .FEEDBK_MODE("NOCOMP"),
    .FEEDBK_PATH("VCO_PHASE_0"),
    .STDBY_ENABLE("DISABLE"),
    .PLLRST_ENA("ENABLE"),
    .SYNC_ENABLE("DISABLE"),
    .GMC_GAIN(4),
    .ICP_CURRENT(13),
    .KVCO(4),
    .LPF_CAPACITOR(1),
    .LPF_RESISTOR(4),
    .REFCLK_DIV(1),
    .FBCLK_DIV(20),
    .CLKC0_ENABLE("ENABLE"),
    .CLKC0_DIV(8),
    .CLKC0_CPHASE(7),
    .CLKC0_FPHASE(0),
    .CLKC1_ENABLE("DISABLE"),
    .CLKC1_DIV(10),
    .CLKC1_CPHASE(9),
    .CLKC1_FPHASE(0),
    .CLKC2_ENABLE("DISABLE"),
    .CLKC2_DIV(10),
    .CLKC2_CPHASE(9),
    .CLKC2_FPHASE(0)
  ) pll_inst (
    .refclk(refclk),
    .reset(reset),
    .stdby(1'b0),
    .extlock(extlock),
    .load_reg(1'b0),
    .psclk(1'b0),
    .psdown(1'b0),
    .psstep(1'b0),
    .psclksel(3'b000),
    .psdone(open),
    .dclk(1'b0),
    .dcs(1'b0),
    .dwe(1'b0),
    .di(8'b00000000),
    .daddr(6'b000000),
    .do({open, open, open, open, open, open, open, open}),
    .fbclk(1'b0),
    .clkc({open, open, open, open, clk0_out})
  );

endmodule
