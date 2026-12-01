# =============================================================================
# timing_b_credit.sdc — P7-c：credit 回传的 125 MHz TX 时钟域（第 8 个时钟）
#
# ★ 本文件**只在 -DCREDIT_TX 构建里读**（TD 脚本 p7c_*.tcl 显式 read_sdc）。
#   原因：时钟组引用的 PLL 输出脚在缺省构建里不存在；而 SDC 不支持 Tcl `if`
#   （USR-8001），所以用"单独文件"而不是条件语句。
#   缺省构建（无 CREDIT_TX）不读本文件 —— 约束与 6381181 逐字一致。
#
# ★★ 不写 create_clock（实测教训）★
#   timing_b.sdc:38 有 `derive_pll_clocks`，TD 会自动从 PLL 宏派生
#   `u_top/u_eth_tx_pll/pll_inst.clkc[0]`（125.000 MHz）。首版我另外
#   `create_clock -name b_eth_txc_125m` 到同一引脚 → 同一物理时钟网有两个
#   时钟定义，同一域被当成异步跨域分析：
#       Path Group: u_top/u_eth_tx_pll/...clkc[0] -> b_eth_txc_125m
#       SWNS -2.666 ns / 39 个违例端点（其余域全正）
#   去掉 create_clock、只引用派生名后恢复正常。
#   所以"第 8 个时钟"= 派生出来的 clk4，本节只负责声明它与其他域异步。
#
# ★ USR-8225：任一 -group 为空会使整条 set_clock_groups 失效。
#   下面每条都由"派生出来的 TX 时钟"与"timing_b.sdc 里已存在的域"组成，
#   两端都非空；改约束后必须查 TD 日志无 USR-8225。
# =============================================================================

# ---- 异步：TX 与其余四个域不同源 ----
#   RX（PHY RXC）/ SDRAM（Sdram_PLL c0）/ HDMI 像素（pll_hdmi1_4b c1）/ 晶振参考
set_clock_groups -name b_cdc_txc_rxc -asynchronous \
    -group [get_clocks {*u_eth_tx_pll*pll_inst*clkc[0]}] \
    -group [get_clocks {b_eth_rxc_125m}]

set_clock_groups -name b_cdc_txc_sdram -asynchronous \
    -group [get_clocks {*u_eth_tx_pll*pll_inst*clkc[0]}] \
    -group [get_clocks {*sdram_pll1*clkc[0]}]

set_clock_groups -name b_cdc_txc_pix -asynchronous \
    -group [get_clocks {*u_eth_tx_pll*pll_inst*clkc[0]}] \
    -group [get_clocks {*u_hdmi_pll*pll_inst*clkc[1]}]

set_clock_groups -name b_cdc_txc_ref -asynchronous \
    -group [get_clocks {*u_eth_tx_pll*pll_inst*clkc[0]}] \
    -group [get_clocks {b_ref_clk_50m}]

# ---- 说明：RGMII TX 的输出延时约束本轮**不加** ----
#   eth_txc/eth_txd[3:0]/eth_txen 与 TMDS 输出同属"引脚已约束、输出时序未约束"
#   的既有口径（timing_b.sdc 里 TMDS 也没有 set_output_delay）。要补 RGMII TX
#   setup/hold 需要 RTL8211F 在 TX 方向的 tsetup/thold 与板级走线延迟，
#   本轮没有这两个数 —— 记为 P7-c 的残留项（见 docs/YX_BBOARD_P7C_BOARD_20261201.md §6）。
