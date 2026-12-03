# P7-e — A 板发送链路集成（2026-12-02）

基线：仓库 `D:\yingxu-repo`，HEAD `6620b7a`（P7-d 封板：7/7 PASS、SWNS +0.227、LUT 4,868）。
本轮**只做 A 侧发送链路**；B 侧 `y_b_*` / `IO_b.adc` / `timing_b*.sdc` 一行未改。

---

## 1. 现状核实（改前）

| 事实 | 证据 |
|---|---|
| A 顶层 = `hardware_test_P0_UART_V5_CRC32.v`（树根），模块名 `hardware_test` | 文件 |
| A 顶层已有 SD SPI 子系统：`yingxu_sd_integration_probe` 驱动 `sd_mosi/sclk/cs_n`，`sd_miso` 输入；另有 `flush_active` 临时接管 | 顶层 :783-805 |
| A 顶层 eth 15 脚已约束在 `IO.adc`，但内部**从未使用**，原样 `eth_gtxc=0 / txd=0 / txen=0 / rst_n=0 / mdc=z / mdio=z` | 顶层 :967-972 |
| A 已包含 `sd_stream_reader.v` / `sd_stream_reader_core.v` / `sd_multi_reader.v` 及厂商 SD 栈 | `AC201_AL_board_test.al` |
| `al_ip/pll_eth_tx_125m/` 已存在（B 板 P7-c 的 50→125 MHz，VCO 1000/DIV 8） | 文件 |
| `yx_a_vq_sender` / `yx_a_credit_rx` / `yx_a_credit_cdc` 已入库，但从未被 TD 综合过（B 顶层不例化 sender） | 首轮 VQ TD 的 HDL-8007 |
| 旧 A 时序账（11-08）**过期**：−0.585 / −12.631；本轮裸基线重测为 **+0.307 / 0.000** | `out/atd/timing_base.rpt` |

★ 关键结论：A 的 SD 引脚**已被旧照片/卡带子系统占用**，VQ 构建不能并联第二套 SPI 主机；
必须做引脚归属切换，并把旧 SD 子系统压在复位里。

---

## 2. 实现（e1）

### 2.1 新增 `yx_a_vq_top.v`

```
SD 引脚 ─ sd_stream_reader(50M) ─┐
                                 ├─ yx_a_afifo(50M→125M) ─ sender.src_*
仿真 mem_*（SRC_MEM=1）──────────┘

eth_rxc ─ rgmii_to_gmii ─ yx_a_credit_rx ─ yx_a_credit_cdc ─ sender.cr_*

sender.gmii_tx_* ─ gmii_to_rgmii(ODDR×3) ─ eth_gtxc/txd/txen
```

- **源**：`sd_stream_reader` 固定 `START_SECTOR=3_000_000`、`SECTOR_COUNT=583`
  （297,989 B / 512 = 582.01 → **583**；用 582 会截掉末尾 5 字节，e3 会抓到）。
  读完 `done` 后静默 `GAP_CYC=5,000,000`（100 ms @50M，B 侧看门狗 50 ms 的 2 倍）再重读。
- **跨域**：`yx_a_afifo` 为 `yx_b_eth_rx.v` 中 `yx_b_afifo` 的机械复制改名
  （B 侧原文件零改动），AW=14 / BRAM=1 / 16 KB / FWFT。
- **credit**：`rgmii_to_gmii` → `yx_a_credit_rx`（默认 A credit 身份
  `00:0a:35:01:fe:c0 / 192.168.0.2:5001`）→ `yx_a_credit_cdc` → sender。
- **TX**：`gmii_to_rgmii` 的 ODDR×3 直接出 RGMII。
- **PHY**：`yx_b_mdio`（50 MHz / HALF_DIV=10 → 2.5 MHz MDC）+ `yx_b_phy_init`
  （100 ms 等待 + RTL8211F 页 0xd08/RXCR bit3 清零，与 B 板同流程）；
  `eth_rst_n = rst_n`（释放 PHY，内部 por 负责上电复位）。
- **仿真抽象**：`SRC_MEM=1` 用 `mem_valid/mem_data/mem_ready`（50M 域）替代 SD reader；
  `inj_cr_en=1` 时 `inj_cr_update/inj_cr_room` 直接注入 sender（硬件恒 0）。

### 2.2 A 顶层 `VQ_SEND` 门控

- `ifdef VQ_SEND`：例化 `yx_a_vq_top`；`sd_mosi/sclk/cs_n` 改由 VQ 驱动；
  旧 `yingxu_sd_integration_probe` 的 `sd_rst` 加 `sd_vq_hold=1`（压复位、放弃引脚）；
  eth 六根 tie-off 整体替换。
- `else`：保持 10-30 版原样（`eth_rst_n=0`、`mdc/mdio=z`、SD 由旧子系统驱动）。
- 默认构建**不例化**任何 vp 模块、不新增 PLL/时钟/IO。

### 2.3 复用 sender 暴露并修掉的两个 TD 真 bug

| # | 现象 | 根因 | 修法 |
|---|---|---|---|
| 1 | `HDL-8007 net 'acc[31]' is constantly driven from multiple places` | 解析状态机在 4 处写 `acc`，与 Bresenham always 块构成多驱动；iverilog 后者覆盖所以仿真过 | 4 个条件合成 `acc_clr` wire，`acc` 只在 Bresenham 单块赋值；`pace_tick` 时序保持原样 |
| 2 | 125M TX 自域 SWNS **−2.975 / 391 端点**，最差 `mb_reg → period_reg`（4 ADDER + MULT18，10.6 ns） | `period` 由 `body_len*DEG_DIV` + 比较 + mux 一级组合加载 | `body_len_r`（1 级加法）→ `frh_prod_r`（乘）→ `period`（比较/mux）两级流水；前两拍 PS_BODY 用旧 period（CREDIT 不走 Bresenham，DEGRADED 只影响前两字节节拍，字节数/顺序不变） |

另：`sd_write_addr.v:45` 的 `mode*7` 无宽度字面量改为 `mode*8'd7`（iverilog 兼容，
语义相同；TD 原本可过）。

---

## 3. 仿真

### e2 `tb/tb_a_link.v` — 逐字节链路

★ **RGMII 字节级环回在仿真里不可行**：`tb/bshims/ODDR_0.v` / `IDDR_0.v` 的注释明确
只保证"能例化、能跑、不产生 X"，GMII↔RGMII 的字节正确性由既有 IP + TD/板级保证。
因此逐字节判据取 **sender 的 GMII 输出**（RGMII 之前的最后一级 SDR 字节），
TB 内用 `eth_udp_rx_gmii` 重组 UDP payload，与源 `.yxv2` 比对——与 p6_e2e 同口径。

| 用例 | 结果 |
|---|---|
| CREDIT（`+STREAM=out/vp_720_5f.yxv2`） | `rn=297989 npkt=206 tx_frame=5 rxerr=0 cr_mode=0 tmo=0`，**ALL PASS** |
| DEGRADED（`+NOCREDIT`） | `rn=297989 npkt=206 tx_frame=5 rxerr=0 cr_mode=1 tmo=1`，**ALL PASS** |

DEGRADED 用例把仿真 `T_KEY/T_DELTA/PRO` 缩到 200k/100k/100k、`DEGRADED_KBPS=50000`
加速；**硬件默认值 7.2M/1.64M/1M + 2000 KB/s 不变**。两个用例都验证了：
payload 逐字节等于源、206 个 UDP 包无 CRC/长度错、A 源 MAC/IP/port 正确。

### e3 `tb/tb_sd_multi.v +FILE`

新增文件背书模式：`+FILE=<path> +FILE_LBA=<n>`，卡模型对固定 LBA 范围返回文件字节，
校验器逐字节比对（尾部 512 对齐用 0xFF 填充）。

```
RESULT-FILE: len=297989 sectors=583 exp_idx=298496 byte_err=0 first=1 last=1
RESULT-FILE: PASS (out/vp_720_5f.yxv2 @lba 3000000)
TB-SUMMARY: ALL PASS (file bytes=297989 checked=298496)
```

---

## 4. TD（route + STA，不出 bit）

### e4a 裸基线（`VQ_SEND` 未定义）

| 指标 | 值 |
|---|---|
| SWNS / STNS | **+0.307 / 0.000** |
| HWNS / HTNS | +0.021 / 0.000 |
| LUT / reg | 12,077 / 6,004 |
| bram / bram32k | 39/64 / **0/16** |
| IO / pad | 124 / 188, 128 |

旧账（11-08 的 −0.585 / −12.631）已作废；以本轮重测为准。

### e4b VQ_SEND 版（`-DVQ_SEND`）

| 时钟域 | 频率 | SWNS | 判定 |
|---|---|---|---|
| 50M `sys_clk_50m` | 50.0 | **+6.006** | ✓ |
| **125M TX `u_vq/u_pll/...clkc[0]`** | 125.0 | **−2.057** | ✗ 本轮新增域 |
| 125M RX `b_eth_rxc_125m` | 125.0 | +0.426 | ✓ |
| 73.3M 像素 `...U_pll/clkc[1]` | 73.3 | **−0.164** | ✗ 旧 cart CPU 路径（布局扰动） |
| 100M SDRAM | 100.0 | +0.639 | ✓ |
| 366.7M TMDS | 366.7 | +0.637 | ✓ |

- 全局：`SWNS −2.057 / STNS −249.091`，`HWNS +0.022 / HTNS 0.000`，**USR-8225 = 0**。
- 资源增量（相对裸基线）：**LUT +1,064（13,141）**、reg +143（6,147）、
  bram 39→30（旧 SD 子系统被压复位后裁掉）、**bram32k 0→4**、DSP 0→2、IO 124 不变。
- 异步组：新增 3 条（50M↔125M TX、125M TX↔RX、50M↔RX），均为非空组；
  原有 4 条保留。CDC hold 全清（HWNS 正）。
- **125M TX 剩余路径**：`frag_cnt[11] → launched_cnt.ce`（credit 记账：
  `pend_frag`/`win_over`/`launched_cnt` 组合链），不是本轮能安全改的
  （会动 P7-b/P7-c 已验证的 credit 窗口语义）。`period`/`acc` 两条更深路径已修掉：
  同参数 582 扇区网表从 −2.975 → **−1.824**；最终 583 扇区网表为 −2.057（差异为布局）。
- **73.3M −0.164**：`design_top_wrapper/u_cart/u_cpu/pc_r → flag_z`，是旧卡带 CPU
  的既有边际路径（裸基线 +0.280）；VQ 逻辑加入后布局变化把它推过 0，**不是 VQ 数据通路**。

---

## 5. A 板 PHY / MDIO（未上板）

- A 板 PHY 从未配过，本轮把 B 板验证过的流程接到 A：
  `eth_rst_n=rst_n` 释放 PHY → `yx_b_mdio` 2.5 MHz → `yx_b_phy_init` 100 ms 后
  读/清 RTL8211F 页 0xd08 / RXCR bit3（RGMII RX 内部延时）。
- 观测口 `phy_cfg_done / phy_cfg_skip / phy_rxcr_r` 已从 `yx_a_vq_top` 引出，
  但尚未接 LED/UART；上板（JTAG 下载、不烧 SPI）第一件事应看 `cfg_done/cfg_skip`
  与 `phy_rxcr_r`：`cfg_skip=1` 或 `rxcr=0xffff` = MDIO 没通（PHY 地址/strap/引脚问题）。
- 在 MDIO 通过之前，credit 回传不可信；sender 会按 10 ms 超时进 DEGRADED（不冻结），
  这正好是上板可观察的第二个判据（`cr_mode`、`cr_timeout_seen`）。

---

## 6. 护栏

- B 侧：`y_b_*`、`IO_b.adc`、`timing_b*.sdc` **未改**。
- A 默认构建（无 `VQ_SEND`）：不例化 VQ、不新增时钟/IO；eth tie-off 与 10-30 版一致。
- 引脚：`IO.adc` 未改；eth 15 脚已约束；SD 四脚复用（VQ 构建旧子系统让出）。
- 未 bitgen、未烧录；TD 只到 route + STA。

---

## 7. 文件

| 文件 | 说明 |
|---|---|
| `src/user_source/hdl_source/media/vp/yx_a_vq_top.v` | 新增聚合顶层 |
| `src/user_source/hdl_source/media/vp/yx_a_afifo.v` | 由 `yx_b_afifo` 机械复制的 50→125 异步 FIFO |
| `src/user_source/hdl_source/media/vp/yx_a_vq_sender.v` | `acc` 单驱动 + `period` 两级流水 |
| `src/user_source/hdl_source/media/sd/sd_write_addr.v` | `mode*8'd7` iverilog 兼容 |
| `hardware_test_P0_UART_V5_CRC32.v` | `VQ_SEND` 门控、SD 引脚归属、583 扇区 |
| `tb/tb_a_link.v` | 新增 e2 链路 TB |
| `tb/tb_sd_multi.v` | 新增 `+FILE/+FILE_LBA` 文件背书模式 |
| `timing_a_vq.sdc` | 新增 125M RX 时钟 + 3 条异步组 |
| `tools/td/a_base_route.tcl`、`a_vq_route.tcl` | A 板 route-only TD 源单（显式，不依赖 `.al`） |

### 未做 / 下一轮

1. **上板 PHY/MDIO 实测**（JTAG 下载，不烧 SPI）：先看 `cfg_done/cfg_skip/rxcr`，
   再看 credit 是否回来、`cr_mode` 是否从 DEGRADED 回 CREDIT。
2. **125M TX 剩余 −2.057**：credit 记账路径；若要清零，需要在 sender 的
   `pend_frag/win_over/launched_cnt` 上做寄存切片，并重跑 `p7_credit` 的
   CAP/LOSS/SILENT 用例确认窗口语义不变。
3. **73.3M −0.164**：旧卡带 CPU 边际路径，布局相关；可尝试换 seed 或对
   `u_cart/u_cpu` 加局部优化，不影响 VQ 功能。
4. RGMII TX 输出延时约束（PHY TX 侧 tsetup/thold）仍缺。
5. UI/选片/循环（P7-f）未做。
---

## 8. P7-e2（2026-12-02 晚）：125M TX 收敛 + RGMII 环回 + PHY 两档

### 8.1 125M TX 逐轮收敛

| 轮次 | 改动 | 125M TX SWNS | 73.3M | 最差路径（125M TX） |
|---|---|---|---|---|
| P7-e 基线 | 583 扇区网表 | **−2.057** | −0.164 | `mb_reg → period_reg`（4 ADDER + MULT18，10.6 ns） |
| pr7 | `credit_go_r`（发射许可打一拍，`cr_update` 当拍作废） | **−0.950** | +0.472 | `frag_cnt[8] → frag_full → pend_frag → win_over → credit_go_r`，10 级 / 8 ADDER |
| pr8 | `launched_shadow`（`win_used_base+launched_cnt` 寄存影子） | **−0.846** | −0.403 | `frag_rp[0] → frag_mem(DRAM) → vendor tx_data`，7 级，net 5.47 ns |
| pr9 | `frag_head` 两读预取（预取 + 发射预装） | **−1.003** | +0.120 | `frag_rp → frag_mem → 两路数据 mux → frag_head_r`，6 级（mux 反而更深） |
| pr10 | `frag_head` 单读地址 `rp+frag_pop` | **−0.412** | +0.043 | `win_sent → 32b cmp → src_ready → u_afifo BRAM csb`，net 3.59 ns |
| pr11 | `src_ready` 打一拍（push_byte 与 FIFO rd_en 同源） | **−0.330** | +0.146 | `cb_lo → MULT18 → cmp → period_reg`（PRO 周期未流水） |
| pr12 | `pro_period` 两级流水（同 `frh_period`） | **+0.146 ✓** | +0.684 | 0 违例 / 942 端点，STNS 0.000 |
| pr14 | 发送器流重入（PS_DONE→PS_FH0）初版 | **−0.151** | +0.576 | `'Y'` 8 位比较进了 `src_ready_r` 组合锥 |
| pr15 | `done_is_y` 打一拍（比较移出 ready 锥） | **+0.149 ✓** | +0.506 | 0 违例 / 943 端点，STNS 0.000 |
| pr16 | `tail_ok_r` 并入 `credit_go`（段尾放行） | **−0.166** | — | 回退：尾片放行比较进了 credit 锥（报告被 pr17 覆盖） |
| pr17 | `tail_ok_r` 移出 `credit_go`，改在 S_IDLE：`credit_go_r \|\| tail_ok_r` | **+0.103 ✓** | +0.535 | 0 违例 / 943 端点；全局 SWNS=0.103（clk2 即最差） |
| pr18 | pr17 同版重 route（确定性复核） | **+0.103** | +0.535 | 时钟表**逐行相同**（含 clk2 R-Period 7.897 / 434 扇出） |

> **最终 RTL（pr17/pr18）全局 SWNS +0.103 / STNS 0.000**；125M TX 0 违例（943 端点）。
> pr12→pr13、pr17→pr18 两组两次 route 的时钟表逐项相同（确定性成立）。
> `tail_ok_r` 只挂在 S_IDLE 发射条件上，不参与 `credit_go` 的握手许可，
> 因此没有把段尾判断引入 credit 比较锥（pr16→pr17 差 0.269 ns）。
> 资源：LUT 11,269 / bram32k 4 / DSP 3 / IO 124（pr17 route 后 `area_vq.rpt`）。
> 73.3M 是旧卡带 CPU 边际路径，逐轮在 −0.403…+0.684 之间跳，属布局噪声；
> 本轮**未改** `u_cart/u_cpu` 任何逻辑（按用户要求）。

### 8.2 credit 记账的三处时序改写（语义不变）

1. **`credit_go_r`**（pr7）：`credit_go` 打一拍后进 `S_IDLE` 发射条件；
   `cr_update` 当拍把旧许可作废。最坏陈旧量从"一个分片 1472 B"降到 **≤1 B**；
   `CREDIT_WIN=8192` 的余量账不变（原先覆盖在途 1472 + 准入 1488）。
2. **`launched_shadow`**（pr8）：把 `win_used_base + launched_cnt` 寄存成影子，
   在同样的两个事件（`cr_update` / 发射）更新，数值与原式**逐拍等价**；
   组合锥只剩 `shadow + pend_frag` 一次加法 + 比较。
3. **`src_ready` 打一拍**（pr11）：`push_byte` 与 AFIFO 的 `rd_en` 用同一根
   寄存后的 ready，切断 `win_sent(32b cmp) → src_ready → BRAM csb`。
   头/码本/帧体统一多一拍；吞吐由 `CR_PACE_DIV=10` 拍/字节决定，不受影响。

`frag_head` 读寄存（pr10/pr11）的字节序列等价性：vendor 在 `TX_DATA` 每拍采
`payload_dat_i`；读地址 `rp + frag_pop` 在 pop 拍预取 `mem[rp+1]`，非 pop 拍
持续预装 `mem[rp]`，与原先的组合读逐字节一致（`tb_a_sender` 逐字节对拍 9/9）。

### 8.3 仿真回归（本轮改动后）

| 用例 | 结果 |
|---|---|
| `tb_a_sender`（5 帧全流逐字节 + 节拍） | **ALL PASS**（`GATE checks=9 errs=0`） |
| `tb_a_restart`（同一条流喂两遍，重入） | **ALL PASS**（`tx_byte=312,776 / tx_frame=4`，`cr_mode=0 / cr_to=0`） |
| `tb_a_link` CREDIT | **ALL PASS**（`LINK checks=11 errs=0`） |
| `tb_a_link` DEGRADED（`+NOCREDIT`） | **ALL PASS**（`LINK checks=11 errs=0`） |
| `tb_rgmii_loop`（P7-e2 任务 B） | **ALL PASS**（`exp_n=116 out=116 errs=0`） |
| `tb_phy_init`（PHY 正常/无响应两档） | **ALL PASS** |
| A→B 3 圈（`a_loop`，2 帧流 ×3） | **ALL PASS**（见 §8.5；`hdr_ok=3 / stream_reset=2 / frames=6`） |
| A→B 负控（`+GAP_CYC=20000`） | **FAIL 符合预期**（`hdr_ok=1 / rst=0`；传输 322 包零丢） |
| `run_sim.ps1` 7 入口回归（2026-12-03 06:39–08:28，串行） | **7/7 ALL PASS**（bboard_key / p6_e2e / p7_credit / bboard_sys / bboard_sys_eth / eth_stress / eth_rx） |

`tb_rgmii_loop`：GMII 125M → `gmii_to_rgmii`（ODDR×3）→ TB 把 RXC 移相 2 ns
→ `rgmii_to_gmii` → GMII 逐字节比对。图案：4×00、4×FF、`55 AA 12 34`、
`DE AD BE EF`、32 B 递增、64 B LFSR、背靠背 1 B 包；源在 **negedge** 驱动
（ODDR 的 d0/d1 同沿捕获）。厂商两个 RGMII 文件一行未改。

`tb_phy_init` 两档：PHY 正常响应 → `cfg_done=1 / cfg_skip=0 / RXCR bit3 清零`；
PHY 无响应（`0xffff`）→ `cfg_done=1 / cfg_skip=1 / rxcr_r=0xffff`。
A 顶层参数 `PHY_ADDR=1`、`HALF_DIV=10`（50 MHz → 2.5 MHz MDC）、
`PHY_INIT_WAIT=5,000,000`（100 ms），与 B 板同流程。

### 8.4 p7_credit 六档（最终 RTL）

同一 vvp（`p7_credit_20261203_015723.vvp`）、同一 5 帧 720p 流、同一金标
（`out/goldens/vp_720_5f`，`+GOLDEN_IDX/+GOLDEN_FB` 必带，否则 `gidx_on=0`
时 golden 判据是空判）、`WD=18000000`，只变 plusarg：

| # | 用例 | 判别点（实测） | `E2ETX t` | `drop` | 判定 |
|---|---|---|---|---|---|
| 1 | 默认（不钳位） | `a_base=0`，满速 | 4,920,750 | 0 | **ALL PASS** |
| 2 | `+CR_CAP=0 +CR_CAP_REL=3000` | 2.5 ms：`a_base=8192 / pkt=0`；5 ms：`a_base=0 / pkt=20` | 5,179,750 | 0 | **ALL PASS** |
| 3 | `+CR_CAP=4096` | `a_base=4096`，仍满速（4096 ≥ 2×FRAG_LEN） | 4,920,750 | 0 | **ALL PASS** |
| 4 | `+CR_CAP=8192` | `a_base=0`，满速 | 4,920,750 | 0 | **ALL PASS** |
| 5 | `+CR_LOSS=7` | `gaps=2010 = tx_sent(14073)/7`，速率与基线相同 | 4,920,750 | 0 | **ALL PASS** |
| 6 | `+CR_SILENT=20000` | 2.5 ms `sil=1/mode=0`；12.5–17.5 ms `to=1/mode=1`；22.5 ms 回到 `mode=0/sil=0` | 6,707,374 | 0 | **ALL PASS** |

六档共同收口：`dec_frames=5 / frames_done=5 / bands=900 / golden=0 / scan=0 /
igold=0 / drop=0 / bytes=297989 / cpdeliv=166212 / axerr=0 / hdrerr=0`。
六档全部带金标（`GOLDEN=0` 为真实比对结果，非空判）。新 RTL 的
`E2ETX=4,920,750` 与 P7-e 基线逐位一致 —— 时序改写没有改变 credit 记账语义；
`CR_SILENT=20000` 的 6,707,374 与 P7-b 的 6,708,406 差 1,032 拍（0.015%，
`tail_ok` 段尾放行让恢复后的收尾略提前），同一量级。

### 8.5 A→B 3 循环

见 `docs/YX_AB_TO_B_LOOP_20261202.md`（正向 3 轮 6 帧 + `+GAP_CYC=20000` 负控）。
