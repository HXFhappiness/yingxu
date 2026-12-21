# p7c_pr.tcl : P7-c 板级集成（credit 回传 TX 通路）跑到 route，不出 bit
#   相对 p5_pr2.tcl 的差异：
#     1. 源单加入 P7-c 新增：yx_b_credit_tx / gmii_to_rgmii / pll_eth_tx_125m / ODDR_0
#     2. 宏加 CREDIT_TX（顶层据此例化 TX 通路；缺省构建见 p5_pr2.tcl）
#     3. SDC 追加 timing_b_credit.sdc（第 8 个时钟域 b_eth_txc_125m + 异步组）
#     4. 报告名带 p7c 后缀，不覆盖 P5/P7-a/P7-b 的报告
#   红线：只出报告，不出 bit、不 save_bits、不 bitgen
set root C:/Users/HXF/Desktop/YX
set out  $root/out/p5td
cd $out
file mkdir $out

proc step {name body} {
    puts "### STEP $name ..."
    set t0 [clock milliseconds]
    set rc [catch { uplevel 1 $body } err]
    set dt [expr {[clock milliseconds] - $t0}]
    if {$rc} { puts "### STEP $name FAILED (${dt} ms): $err"; return -code error $err }
    puts "### STEP $name OK (${dt} ms)"
}

proc bitguard {tag} {
    set bits [glob -nocomplain $::out/*.bit $::root/*.bit]
    if {[llength $bits] > 0} {
        foreach b $bits { file delete -force $b }
        error "BIT-GUARD($tag): 发现并删除 bit 文件"
    }
    puts "### BIT-GUARD($tag): 无 bit (OK)"
}

set vp  $root/src/user_source/hdl_source/media/vp
set hdl $root/src/user_source/hdl_source
set sd  $root/src/5640/sdram_ctrl_4p
set srcs [list \
    $vp/yx_vp_ixdec.v $vp/yx_vp_ixbuf.v $vp/yx_vp_band.v \
    $vp/yx_b_hdr_parse.v $vp/yx_b_ix_seq_wr.v $vp/yx_b_ix_fetch.v \
    $vp/yx_b_audio_telem.v \
    $vp/yx_b_scanout.v $vp/yx_b_scanout_play.v $vp/yx_b_eth_rx.v \
    $vp/yx_b_ctrl_rx.v $vp/yx_b_pause_hold.v $vp/yx_b_audio_rx.v $vp/yx_a_afifo.v \
    $vp/yx_b_mdio.v $vp/yx_b_phy_init.v \
    $root/src/eth_udp_rx_gmii.v $root/src/eth_udp_tx_gmii.v $root/src/ip_checksum.v $root/src/crc32_d8.v $root/src/rgmii_to_gmii.v \
    $hdl/audio_arc_calculate.v $hdl/video_source_test.v $hdl/hdmi_phy_warpper.v $hdl/lane_lvds_10_1.v \
    $hdl/hdmi1.4b_transmitter_core/hdmi_1_4b_transmitter_core_wrapper.enc.v \
    $sd/b_board/Sdram_Control_4Port_b.v $sd/b_board/Sdram_RD_FIFO_b.v \
    $sd/sdram_ip.v $sd/command.v $sd/control_interface.v \
    $sd/sdr_data_path.v $sd/Sdram_PLL.v $sd/Sdram_WR_FIFO.v \
    $root/al_ip/pll_hdmi1_4b/pll_hdmi1_4b.v $root/al_ip/BUFG_0/BUFG_0.v $root/al_ip/IDDR_0/IDDR_0.v \
    $vp/yingxu_vq_board_top.v $vp/yingxu_vq_board_b.v \
    $vp/yx_b_credit_tx.v $root/src/gmii_to_rgmii.v \
    $root/al_ip/pll_eth_tx_125m/pll_eth_tx_125m.v $root/al_ip/ODDR_0/ODDR_0.v ]

step preguard  { bitguard pre }
step device    { import_device eagle_s20.db -package EG4S20BG256 }
step read      { foreach f $srcs { analyze -file $f -define "EMIT_HDMI USE_ETH CREDIT_TX" } }
step elaborate { elaborate -top yingxu_vq_board_b }
step adc       { read_adc $root/IO_b.adc }
step sdc       { read_sdc $root/timing_b.sdc ; read_sdc $root/timing_b_credit.sdc }
if {[info exists ::env(ANALYZE_ONLY)] && $::env(ANALYZE_ONLY) eq "1"} {
    puts "### ANALYZE-ONLY DONE"
    exit
}
step opt_rtl   { optimize_rtl }
step opt_gate  { optimize_gate }
step place     { place }
step route     { route }
step timing    { update_timing -mode final }
step sum       { report_timing_summary -file $out/timing_p7c.rpt }
step vio       { report_timing_summary -viol_only -file $out/timing_p7c_viol.rpt }
step area      { report_area -io_info -step route -file $out/area_p7c.rpt }
step guard     { bitguard post }
puts "### ALL DONE (route only)"
exit
