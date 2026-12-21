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
    $root/src/user_source/hdl_source/yingxu_audio_volume.v \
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
    $root/src/user_source/hdl_source/media/vp/yx_a_audio_tx.v \
    $root/src/user_source/hdl_source/media/vp/yx_a_prefetch.v \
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
# P7-g3T（R3）：路径级对账。PATH_RPT=<tag> 时在 route 之后按端点抓三条路径，
# 报告落 $out/path_<tag>_{p1,p2,p3}.rpt。网表会重命名寄存器（*_syn_NNN / 层次名），
# 一律用 get_pins -hier 通配定位，不写死名字。
#   P-1  u_prog RAM 输出寄存 → flag_z_reg.d      （任务书原始目标路径）
#   P-2  u_prog RAM 输出寄存 → wb_data[7] 相关寄存 （基线报告里实际出现的那条）
#   P-3  alu_q 寄存器 .q      → flag_z_reg.d      （P1 新结构下的判零链）
if {[info exists ::env(PATH_RPT)] && $::env(PATH_RPT) ne ""} {
    set tag $::env(PATH_RPT)
    step pathrpt {
        # P7-g3T（R4）：不许猜引脚名后缀。先完整打印原始列表，再逐 pin 试报告，
        # 成功的留下、失败的删掉，避免几十个空报告灌满目录。
        if {![info exists ::env(PATH_CAP)]} { set cap 24 } else { set cap $::env(PATH_CAP) }
        foreach {nm pat} {flagz *flag_z* aluq *alu_q* wb7 *wb_data*} {
            set ps [get_pins -hier $pat]
            if {$nm eq "wb7"} {
                set keep {}
                foreach p $ps { if {[regexp {wb_data\[7\]} $p]} { lappend keep $p } }
                set ps $keep
            }
            puts "### RAW($tag/$nm) n=[llength $ps]"
            foreach p $ps { puts "###   $nm $p" }
            set ok 0
            set i 0
            foreach p $ps {
                incr i
                if {$i > $cap} break
                set f $out/path_${tag}_${nm}_$i.rpt
                set rc [catch { report_timing -to $p -file $f } e]
                if {$rc == 0 && [file exists $f] && [file size $f] > 0} {
                    incr ok
                    puts "### OK($tag/$nm) $i pin=$p file=[file tail $f] size=[file size $f]"
                } else {
                    catch { file delete -force $f }
                    puts "### NO($tag/$nm) $i pin=$p rc=$rc $e"
                }
            }
            puts "### OK($tag/$nm) tried=[expr {min($i,[llength $ps])}] ok=$ok"
        }
        # 73.3M 域最差（keep 版必补）
        set rc [catch { report_timing_summary -file $out/path_${tag}_summary.rpt } e]
        puts "### RPT($tag) summary rc=$rc $e"
    }
}
# P7-g3T（R5）：把 P1 拆出来的两段链分别量化。
#   C-1  判零链      : alu_q 的 .q  → 下游（到 br_take/比较锥）
#   stage1          : RAM/ALU → alu_q 的 .d（第一级打拍的输入端）
#   C-2  分支消费链   : → pc_r_reg 的 .d
if {[info exists ::env(PATH_R5)] && $::env(PATH_R5) ne ""} {
    set tag $::env(PATH_R5)
    step r5chains {
        set aqq {}; set aqd {}
        foreach p [get_pins -hier *alu_q*] {
            if {[regexp {\.q(\[[0-9]+\])?$} $p]} { lappend aqq $p }
            if {[regexp {\.d\[[0-9]+\]$} $p]}   { lappend aqd $p }
        }
        puts "### R5($tag) aluq_q n=[llength $aqq]"
        puts "### R5($tag) aluq_d n=[llength $aqd]"
        set i 0
        foreach p $aqq {
            incr i; if {$i > 4} break
            set f $out/path_${tag}_c1_fromq_$i.rpt
            set rc [catch { report_timing -from $p -file $f } e]
            if {$rc == 0} { puts "### R5($tag) C1 q$i ok pin=$p size=[file size $f]" } \
            else { puts "### R5($tag) C1 q$i rc=$rc $e"; catch { file delete -force $f } }
        }
        set i 0
        foreach p $aqd {
            incr i; if {$i > 4} break
            set f $out/path_${tag}_s1_tod_$i.rpt
            set rc [catch { report_timing -to $p -file $f } e]
            if {$rc == 0} { puts "### R5($tag) S1 d$i ok pin=$p size=[file size $f]" } \
            else { puts "### R5($tag) S1 d$i rc=$rc $e"; catch { file delete -force $f } }
        }
        set pcd {}
        foreach p [get_pins -hier *pc_r_reg*] {
            if {[regexp {\.d\[[0-9]+\]$} $p]} { lappend pcd $p }
        }
        puts "### R5($tag) pcr_d n=[llength $pcd]"
        set i 0
        foreach p $pcd {
            incr i; if {$i > 4} break
            set f $out/path_${tag}_c2_topcr_$i.rpt
            set rc [catch { report_timing -to $p -file $f } e]
            if {$rc == 0} { puts "### R5($tag) C2 p$i ok pin=$p size=[file size $f]" } \
            else { puts "### R5($tag) C2 p$i rc=$rc $e"; catch { file delete -force $f } }
        }
    }
}
step sum       { report_timing_summary -file $out/timing_vq.rpt }
step vio       { report_timing_summary -viol_only -file $out/timing_vq_viol.rpt }
step area      { report_area -io_info -step route -file $out/area_vq.rpt }
step guard     { bitguard post }
puts "### ALL DONE (route only)"
exit
