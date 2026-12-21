#Requires -Version 5.1
# ============================================================================
# run_sim.ps1 — YX B 板带门禁仿真入口
#
# 用法:  powershell -NoProfile -ExecutionPolicy Bypass -File tools\sim\run_sim.ps1 -Entry <name>
# 入口:  sdctrl_sanity | bboard_sys
#
# 门禁规则:
#   1. 每次运行生成唯一输出名（含时间戳），.vvp / compile.log / sim.log 三件套互不覆盖；
#   2. iverilog 退出码 != 0 → 打印 COMPILE-FAIL 并 exit 1，绝不执行 vvp；
#   3. 结束打印一行:  VERDICT: <name> PASS|FAIL exit=<vvp退出码> summary="<TB-SUMMARY原文>"
#      脚本自身退出码: PASS=0, FAIL / COMPILE-FAIL / INPUT-FAIL = 1。
#
# ----------------------------------------------------------------------------
# 历史命令 A（docs 版 = 本脚本 bboard_sys 的参数依据）
#   出处: docs\YX_BBOARD_INTEG_RESULT_20261110.md:80-83
#     iverilog -g2005 -o out\bboard.vvp tb\tb_yxvp_bboard.v <top+N 个 vp 模块>
#              tb\bshims\*.v src\5640\sdram_ctrl_4p\{sdram_ip,command,control_interface,
#              sdr_data_path,Sdram_PLL,Sdram_WR_FIFO,Sdram_RD_FIFO}.v
#     vvp out\bboard.vvp +STREAM=out\vp_720_5f.yxv2 +WD=8000000
#   注: 原文 "<top+3 个 vp 模块>" 是占位符。顶层实际实例化 6 个 vp 模块
#       (yingxu_vq_board_top.v:154-222: ixdec/ixbuf/band/hdr_parse/ix_seq_wr/ix_fetch)，
#       加顶层共 7 个 vp 源文件。
#
# 历史命令 B（坏门禁一笔式，用户提供原文；已废弃，仅存档勿用）:
#     cd /d C:\Users\HXF\Desktop\YX && iverilog -g2005 -DBBOARD_SYS -DDISP_NUM=249 -DDISP_DEN=1000 -o out\bboard_sys.vvp <7个vp源文件> <4个bshims> <7个sdram_ctrl_4p文件> 2>&1 | findstr /i "error" & echo OK & vvp out\bboard_sys.vvp +STREAM=out\vp_720_key.yxv2 +WD=1200000
#   缺陷: (a) `| findstr` 吞掉 iverilog 退出码; (b) `&` 链使编译失败仍跑 vvp;
#         (c) 输出名固定 out\bboard_sys.vvp，会复用旧二进制。
#   与 docs 版差异: B 加了 -DDISP_NUM=249 -DDISP_DEN=1000（令牌桶节流档）,
#         码流用 out\vp_720_key.yxv2（KEY-only 合成流）, WD=1200000;
#         docs 版为自由跑 + out\vp_720_5f.yxv2 + WD=8000000。本脚本以 docs 版为准。
#
# ----------------------------------------------------------------------------
# sdctrl_sanity 源单依据（12 个文件）:
#   tb\tb_sdctrl_sanity.v:33   实例化 Sdram_Control_4Port → 用 tb\bshims 仿真副本
#                              （tools\_ctrl_shim.py 生成的 iverilog 兼容版，:1-2 注释）
#   tb\tb_sdctrl_sanity.v:53   实例化 sdram_ip → src\5640\sdram_ctrl_4p\sdram_ip.v:29
#                              内含 EG_PHY_SDRAM_2M_32
#   tb\bshims\Sdram_Control_4Port.v 内部实例化（:261-374）:
#     Sdram_PLL sdram_pll1(:261) / control_interface control1(:274) / command command1(:293)
#     / sdr_data_path data_path1(:319) / Sdram_WR_FIFO write_fifo1,2(:328,343)
#     / Sdram_RD_FIFO read_fifo1,2(:361,374)
#   src\5640\sdram_ctrl_4p\Sdram_PLL.v:38   → EG_PHY_PLL（tb\bshims\EG_PHY_PLL.v）
#   src\5640\sdram_ctrl_4p\Sdram_WR_FIFO.v:31,43 和 Sdram_RD_FIFO.v
#     → EG_LOGIC_FIFO 实例 logic_fifo（tb\bshims\EG_LOGIC_FIFO.v:14）
# bboard_sys 源单依据（19 个文件）:
#   tb\tb_yxvp_bboard.v + 历史命令 A 的文件族（7 vp + 4 bshims + 7 sdram_ctrl_4p）。
# ============================================================================

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('sdctrl_sanity', 'bboard_sys', 'bboard_key', 'eth_rx', 'bboard_sys_eth', 'eth_stress', 'p6_e2e', 'p7_credit', 'a_loop', 'a_loop_small', 'mdio', 'phy_init', 'a_vqdir', 'a_player', 'a_menu', 'a_player_l3', 'a_soak', 'a_soak_720', 'a_soak_10', 'a_soak_bad', 'a_soak_3x2', 'a_loop_gapneg',
                     'a_soak_p1ms', 'a_soak_p20ms', 'a_soak_p100ms', 'a_soak_hdr', 'a_soak_key', 'a_soak_noc',
                     'audio_vol', 'a_player_flags', 'b_audio_telem')]
    [string]$Entry,
    [switch]$CompileOnly,
    # R8：追加 plusargs（credit 六档用它切 +CR_CAP / +CR_LOSS / +CR_SILENT）
    [string[]]$ExtraArgs = @()
)

$ErrorActionPreference = 'Stop'
$Root = 'C:\Users\HXF\Desktop\YX'
Set-Location $Root

# ---- 工具链（出处: docs\HANDOFF_20261026.md:147, tools\_verify_s1b.py:6-7）----
$IV  = 'D:\iverilog\bin\iverilog.exe'
$VVP = 'D:\iverilog\bin\vvp.exe'
if (-not (Test-Path $IV))  { $c = Get-Command iverilog.exe -ErrorAction SilentlyContinue; if ($c) { $IV  = $c.Source } }
if (-not (Test-Path $VVP)) { $c = Get-Command vvp.exe     -ErrorAction SilentlyContinue; if ($c) { $VVP = $c.Source } }
if (-not (Test-Path $IV))  { Write-Output 'TOOL-FAIL: iverilog.exe not found'; exit 1 }
if (-not (Test-Path $VVP)) { Write-Output 'TOOL-FAIL: vvp.exe not found';      exit 1 }

$VP   = 'src\user_source\hdl_source\media\vp'
$CTRL = 'src\5640\sdram_ctrl_4p'
$BSHM = 'tb\bshims'

$Entries = @{}

# ---- 入口 1: sdctrl_sanity（vendor SDRAM 控制器写读回环，看门狗 4ms sim 时间，快）----
$Entries['sdctrl_sanity'] = @{
    Defines  = @('YINGXU_SIM')
    PlusArgs = @()
    Sources  = @(
        'tb\tb_sdctrl_sanity.v',
        "$CTRL\b_board\Sdram_Control_4Port_b.v",
        "$BSHM\EG_PHY_PLL.v",
        "$BSHM\EG_LOGIC_FIFO.v",
        "$BSHM\EG_PHY_SDRAM_2M_32.v",
        "$CTRL\sdram_ip.v",
        "$CTRL\command.v",
        "$CTRL\control_interface.v",
        "$CTRL\sdr_data_path.v",
        "$CTRL\Sdram_PLL.v",
        "$CTRL\Sdram_WR_FIFO.v",
        "$CTRL\b_board\Sdram_RD_FIFO_b.v"
    )
}

# ---- 入口 2: bboard_sys（B 板 SYS 集成验收，真实流 720p×5 帧，耗时较长）----
# 文件金标（gen_golden.py）在运行前生成：DELTA 帧存在 → 合并流路径被真实覆盖。
# WD 8M→12M：DELTA 合并流重建 + 真实流节奏比 KEY-only 略慢（YX4 实测 4 帧/8M 边缘）。
# ★ P3（YX6）：显示 = HDMI 扫出（73.33M 像素域双窗），DISP_NUM/DEN 令牌桶退役
#   （define 保留传入无害）；RD1_FIFO 用 bshims 版（CDC=1 格雷码双时钟）。
# ★ P5：控制器改用板 B 派生副本（$CTRL\b_board\），仿真与 TD 综合同一份代码；
#   原 bshims 的 Sdram_Control_4Port/Sdram_RD_FIFO 只用于历史对照，不再进本入口。
#   YINGXU_SIM 只用于把 CDC 参数透传给 EG_LOGIC_FIFO 仿真模型（真实硬 FIFO 无此参数）。
$Entries['bboard_sys'] = @{
    Defines  = @('BBOARD_SYS', 'YINGXU_SIM')
    Stream   = 'out\vp_720_5f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_720_5f.yxv2', '+WD=12000000')
    Sources  = @(
        'tb\tb_yxvp_bboard.v',
        "$VP\yingxu_vq_board_top.v",
        "$VP\yx_vp_band.v",
        "$VP\yx_vp_ixbuf.v",
        "$VP\yx_vp_ixdec.v",
        "$VP\yx_b_hdr_parse.v",
        "$VP\yx_b_ctrl_rx.v",
        "$VP\yx_b_pause_hold.v",
        'src\eth_udp_rx_gmii.v',
        'src\ip_checksum.v',
        'src\crc32_d8.v',
        "$VP\yx_b_ix_seq_wr.v",
        "$VP\yx_b_ix_fetch.v",
        "$VP\yx_b_scanout.v",
        "$VP\yx_b_scanout_play.v",
        # ★ P5：PHY 上电配置（MDIO 主机 + RTL8211F 序列）——顶层无条件实例化，
        #   仿真里 eth_mdio 由 TB 挂 PULLUP，序列走"PHY 未响应 → 跳过写"分支。
        "$VP\yx_b_mdio.v",
        "$VP\yx_b_phy_init.v",
        'src\user_source\hdl_source\video_source_test.v',
        "$BSHM\EG_LOGIC_FIFO.v",
        "$BSHM\EG_LOGIC_BRAM.v",
        "$BSHM\EG_PHY_PLL.v",
        "$BSHM\EG_PHY_SDRAM_2M_32.v",
        "$BSHM\BUFG_0.v",
        "$CTRL\b_board\Sdram_Control_4Port_b.v",
        "$CTRL\b_board\Sdram_RD_FIFO_b.v",
        "$BSHM\pll_hdmi1_4b.v",
        "$CTRL\sdram_ip.v",
        "$CTRL\command.v",
        "$CTRL\control_interface.v",
        "$CTRL\sdr_data_path.v",
        "$CTRL\Sdram_PLL.v",
        "$CTRL\Sdram_WR_FIFO.v"
    )
}

# ---- 入口 3: bboard_key（KEY-only 合成流金标验收）----
# 金标公式（idx=(blk*11+frame*313)%CBSIZE、码本字=i+j）只对 tb_gen_key_stream 生成
# 的合成流成立。docs 版参数喂真实编码流 vp_720_5f.yxv2 → 金标必然全错
# （证据 out\sim\bboard_sys_20261111_164147：BOOK=65535×8、PATCH idx=43 恒值均为真实流
#   内容，与旧通过记录 ixpipe_regress.log 的 WR#1 data=002b 一致，非 RTL 错）。
# 本入口 = bboard_sys 源单/门禁 + 合成码流（历史命令 B 的码流选择）。
$Entries['bboard_key'] = @{
    Defines  = @('BBOARD_SYS', 'YINGXU_SIM')
    Stream   = 'out\vp_720_key.yxv2'
    # WD 8M→12M（YX6）：YX4 §五.2 实测 KEY-only 5 帧 7.91M 拍、裕量仅 1.1%；
    # fetch v5（cp 分时）对 KEY 流零扰动，裕量不变，WD 提至与 sys 同档消除边缘风险。
    PlusArgs = @('+STREAM=out\vp_720_key.yxv2', '+WD=12000000')
    Sources  = $Entries['bboard_sys'].Sources
}

# ---- 入口 4: eth_rx（P4 以太网入口独立验收，快速迭代）----
# GMII 帧发生器 → yx_b_eth_rx → 逐字节对拍源文件。
# 用例：坏 CRC 包整包丢弃、错端口包被厂商核丢帧、广播 MAC 接收、消费者背压。
$Entries['eth_rx'] = @{
    Defines  = @()
    Stream   = 'out\vp_720_5f.yxv2'
    PlusArgs = @('+STREAM=out\vp_720_5f.yxv2')
    Sources  = @(
        'tb\tb_eth_rx.v',
        "$VP\yx_b_eth_rx.v",
        "$VP\yx_b_ctrl_rx.v",
        "$VP\yx_b_pause_hold.v",
        'src\eth_udp_rx_gmii.v',
        'src\ip_checksum.v',
        'src\crc32_d8.v',
        'src\rgmii_to_gmii.v',
        "$BSHM\BUFG_0.v",
        "$BSHM\IDDR_0.v",
        "$BSHM\EG_LOGIC_IDELAY.v",
        # ★ P7-a：yx_b_afifo 的字节 FIFO 改显式 EG_LOGIC_BRAM（BRAM=1），需 shim
        "$BSHM\EG_LOGIC_BRAM.v"
    )
}

# ---- 入口 5: bboard_sys_eth（P4 全链路：UDP 码流 → 解码/渲染/扫描 → HDMI AXIS）----
# 判据与 bboard_sys 完全一致（golden/igold/axerr/…）+ 传输层零丢包。
# WD 16M：以太网按消费能力节流，总拍数略高于文件直推。
$Entries['bboard_sys_eth'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM')
    Stream   = 'out\vp_720_5f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_720_5f.yxv2', '+WD=16000000')
    Sources  = $Entries['bboard_sys'].Sources + @(
        "$VP\yx_b_eth_rx.v",
        'src\rgmii_to_gmii.v',
        # 注：BUFG_0.v 已在 bboard_sys 源单里（P5 给 RXC 加 BUFG 用），此处不再重复
        #     —— 重复会让 iverilog 报 "BUFG_0 has already been declared"。
        "$BSHM\IDDR_0.v",
        # ★ P6：rgmii_to_gmii 里 RGMII RX 数据路径加了 EG_LOGIC_IDELAY（直通 shim）
        "$BSHM\EG_LOGIC_IDELAY.v"
    )
}

# ---- 入口 5b: eth_stress（吞吐压力：不节流按线速灌包，测饱和点与可持续吞吐）----
# ★ 为什么需要：默认入口的发送进程有一句 `while (eth_room < len+128) ...`，
#   即 **TB 会等 FIFO 有空位才发**。所以 bboard_sys_eth 的 drop=0 / bytes 精确
#   匹配只证明"在 TB 配合的节奏下不丢包"，**没有证明设计能承受不配合的真实主机**。
#   这里用 +NOSTALL 关掉节流，按 GMII 线速（125 MB/s）不间断灌，看设计能吃掉多少。
#
# ★ 判据是**换**不是放宽：不节流必然整包丢弃、码流不完整，所以解码/金标/逐带
#   对拍判据在此不适用（TB 内已按 nostall 分支切换，默认入口的判据一个字没动）。
#   压力模式只判两件事，见 tb_yxvp_bboard.v 的注释。
#
# Golden=$false：压力模式不判金标，省掉 gen_golden 的时间。
# WD 3M：发送窗口约 24 万拍（298KB ÷ 125MB/s），其余留给渲染收尾。
$Entries['eth_stress'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM')
    Stream   = 'out\vp_720_5f.yxv2'
    Golden   = $false
    PlusArgs = @('+STREAM=out\vp_720_5f.yxv2', '+WD=3000000', '+NOSTALL')
    Sources  = $Entries['bboard_sys_eth'].Sources
}

# ---- 入口 5c: p6_e2e（P6 端到端：板 A 发送器 → GMII 直连 → 板 B 全链路）----
# 判据与 bboard_sys_eth 完全一致（golden/igold/axerr/…）+ 传输层零丢包。
# 与 bboard_sys_eth 的唯一差别：GMII 源由 **yx_a_vq_sender**（开环节流 + 分片 UDP）
# 驱动，而不是 TB 自己的包发生器 —— 即验证"SD 上的流经以太网喂给 B"这条链路。
#
# ★ 速率：帧锁存、按帧类型分周期（推导见 yx_a_vq_sender.v 文件头）：
#   KEY   T_KEY_CYC=12M clk125（96ms，1.2 MB/s）—— KEY 起步有 ~2.5ms 消费死窗
#         （ixwr 写带宽被渲染占用），死窗内 A 的累积 ≤ FIFO 有效余量 ~6.1KB
#         ⇒ KEY 速率 ≤1.22 MB/s（含 2 倍死窗安全系数）。
#   DELTA T_DELTA_CYC=2.75M clk125（22ms）—— DELTA 边界实测无死窗。
#   PRO   PRO_CYC=1M clk125（8ms）。
#   【修正记录】①初版照搬 P5 §5F 的 6.81 MB/s 取 BYTE_DIV=20 → drop=85（该值是
#   VQ-1024 自己的源码率，不是 B 能力常数）；②统一 22ms 帧锁存 → KEY3 起步死窗
#   丢 8 包；③P7-a：B FIFO 16KB（AW=14）后 KEY 28ms（4.11 MB/s）实测丢 30 包
#   —— **死窗不是常数**（1.07 MB/s 时 ≤5.5ms，4.11 MB/s 时 ~15ms，见
#   docs/YX_BBOARD_P7_PACING_20261128.md）；KEY 退到 57.6ms（2.0 MB/s）定界。
#   ★ WD 依据（帧锁存实际时长，clk100）：
#     PRO 0.8M + KEY0 4.6M + DELTA1 1.05M + DELTA2 1.05M + KEY3 4.6M + DELTA4 1.05M
#     = 13.0M 拍 + 收尾渲染 ~3M → 合计 ≈ 16M → 取 **18M**。
$Entries['p6_e2e'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E')
    Stream   = 'out\vp_720_5f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_720_5f.yxv2', '+WD=18000000')
    Sources  = $Entries['bboard_sys_eth'].Sources + @(
        "$VP\yx_a_vq_sender.v",
        'src\eth_udp_tx_gmii.v'
    )
}

# ---- 入口 5d: p7_credit（P7-b：credit 回传 + 驱动发送，A→B 闭环自适应）----
# 判据与 p6_e2e 完全一致（5 帧/金标/AXIS/零丢包）+ credit 诊断（magic/seq/超时）。
# ★ credit 速率不受 Bresenham 窗口限制：A 按 B 实际 room 发，自动逼近 B 能力上限。
#   TB 内环回：B 的 credit GMII → A 的 credit RX（同一 gmii_clk 域）。
#   +CR_CAP=N 可把 B 上报的 room 压到 N（窄带用例：验证 A 正确降速、不丢包）。
$Entries['p7_credit'] = @{
    # ★ P7-c：加 CREDIT_TX —— 让**板级 TX 通路**（credit_tx + gmii_to_rgmii + PLL +
    #   ODDR shim）也一起例化/编译，保证 TD 的源单在仿真侧同样能过 elaboration。
    #   credit 协议环回仍走 TB 的 GMII 直连（保持 P7-b 判据不变）；
    #   A 侧 CDC（yx_a_credit_cdc）已串在 credit_rx → 发送器之间。
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E', 'P7_CREDIT', 'CREDIT_TX')
    Stream   = 'out\vp_720_5f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_720_5f.yxv2', '+WD=18000000')
    Sources  = $Entries['p6_e2e'].Sources + @(
        "$VP\yx_b_credit_tx.v",
        "$VP\yx_a_credit_rx.v",
        "$VP\yx_a_credit_cdc.v",
        "$BSHM\pll_eth_tx_125m.v",        # sim shim（TD 用 al_ip 的真 PLL）
        'src\gmii_to_rgmii.v',
        "$BSHM\ODDR_0.v"
    )
}

# ---- 入口 5e: a_loop（P7-e2：真实 A 顶层 → B，2 帧流循环 3 次 + 负控）----
# A 顶层 yx_a_vq_top（SRC_MEM=1）吃 2 帧截断流（f0 KEY + f1 DELTA），
#   sender → dbg_gmii（RGMII 前最后一级 SDR 字节）→ B 的 u_ethrx，
#   B 的 RX 时钟用 A 的 dbg_clk125（真实跨板时钟域）。
# credit 由 TB 把 B 实时 room 注入 A（每 64 个 A clk125 一次）。
# ★ 判据在既有 5 帧判据上追加：hdr_ok 上升 3 / stream_reset 2 / commit 1→6 单调 /
#   cr_mode 恒 0 / cr_to=0 / frames_done=6 / drop=0 / hdr_err=0。
# ★ GAP=2,000,000@50M=40ms：必须大于 B 的**实际段排空 ~33ms**再加 0.5ms 看门狗
#   （只大于看门狗不够：2ms 的源侧 GAP 会在 B 排空前结束，B 输入没有空闲）。
#   负控 +GAP_CYC=20000@50M=0.4ms < 0.5ms → 必须 FAIL。
#   B 看门狗的 defparam 路径是 u_top.REAL_IX.u_hdr（REAL_IX generate 块内）。
$Entries['a_loop'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP')
    Stream   = 'out\vp_720_2f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_720_2f.yxv2', '+LOOPS=3',
                 '+GAP_CYC=2000000', '+WD=20000000')
    Sources  = $Entries['p7_credit'].Sources + @(
        "$VP\yx_a_vq_top.v",
        "$VP\yx_a_afifo.v",
        "$VP\yx_a_vqdir.v",
        "$VP\yx_a_vq_player.v",
        "$VP\yx_a_ctrl_tx.v",
        "$VP\yx_a_audio_tx.v",
        "$VP\yx_a_prefetch.v"
    )
}

# ---- 入口 5f: a_loop_small（P7-e2 调试用：320×180，3 圈 6 帧，几分钟）----
# 判据与 a_loop 完全相同，只把分辨率降下来：单帧时间降一个数量级以上。
# 720p 只做最终一次全量确认；调试判据（commit 基数/hdr_ok/stream_reset）先用这个。
$Entries['a_loop_small'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP',
                 'YXVP_W=320', 'YXVP_H=180')
    Stream   = 'out\vp_320x180_2f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_320x180_2f.yxv2', '+LOOPS=3',
                 '+GAP_CYC=2000000', '+WD=3000000')
    Sources  = $Entries['a_loop'].Sources
}

# ---- 入口 5g: a_loop_gapneg（P7-g2 负控：段间静默 0.4ms < 0.5ms 必须 FAIL）----
$Entries['a_loop_gapneg'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP')
    Stream   = 'out\vp_720_2f.yxv2'
    Golden   = $true
    PlusArgs = @('+STREAM=out\vp_720_2f.yxv2', '+LOOPS=2',
                 '+GAP_CYC=20000', '+WD=20000000')
    Sources  = $Entries['a_loop'].Sources
}

# ---- 入口 6: mdio（Clause 22 MDIO 主机独立验收，秒级）----
# 含 PHY 行为模型：验证帧格式逐位、读写往返、TA 释放总线。
$Entries['mdio'] = @{
    Defines  = @()
    PlusArgs = @()
    Sources  = @(
        'tb\tb_mdio.v',
        "$VP\yx_b_mdio.v"
    )
}

# ---- 入口 7: phy_init（RTL8211F 上电配置序列独立验收，秒级）----
# PHY 模型带寄存器文件：验证序列顺序、bit3 清零、其他位不破坏、未响应时跳过写。
$Entries['phy_init'] = @{
    Defines  = @()
    PlusArgs = @()
    Sources  = @(
        'tb\tb_phy_init.v',
        "$VP\yx_b_mdio.v",
        "$VP\yx_b_phy_init.v"
    )
}

# ---- 入口 8: a_vqdir（P7-f f1 L1：YXVQ 目录解析，秒级）----
# Pre 先用 mk_vqdisk.py 生成 3 段镜像；TB 读回前 512 B 逐字段校验。
$Entries['a_vqdir'] = @{
    Defines  = @('YINGXU_SIM')
    Golden   = $false
    Pre      = 'python -I tools\mk_vqdisk.py -o out\vqdisk_test.img --flags loop,next,0 out\vp_720_5f.yxv2 out\vp_720_2f.yxv2 out\vp_320x180_2f.yxv2'
    PlusArgs = @('+DISK=out\vqdisk_test.img')
    Sources  = @(
        'tb\tb_a_vqdir.v',
        "$VP\yx_a_vqdir.v",
        "$BSHM\EG_LOGIC_BRAM.v"
    )
}

# ---- 入口 9: a_player（P7-f f1 L2：目录/选段/暂停/切段/循环 FSM，秒级）----
$Entries['a_player'] = @{
    Defines  = @('YINGXU_SIM')
    Golden   = $false
    PlusArgs = @()
    Sources  = @(
        'tb\tb_a_player.v',
        "$VP\yx_a_vq_player.v",
        "$VP\yx_a_vqdir.v",
        "$BSHM\EG_LOGIC_BRAM.v"
    )
}

# ---- entry 9b: a_player_flags（F3：目录 flags loop/next 模式，秒级）----
$Entries['a_player_flags'] = @{
    Defines  = @('YINGXU_SIM')
    Golden   = $false
    PlusArgs = @('+FLAGS=1')
    Sources  = $Entries['a_player'].Sources
}

# ---- entry 10: a_menu (P7-f f2, 720p GATE-MENU, seconds) ----
$Entries['a_menu'] = @{
    Defines  = @('YINGXU_SIM')
    Golden   = $false
    PlusArgs = @()
    Sources  = @(
        'tb\tb_a_menu.v',
        "$VP\yx_a_menu.v",
        "src\user_source\hdl_source\yingxu_font8x16_lite.v"
    )
}

# ---- entry 10c: b_audio_telem (F5 B板音频计数 UART 遥测单元测试, seconds) ----
$Entries['b_audio_telem'] = @{
    Defines  = @()
    Golden   = $false
    PlusArgs = @()
    Sources  = @(
        'tb\tb_b_audio_telem.v',
        "$VP\yx_b_audio_telem.v"
    )
}

# ---- entry 10b: audio_vol (F1 运行时音量单元测试, seconds) ----
$Entries['audio_vol'] = @{
    Defines  = @()
    Golden   = $false
    PlusArgs = @()
    Sources  = @(
        'tb\tb_audio_volume.v',
        'src\user_source\hdl_source\yingxu_audio_volume.v'
    )
}

# ---- entry 11: a_player_l3 (P7-f L3: player -> A top -> B, 3 segments) ----
$Entries['a_player_l3'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP', 'A_PLAYER')
    Stream   = 'out\vp_720_2f.yxv2'
    Golden   = $true
    Pre      = 'python -I tools\mk_vqdisk.py -o out\vqdisk_720_2f_3.img out\vp_720_2f.yxv2 out\vp_720_2f.yxv2 out\vp_720_2f.yxv2'
    PlusArgs = @('+STREAM=out\vp_720_2f.yxv2', '+LOOPS=3',
                 '+GAP_CYC=2000000', '+WD=20000000',
                 '+DISK=out\vqdisk_720_2f_3.img')
    Sources  = $Entries['a_loop'].Sources
}

# ---- entry 12: a_soak（P7-g2 真实 720p：同一 30 帧流两个条目，暂停+切段）----
$Entries['a_soak'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP', 'A_PLAYER', 'A_SOAK',
                 'SOAK_GMAX_64')
    Stream   = 'out\soak_720_0.yxv2'
    Golden   = $false
    Pre      = 'python -I tools\sim\soak_prep.py --tag soak_720_same --disk out\soak_720_0.yxv2 out\soak_720_0.yxv2 --play out\soak_720_0.yxv2 --disk-out out\soak_720_same.img --golden-dir out\g720'
    PlusArgs = @('+STREAM=out\soak_720_0.yxv2', '+LOOPS=2',
                 '+FPP=30', '+HDR_EXPECT=2', '+RESET_EXPECT=1',
                 '+WANT_FRAMES=60', '+CP_EXPECT=3109070',
                 '+BYTES_EXPECT=1148536', '+GAP_CYC=2000000',
                 '+DISK=out\soak_720_same.img',
                 '+GOLDEN_IDX=out\g720\idx.mem',
                 '+GOLDEN_FB=out\g720\fb.mem',
                 '+CASE=6', '+SEG_FRAMES=30',
                 '+PAUSE_BYTE1=357977', '+PAUSE_CYC=20000',
                 '+WD=180000000')
    Sources  = $Entries['a_loop'].Sources
}
# ---- entry 12b: a_soak_10（P7-g2 阻断复现：单段 10 帧，含 f7 ch=0）----
$Entries['a_soak_10'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP', 'A_PLAYER', 'A_SOAK',
                 'SOAK_GMAX_16')
    Stream   = 'out\soak_720_10.yxv2'
    Golden   = $false
    Pre      = 'python -I tools\sim\soak_prep.py --tag soak_720_10one --disk out\soak_720_10.yxv2 --play out\soak_720_10.yxv2 --disk-out out\soak_720_10one.img --golden-dir out\g7210one'
    PlusArgs = @('+STREAM=out\soak_720_10.yxv2', '+LOOPS=1',
                 '+FPP=10', '+HDR_EXPECT=1', '+RESET_EXPECT=0',
                 '+WANT_FRAMES=10', '+CP_EXPECT=517913',
                 '+BYTES_EXPECT=213812', '+GAP_CYC=2000000',
                 '+DISK=out\soak_720_10one.img',
                 '+GOLDEN_IDX=out\g7210one\idx.mem',
                 '+GOLDEN_FB=out\g7210one\fb.mem',
                 '+CASE=0', '+SEG_FRAMES=10', '+STOP_ON_ERR=1',
                 '+WD=20000000')
    Sources  = $Entries['a_loop'].Sources
}
# 兼容入口名：同一 720p 长稳用例
$Entries['a_soak_720'] = $Entries['a_soak']

# ---- 入口 12c: a_soak_bad（P7-g2 负控：KEY 索引区坏 1 bit 必须金标 FAIL）----
$Entries['a_soak_bad'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP', 'A_PLAYER', 'A_SOAK',
                 'SOAK_GMAX_16')
    Stream   = 'out\soak_720_bad.yxv2'
    Golden   = $false
    PlusArgs = @('+STREAM=out\soak_720_bad.yxv2', '+LOOPS=1',
                 '+FPP=3', '+HDR_EXPECT=1', '+RESET_EXPECT=0',
                 '+WANT_FRAMES=3', '+CP_EXPECT=114978',
                 '+BYTES_EXPECT=162847', '+GAP_CYC=2000000',
                 '+DISK=out\soak_720_bad1.img',
                 '+GOLDEN_IDX=out\g720d2\idx.mem',
                 '+GOLDEN_FB=out\g720d2\fb.mem',
                 '+CASE=0', '+SEG_FRAMES=3',
                 '+WD=10000000')
    Sources  = $Entries['a_loop'].Sources
}

# ---- 入口 12d: a_soak_3x2（P7-g2a 回归：720p 3 帧 × 2 条目，暂停+切段）----
# ★ PAUSE_BYTE1=147992：f1 帧头为 147993..147997。TB 的 soak_pp 比触发点晚 3 拍
#   （实测 +3 字节），故实际停在 ~147995（帧头内，与 30×2 的 f15 帧头暂停同位）。
#   旧值 147996 会停到 147999 = f1 帧体第 2 字节：A 侧 yx_a_vq_sender 的
#   "流截断兜底"（paced 且源空闲 → PS_DONE）把暂停当成段尾，恢复后永久停发
#   （基线 B RTL 同样复现，见 docs §3.6）。那是 A 侧既有问题，本入口不覆盖帧体暂停。
# ★ PAUSE_CYC=20000：单位是 ref_clk（50 MHz）周期 = 400 us，必须 < TB 给 B 的
#   看门狗 50,000 clk100 = 500 us（板上 50 ms）。实测 200000（4 ms，链 2）与
#   40000（0.8 ms，链 3）都在暂停期间触发看门狗：hdr_parse 回 S_MAGIC，恢复后
#   本段余下字节被吞、hdr_err 置位、f1/f2 永不提交。旧通过样本 v3 用的正是
#   20,000。a_soak（30×2）同步改为 20000。
$Entries['a_soak_3x2'] = @{
    Defines  = @('BBOARD_SYS', 'BBOARD_ETH', 'YINGXU_SIM', 'P6_E2E',
                 'P7_CREDIT', 'CREDIT_TX', 'A_LOOP', 'A_PLAYER', 'A_SOAK',
                 'SOAK_GMAX_16')
    Stream   = 'out\soak_720_dbg0.yxv2'
    Golden   = $false
    Pre      = 'python -I tools\sim\soak_prep.py --tag soak_720_dbg_same --disk out\soak_720_dbg0.yxv2 out\soak_720_dbg0.yxv2 --play out\soak_720_dbg0.yxv2 out\soak_720_dbg0.yxv2 --disk-out out\soak_720_dbg_same.img --golden-dir out\g720d3'
    PlusArgs = @('+STREAM=out\soak_720_dbg0.yxv2', '+LOOPS=2',
                 '+FPP=3', '+HDR_EXPECT=2', '+RESET_EXPECT=1',
                 '+WANT_FRAMES=6', '+CP_EXPECT=229956',
                 '+BYTES_EXPECT=325694', '+GAP_CYC=2000000',
                 '+DISK=out\soak_720_dbg_same.img',
                 '+GOLDEN_IDX=out\g720d3\idx.mem',
                 '+GOLDEN_FB=out\g720d3\fb.mem',
                 '+CASE=6', '+SEG_FRAMES=3',
                 '+PAUSE_BYTE1=147996', '+PAUSE_CYC=100000',
                 '+WD=20000000')
    Sources  = $Entries['a_loop'].Sources
}

# ---- P7-g2b：暂停/恢复协议变体（同一 3x2 用例，只改暂停位置/长度/开关）----
#   ref_clk(50MHz) 拍：1 ms=50000, 2 ms=100000, 20 ms=1000000, 100 ms=5000000。
#   有了控制通道 + 看门狗冻结，暂停长度不再受 B 0.5 ms 看门狗约束。
$p3 = $Entries['a_soak_3x2']
function New-SoakVariant([string]$base, [string]$from, [string]$to) {
    $b = $Entries[$base]
    $args2 = @($b.PlusArgs | ForEach-Object { $_ -replace $from, $to })
    return @{
        Defines  = $b.Defines
        Stream   = $b.Stream
        Golden   = $b.Golden
        Pre      = $b.Pre
        PlusArgs = $args2
        Sources  = $b.Sources
    }
}
# 帧体暂停 1 ms / 20 ms / 100 ms
$Entries['a_soak_p1ms']   = New-SoakVariant 'a_soak_3x2' '\+PAUSE_CYC=\d+' '+PAUSE_CYC=50000'
$Entries['a_soak_p20ms']  = New-SoakVariant 'a_soak_3x2' '\+PAUSE_CYC=\d+' '+PAUSE_CYC=1000000'
$Entries['a_soak_p100ms'] = New-SoakVariant 'a_soak_3x2' '\+PAUSE_CYC=\d+' '+PAUSE_CYC=5000000'
# 100 ms 暂停本身占 10M clk100 拍，放宽看门狗
$Entries['a_soak_p100ms'].PlusArgs = @($Entries['a_soak_p100ms'].PlusArgs | ForEach-Object { $_ -replace '\+WD=\d+', '+WD=40000000' })
# 帧头中暂停（f1 帧头 147993..147997，TB 按键晚 3 字节 → 停在 ~147995）
$Entries['a_soak_hdr']    = New-SoakVariant 'a_soak_3x2' '\+PAUSE_BYTE1=\d+' '+PAUSE_BYTE1=147992'
# KEY 帧中暂停（f0 KEY 帧体从 32793 起）
$Entries['a_soak_key']    = New-SoakVariant 'a_soak_3x2' '\+PAUSE_BYTE1=\d+' '+PAUSE_BYTE1=100000'
# 负对照：帧体暂停 2 ms 但不发 PAUSE（+NO_CTRL）→ B 看门狗触发，必须 FAIL
$Entries['a_soak_noc']    = New-SoakVariant 'a_soak_3x2' '\+PAUSE_CYC=\d+' '+PAUSE_CYC=100000'
$Entries['a_soak_noc'].PlusArgs += @('+NO_CTRL')

$Cfg = $Entries[$Entry]

# ---- 入口预处理（可选的 Pre 命令行；失败按 INPUT-FAIL 处理）----
if ($Cfg.Pre) {
    Write-Output ('PRE: ' + $Cfg.Pre)
    cmd /c $Cfg.Pre
    if ($LASTEXITCODE -ne 0) {
        Write-Output ('PRE-FAIL exit=' + $LASTEXITCODE + ' cmd=' + $Cfg.Pre)
        exit 1
    }
}

# ---- 文件金标预生成（真实流入口）----
# gen_golden.py 解析码流 → 每帧窗状态 idx.mem + 每帧行缓冲期望 fb.mem；
# 生成失败按 INPUT-FAIL 处理（不进编译/仿真）。
if ($Cfg.Golden) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($Cfg.Stream)
    $gdir = Join-Path $Root ('out\goldens\' + $stem)
    New-Item -ItemType Directory -Force -Path $gdir | Out-Null
    & python -I (Join-Path $Root 'tools\sim\gen_golden.py') (Join-Path $Root $Cfg.Stream) $gdir
    if ($LASTEXITCODE -ne 0) {
        Write-Output ('INPUT-FAIL: golden gen failed for ' + $Cfg.Stream)
        exit 1
    }
    $Cfg.PlusArgs += @(
        ('+GOLDEN_IDX=' + (Join-Path 'out\goldens' ($stem + '\idx.mem'))),
        ('+GOLDEN_FB=' + (Join-Path 'out\goldens' ($stem + '\fb.mem')))
    )
    Write-Output ('GOLDEN-GEN ok dir=' + $gdir)
}

# ---- 唯一输出名（时间戳三件套，绝不覆盖）----
$TS     = Get-Date -Format 'yyyyMMdd_HHmmss'
$OutDir = Join-Path $Root 'out\sim'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$VvpPath = Join-Path $OutDir ('{0}_{1}.vvp' -f $Entry, $TS)
$CmpLog  = Join-Path $OutDir ('{0}_{1}_compile.log' -f $Entry, $TS)
$SimLog  = Join-Path $OutDir ('{0}_{1}_sim.log' -f $Entry, $TS)

# ---- 输入预检 ----
$missing = @($Cfg.Sources | Where-Object { -not (Test-Path (Join-Path $Root $_)) })
if ($missing.Count -gt 0) {
    Write-Output ('INPUT-FAIL: missing ' + $missing.Count + ' file(s): ' + ($missing -join ', '))
    exit 1
}
if ($Cfg.Stream) {
    if (-not (Test-Path (Join-Path $Root $Cfg.Stream))) {
        Write-Output ('INPUT-FAIL: ' + $Cfg.Stream + ' not found')
        exit 1
    }
}

# ============================ 编译（门禁）============================
$argList = @('-g2005')
foreach ($d in $Cfg.Defines) { $argList += ('-D' + $d) }
$argList += @('-o', $VvpPath)
$argList += $Cfg.Sources
$argStr = $argList -join ' '

# cmd 层重定向（stdout+stderr 同文件）；路径均不含空格
# ★ 编译必须带超时：iverilog 遇病态源（如 always @* 组合读百万条目数组）会
#   **编译期死循环**（2026-11-27 实测：高 CPU 9~34 分钟、内存恒 60~90MB 不涨）。
#   原 cmd /c 无限等 → 永久挂 + 孤儿进程堆積。这里 Start-Process 拿 PID，
#   180s 超时即 taskkill /T /F 杀整棵树（cmd + iverilog），判 COMPILE-TIMEOUT。
$raw = "$CmpLog.raw"
$cmp = Start-Process -FilePath 'cmd.exe' `
        -ArgumentList ('/c ' + $IV + ' ' + $argStr + ' > ' + $raw + ' 2>&1') `
        -NoNewWindow -PassThru
# ★ 必须立刻取 Handle 强制打开进程句柄：否则进程（尤其秒退的编译）退出后
#   ExitCode 永远读不到 → null → 误判 COMPILE-FAIL。
#   （eth_rx 20261127_1403/1404 两连：vvp 已产出、脚本却报编译失败。
#     直接进程实验证实：不取 Handle → exitcode 为空；取 Handle → exitcode=0。）
$null = $cmp.Handle
if (-not $cmp.WaitForExit(180000)) {
    taskkill /PID $($cmp.Id) /T /F 2>$null | Out-Null
    Write-Output ('COMPILE-TIMEOUT entry=' + $Entry + ' limit=180s ivl=' + $IV)
    Write-Output ('  病态源排查顺序: ①always @* 里读大数组 ②编译期展开的大 for 循环')
    if (Test-Path $raw) { Get-Content $raw -Tail 15 | ForEach-Object { Write-Output ('  ' + $_) } }
    exit 1
}
# ★ 无参 WaitForExit 同步进程句柄：不带它，进程快速退出时 ExitCode 实测返回
#   $null → 误判 COMPILE-FAIL（eth_rx 20261127_140334 就这样：vvp 已产出，
#   脚本却报编译失败）。
$cmp.WaitForExit() | Out-Null
$rc = $cmp.ExitCode

$hdr  = 'cmd: ' + $IV + ' ' + $argStr + "`r`n"
$body = ''
if (Test-Path $raw) { $body = [IO.File]::ReadAllText($raw) }
[IO.File]::WriteAllText($CmpLog, $hdr + $body, (New-Object Text.UTF8Encoding $true))
Remove-Item $raw -ErrorAction SilentlyContinue

if ($rc -ne 0) {
    # 门禁：编译失败绝不运行 vvp
    Write-Output ('COMPILE-FAIL entry=' + $Entry + ' exit=' + $rc + ' log=' + $CmpLog)
    Get-Content $CmpLog -Tail 15 | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}
Write-Output ('COMPILE-OK vvp=' + $VvpPath)
if ($CompileOnly) { exit 0 }

# ============================ 运行 ============================
$simArg = $VvpPath
foreach ($p in $Cfg.PlusArgs) { $simArg += (' ' + $p) }
foreach ($p in $ExtraArgs)    { $simArg += (' ' + $p) }   # R8：额外 plusargs
cmd /c ($VVP + ' ' + $simArg + ' > ' + $SimLog + ' 2>&1')
$simRc = $LASTEXITCODE

# ============================ VERDICT ============================
$sumLine = Get-Content $SimLog | Where-Object { $_ -match 'TB-SUMMARY' } | Select-Object -Last 1
$verdict = 'FAIL'
if ($sumLine -and ($sumLine -match 'PASS') -and ($sumLine -notmatch 'FAIL')) { $verdict = 'PASS' }
$sumText = if ($sumLine) { $sumLine.Trim() } else { '(no TB-SUMMARY found)' }

$vLine = ('VERDICT: ' + $Entry + ' ' + $verdict + ' exit=' + $simRc + ' summary="' + $sumText + '"')
# 同步追加进 _sim.log 末尾（时间戳 + VERDICT 原文），便于事后追溯
[IO.File]::AppendAllText($SimLog, '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $vLine + "`r`n", (New-Object Text.UTF8Encoding $true))
Write-Output $vLine
Write-Output ('artifacts: vvp=' + $VvpPath + ' compile=' + $CmpLog + ' sim=' + $SimLog)

if (($verdict -eq 'PASS') -and ($simRc -eq 0)) { exit 0 } else { exit 1 }
