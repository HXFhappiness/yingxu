set root C:/Users/HXF/Desktop/YX
set out  $root/out/atd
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
    if {[llength $bits] > 0} { foreach b $bits { file delete -force $b }; error "BIT-GUARD($tag)" }
    puts "### BIT-GUARD($tag): no bit (OK)"
}
set srcs [list \
    $root/src/5640/sdram_ctrl_4p/Sdram_PLL.v \
    $root/src/5640/sdram_ctrl_4p/Sdram_RD_FIFO.v \
    $root/src/5640/sdram_ctrl_4p/Sdram_WR_FIFO.v \
    $root/src/5640/sdram_ctrl_4p/command.v \
    $root/src/5640/sdram_ctrl_4p/control_interface.v \
    $root/src/5640/sdram_ctrl_4p/sdr_data_path.v \
    $root/src/5640/sdram_ctrl_4p/sdram_ip.v \
    $root/src/user_source/hdl_source/hdmi1.4b_transmitter_core/hdmi_1_4b_transmitter_core_wrapper.enc.v \
    $root/src/user_source/hdl_source/I2S_receiver.v \
    $root/src/user_source/hdl_source/audio_arc_calculate.v \
    $root/src/user_source/hdl_source/design_top_wrapper.v \
    $root/src/user_source/hdl_source/hdmi_phy_warpper.v \
    $root/src/user_source/hdl_source/key_remove_shakes.v \
    $root/src/user_source/hdl_source/yingxu_font8x16_lite.v \
    $root/src/user_source/hdl_source/lane_lvds_10_1.v \
    $root/src/user_source/hdl_source/video_source_test.v \
    $root/src/user_source/hdl_source/yingxu_sdram_framebuffer.v \
    $root/src/user_source/hdl_source/yingxu_sdram_control_4port.v \
    $root/src/user_source/hdl_source/media/sd/cnt.v \
    $root/src/user_source/hdl_source/media/sd/clk_div_var.v \
    $root/src/user_source/hdl_source/media/sd/sequence_comparator.v \
    $root/src/user_source/hdl_source/media/sd/sd_cmd_send.v \
    $root/src/user_source/hdl_source/media/sd/sd_cmd_rec.v \
    $root/src/user_source/hdl_source/media/sd/sd_write_addr.v \
    $root/src/user_source/hdl_source/media/sd/sd_write_data.v \
    $root/src/user_source/hdl_source/media/sd/sd_read_data.v \
    $root/src/user_source/hdl_source/media/sd/sd_init.v \
    $root/src/user_source/hdl_source/media/sd/sd_write_sector.v \
    $root/src/user_source/hdl_source/media/sd/sd_read_sector.v \
    $root/src/user_source/hdl_source/media/sd/spi_driver.v \
    $root/src/user_source/hdl_source/media/sd/ram_dual_port_simple.v \
    $root/src/user_source/hdl_source/media/sd/sd_card_control.v \
    $root/src/user_source/hdl_source/media/sd/sd_stream_reader_core.v \
    $root/src/user_source/hdl_source/media/sd/sd_stream_reader.v \
    $root/src/user_source/hdl_source/media/sd/yingxu_sd_integration_probe.v \
    $root/src/user_source/hdl_source/media/bmp/bmp_header_parser.v \
    $root/hardware_test_P0_UART_V5_CRC32.v \
    $root/src/user_source/hdl_source/yingxu_bmp_loader.v \
    $root/src/user_source/hdl_source/yingxu_sdram_video_player.v \
    $root/src/user_source/hdl_source/yingxu_sprite_engine.v \
    $root/src/user_source/hdl_source/yingxu_tile_layer.v \
    $root/src/user_source/hdl_source/yingxu_invaders.v \
    $root/src/user_source/hdl_source/yingxu_psg.v \
    $root/src/user_source/hdl_source/yx8_cpu.v \
    $root/src/user_source/hdl_source/yx8_cart_soc.v \
    $root/src/user_source/hdl_source/yx8_uart_telem.v \
    $root/src/user_source/hdl_source/yingxu_wav_player.v \
    $root/src/user_source/hdl_source/media/sd/sd_multi_reader.v \
    $root/al_ip/pll_hdmi1_4b/pll_hdmi1_4b.v \
    $root/al_ip/BUFG_0/BUFG_0.v \
    $root/al_ip/IDDR_0/IDDR_0.v \
    $root/al_ip/ODDR_0/ODDR_0.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_vq_top.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_afifo.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_vqdir.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_vq_player.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_key_ctrl.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_menu.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_vq_sender.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_ctrl_tx.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_credit_rx.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_credit_cdc.v \
    $root/src/user_source/hdl_source/media/vp/yx_b_mdio.v \
    $root/src/user_source/hdl_source/media/vp/yx_b_phy_init.v \
    $root/src/rgmii_to_gmii.v \
    $root/src/gmii_to_rgmii.v \
    $root/src/eth_udp_tx_gmii.v \
    $root/src/eth_udp_rx_gmii.v \
    $root/src/ip_checksum.v \
    $root/src/crc32_d8.v \
    $root/al_ip/pll_eth_tx_125m/pll_eth_tx_125m.v \
]
step preguard  { bitguard pre }
step device    { import_device eagle_s20.db -package EG4S20BG256 }
step read      { foreach f $srcs { analyze -file $f -define "VQ_SEND" } }
step elaborate { elaborate -top hardware_test }
step adc       { read_adc $root/IO.adc }
step sdc       { read_sdc $root/timing.sdc ; read_sdc $root/timing_a_vq.sdc }
if {[info exists ::env(ANALYZE_ONLY)] && $::env(ANALYZE_ONLY) eq "1"} {
    puts "### ANALYZE-ONLY DONE"
    exit
}
step clocks    { puts "CLOCKS: [get_clocks *]" }
step opt_rtl   { optimize_rtl }
step opt_gate  { optimize_gate }
step place     { place }
step route     { route }
step timing    { update_timing -mode final }
step sum       { report_timing_summary -file $out/timing_vq.rpt }
step vio       { report_timing_summary -viol_only -file $out/timing_vq_viol.rpt }
step area      { report_area -io_info -step route -file $out/area_vq.rpt }
step guard     { bitguard post }
puts "### ALL DONE (route only)"
exit
