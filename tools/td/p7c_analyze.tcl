# p7c_an.tcl : 只做分析+elaborate（快速验证源单/宏/SDC 是否能过）
set root C:/Users/HXF/Desktop/YX
set out  $root/out/p5td
cd $out
proc step {name body} {
    puts "### STEP $name ..."
    set t0 [clock milliseconds]
    set rc [catch { uplevel 1 $body } err]
    set dt [expr {[clock milliseconds] - $t0}]
    if {$rc} { puts "### STEP $name FAILED (${dt} ms): $err"; return -code error $err }
    puts "### STEP $name OK (${dt} ms)"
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
step device    { import_device eagle_s20.db -package EG4S20BG256 }
step read      { foreach f $srcs { analyze -file $f -define "EMIT_HDMI USE_ETH CREDIT_TX" } }
step elaborate { elaborate -top yingxu_vq_board_b }
step adc       { read_adc $root/IO_b.adc }
step sdc       { read_sdc $root/timing_b.sdc ; read_sdc $root/timing_b_credit.sdc }
puts "### ANALYSIS DONE"
exit
