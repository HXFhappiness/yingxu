# timing_a_vq.sdc — P7-e A 板 VQ_SEND 构建的附加时钟约束
#
# 时钟名已用首轮 TD 的 Clock Summary 核对：
#   sys_clk_50m                        50.000 MHz  (timing.sdc)
#   u_vq/u_pll/pll_inst.clkc[0]       125.000 MHz  (pll_eth_tx_125m, derive)
#   b_eth_rxc_125m                    125.000 MHz  (eth_rxc 输入)
#
# ★ 三组都是有真实成员的组，不留空组（空组会让整条 set_clock_groups 失效，
#   USR-8225；B 板 timing_b.sdc:42 有同样警告）。
# ★ 50M↔125M TX：SD 字节异步 FIFO（yx_a_afifo）的格雷指针。
# ★ 125M TX↔125M RX：credit 两相握手 CDC（yx_a_credit_cdc）。
# ★ 50M↔125M RX：无直接数据通路，一并声明（避免工具按同步分析 MDIO/RX 控制）。

create_clock -name b_eth_rxc_125m -period 8.000 [get_ports {eth_rxc}]

set_clock_groups -name cdc_a_sys_tx -asynchronous \
    -group [get_clocks {sys_clk_50m}] \
    -group [get_clocks {u_vq/u_pll/pll_inst.clkc[0]}]

set_clock_groups -name cdc_a_tx_rx -asynchronous \
    -group [get_clocks {u_vq/u_pll/pll_inst.clkc[0]}] \
    -group [get_clocks {b_eth_rxc_125m}]

set_clock_groups -name cdc_a_sys_rx -asynchronous \
    -group [get_clocks {sys_clk_50m}] \
    -group [get_clocks {b_eth_rxc_125m}]

# P7-f f2: menu pixel domain (pll_hdmi1_4b #2, u_vqpix). The name RAM and the
# status counters are the only crossings; both are dual-clock/2FF by design.
set_clock_groups -name cdc_a_pix_sys -asynchronous     -group [get_clocks {sys_clk_50m}]     -group [get_clocks {*u_vqpix*clkc[1]}]

set_clock_groups -name cdc_a_pix_tx -asynchronous     -group [get_clocks {*u_vqpix*clkc[1]}]     -group [get_clocks {u_vq/u_pll/pll_inst.clkc[0]}]

# -----------------------------------------------------------------------------
# P8: audio CDC — the sample FIFO crosses 125M TX domain -> HDMI pixel domain
#   (design_top_wrapper/U_pll clkc[1], 73.33M). The pixel-domain clock of the
#   HDMI PLL was NOT in any asynchronous group before, so the async-FIFO
#   gray-code synchronisers were timed as if synchronous (measured SWNS -7.557).
#   yx_a_afifo uses gray pointers + 2FF sync on both sides, which is a genuine
#   CDC, so declaring the pair asynchronous is correct (not a false path).
set_clock_groups -name cdc_a_audio_pix -asynchronous \
    -group [get_clocks {u_vq/u_pll/pll_inst.clkc[0]}] \
    -group [get_clocks {*design_top_wrapper/U_pll*clkc[1]}]
