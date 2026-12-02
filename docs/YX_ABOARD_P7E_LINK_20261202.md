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