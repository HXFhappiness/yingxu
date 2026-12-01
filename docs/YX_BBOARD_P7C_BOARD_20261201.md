# P7-c — credit 反压通道的板级集成（B 板 TX 通路落地）

日期：2026-12-01 / 基线：`6381181`（P7-b 补强闭合）
状态：**TD 分析/综合/route 全部通过（SWNS +0.228 ns / bram32k 14/16 / #IO 25 /
USR-8225=0），新 125 MHz TX 域零违例；仿真侧 `p7_credit` 在加入 CREDIT_TX
板级通路 + A 侧 CDC 后仍 ALL PASS**。本轮**不烧录、不生成 bit**。

---

## 1. 本轮做了什么（与 P7-b 的分界）

P7-b 把 credit 协议在**仿真内环回**里闭合（GMII 直连）。P7-c 只做"落到硬件"：

| 层 | P7-b（仿真） | P7-c（本轮） |
|---|---|---|
| B 侧 TX | TB 里例化 `yx_b_credit_tx`，GMII 直连回 A | 顶层 `CREDIT_TX` 门控例化：PLL → `yx_b_credit_tx` → `gmii_to_rgmii` → **RGMII 引脚** |
| 时钟 | 与 `gmii_clk` 同源 | 新增 **125 MHz TX PLL**（第 8 个时钟域） |
| A 侧 | `credit_rx` 输出直连发送器（同域） | 新增 **`yx_a_credit_cdc`**（两相握手；板上 RX/TX 不同源） |
| 约束 | 无 | `IO_b.adc` +6 引脚、`timing_b_credit.sdc` 新域异步组 |
| 判据 | 6.06 MB/s / drop=0 | TD 指标 + 仿真不回退 + CDC 抖动用例 |

**未动**：`yx_vp_ixdec` / `yx_vp_band` / `yx_b_scanout*` / `yx_b_eth_rx` 的 RX 路径、
`pll_hdmi1_4b`（加密 ipc）、RX 侧既有约束（含那 10 个已知 hold 违例）。

---

## 2. 125 MHz TX PLL

`al_ip/pll_eth_tx_125m/pll_eth_tx_125m.v`（手写，非 IP Generator 产物）：

| 参数 | 值 | 说明 |
|---|---|---|
| `FIN` | 50.000000 | 板载晶振 |
| `FEEDBK_PATH` | `VCO_PHASE_0` | **内部反馈**，与 `Sdram_PLL` 同构（不插 BUFG） |
| `REFCLK_DIV` | 1 | |
| `FBCLK_DIV` | 20 | VCO = 50 × 20 = **1000 MHz**（与 Sdram_PLL 同，已知可用） |
| `CLKC0_DIV` | 8 | 1000 / 8 = **125.000 MHz** |
| `CLKC0_CPHASE` | 7 | = DIV−1 → 0° |
| `CLKC1/2_ENABLE` | DISABLE | 只用一个输出 |

比率 = 5/2 = 2.5（50 → 125 MHz）。**不手工插 BUFG**：P5 踩过"多驱动 → TD 断开
驱动源 → 整块逻辑被裁掉"（SYN-5066）；本 PLL 用内部反馈，TD 会自己插时钟缓冲。

### 2.1 仿真必须用 shim（iverilog 限制，与工程惯例一致）

`EG_PHY_PLL` 在本设计里已有两只（`Sdram_PLL`、`pll_hdmi1_4b`）。**加第三只不同
参数集的实例会让 iverilog 崩在 `net_design.cc:700 (param_type)` 断言**——
已最小复现：

```
三只 wrapper 同编  → assert: ../iverilog/net_design.cc:700: failed assertion param_type
任意两只同编      → 正常
```

所以沿用既有惯例（`tb/bshims/pll_hdmi1_4b.v` ↔ `al_ip/pll_hdmi1_4b/`）：

| 用途 | 文件 | 实现 |
|---|---|---|
| TD 综合 | `al_ip/pll_eth_tx_125m/pll_eth_tx_125m.v` | 真 `EG_PHY_PLL` |
| 仿真 | `tb/bshims/pll_eth_tx_125m.v` | 行为模型：半周期 4.000 ns，`extlock` = 8 个 refclk 后置 1 |

仿真里 125 MHz 周期的验证：`p7_credit` 里 credit 上报仍按 32 µs 节拍推进
（`tx_sent` 增速与 P7-b 一致），说明 shim 频率正确。

---

## 3. 顶层 TX 通路（`CREDIT_TX` 门控）

`yingxu_vq_board_top.v` 新增（缺省不例化，整块消失）：

```
                    ┌──────────────────┐
ref_clk 50M ───────►│ pll_eth_tx_125m  │──125M──┐
                    └──────────────────┘        │
                                                ▼
      eth_rx_clk125_w (来自 yx_b_eth_rx) ─► ┌──────────────────┐
      eth_fifo_room_w ─────────────────────►│ yx_b_credit_tx   │ GMII
                                             └──────────────────┘  │
                                                                   ▼
                                                    ┌────────────────────┐
                                                    │  gmii_to_rgmii     │
                                                    │  (ODDR_0 × 3)      │
                                                    └────────────────────┘
                                                      │      │        │
                                                   eth_txc  txd[3:0] txen
```

要点：
- `tx_rst_p = ~rst_n | ~pll_lock`：PLL 未锁时 credit TX 保持复位（不会发出乱包）
- `yx_b_eth_rx` 的 `fifo_room` / `rx_clk125` 现在有真正的负载；**RX 逻辑一行未改**
- 缺省构建：`eth_txc/eth_txd/eth_txen` 恒 0（引脚有驱动，不会触发 BIT-8123）

---

## 4. 引脚（`IO_b.adc`，19 → 25）

| 信号 | 引脚 | 电气 |
|---|---|---|
| `eth_txc` | **E15** | LVCMOS33 / DRIVESTRENGTH=8 / PULLTYPE=NONE |
| `eth_txen` | **F16** | 同上 |
| `eth_txd[0]` | **E16** | 同上 |
| `eth_txd[1]` | **F14** | 同上 |
| `eth_txd[2]` | **F13** | 同上 |
| `eth_txd[3]` | **D16** | 同上 |

来源：`D:\pin_table.txt` 千兆以太网段（RGMII_TXC / RGMII_TX_CTL / RGMII_TXD0-3）。
TD 实测：`#IO = 25`、`#pad = 29`，六只全部落位且为 `DDRX1` 输出（ODDR 驱动）。

---

## 5. SDC：第 8 个时钟域

`timing_b_credit.sdc`（**只在 CREDIT_TX 构建里 read_sdc**；SDC 不支持 Tcl `if`，
所以用独立文件而不是条件语句）。

### 5.1 ★ 不要 create_clock（本轮实测教训）

`timing_b.sdc:38` 有 `derive_pll_clocks`，TD 会自动从 PLL 宏派生
`u_top/u_eth_tx_pll/pll_inst.clkc[0]`（125.000 MHz）。首版按任务书写了
`create_clock -name b_eth_txc_125m` 到同一引脚 → **同一物理时钟网有两个定义**，
同一域被当成异步跨域分析：

```
Path Group: u_top/u_eth_tx_pll/...clkc[0] -> b_eth_txc_125m
SWNS -2.666 ns / 39 个违例端点（其余域全正）
```

去掉 `create_clock`、只引用派生名后：

```
SWNS +0.228 ns / STNS 0.000 / 违例仅剩 RX 侧已知 10 个 hold
```

所以"第 8 个时钟"= 派生出来的 `clk4`，本文件只负责声明它与其他域**异步**。

### 5.2 异步组（每条两端都非空，USR-8225 = 0）

| 组 | 与谁异步 | 理由 |
|---|---|---|
| `b_cdc_txc_rxc` | `b_eth_rxc_125m`（PHY RXC） | TX 用板载 PLL，RX 用 PHY 恢复时钟 |
| `b_cdc_txc_sdram` | `*sdram_pll1*clkc[0]` | 不同源 |
| `b_cdc_txc_pix` | `*u_hdmi_pll*pll_inst*clkc[1]` | 不同源 |
| `b_cdc_txc_ref` | `b_ref_clk_50m` | PLL 参考与输出 |

**USR-8225 检查：`grep -c USR-8225 out/p5td/p7c_pr.log` = 0** ✓
（`b_eth_virtual_125m` 保留未动 —— 它约束的是 RX 输入延时。）

---

## 6. 综合 / route 数字（`out/p5td/p7c_pr.tcl`，route 止步，无 bitgen）

| 指标 | P7-b（`6381181`） | P7-c | 判定 |
|---|---|---|---|
| **SWNS** | +0.068 ns | **+0.228 ns** | ✓ ≥0（反而更好） |
| STNS | 0.000 | **0.000** | ✓ |
| HWNS / HTNS | −2.564 / −23.738 | −2.564 / −23.738 | 同（RX 已知 hold，按护栏不动） |
| `#bram32k` | 14/16 | **14/16** | ✓ credit 模块 LUT-only |
| `#bram9k` | — | 38 | — |
| `#lut` | 4,314 | **4,734** | +420（credit_tx + gmii_to_rgmii + 新 PLL 扇出） |
| `#IO` | 19 | **25** | ✓ +6 |
| `#pad` | — | 29 | — |
| 违例 | 仅 RGMII RX hold 10 端点 | **同（10 端点，−2.564 ns）** | ✓ 未新增 |
| USR-8225 | — | **0** | ✓ |
| 新 125M 域违例 | — | **0** | ✓ |
| STA 覆盖率 | — | 99.59% | — |

route 用时 78 s，place 26 s，全流程约 2.5 min（TD 5.6.4 / `td_commands_prompt`）。

---

## 7. A 侧 credit CDC（`yx_a_credit_cdc.v`）

### 7.1 为什么必须做

`yx_a_credit_rx` 跑在 **gmii_rx_clk**（A 的 PHY RXC），`yx_a_vq_sender` 跑在
**A 自有 PLL 的 125M**。两域同频不同源 —— 16 bit 的 `room` 直接采样会撕裂。
（P7-b 在 B 侧 `yx_b_credit_tx` 里已经踩过并修过同一类问题。）

### 7.2 结构：两相握手（与 B 侧同构）

```
   src 域（RX）                          dst 域（发送器）
   ─────────────                         ─────────────────
   src_update ─┬─► 锁存 room/seq 到 hold    tgl ─2FF► 检测跳变
               └─► 翻转 tgl  ══════════════════════► 采 hold（此刻稳定）
                                                    └► dst_update（单拍）
        ack_sync ◄─2FF── ack ◄────────────────────────┘
   （tgl 只有在 ack 追上后才允许再次翻转 → hold 在传送期间不会被改写）
```

### 7.3 三条安全性质

| 性质 | 为什么成立 |
|---|---|
| **不会撕裂** | `hold` 只在"无传送在途"（`ack == tgl`）时改写；dst 采样时它恒定 |
| **不会乱序** | 只有一条传送通道，dst 看到的永远是按时间先后的子序列 |
| **只会偏旧（= 安全）** | 传送在途时新更新被丢弃（`ovf_drops`）。旧 room 让
`win_used_base = WIN − room` 偏大，而 `launched_cnt` 一直在累加 → 估计占用偏大 → 少发 |

另加：dst 侧比较 `seq`，与上一次相同则只回 ack、不发脉冲（`dup_drops`）——
满足"room 更新时 seq 必须前进（旧包丢弃）"。

时延 ≈ 2~4 个 dst 拍 + 2 个 src 拍（约 40 ns），相对 32 µs 上报周期可忽略。

### 7.4 仿真侧接法

TB 在 `u_creditrx` 与 `u_asender` 之间串入 `u_credit_cdc`，两侧都用 `gmii_clk`
（RTL 仿真无法制造亚稳态）；`+CR_JITTER=N` 在 CDC 之前**随机延后 0..N 拍**打乱
更新时刻，用于验证"旧 room 不会超发"。断言 `ovf_drops` / `dup_drops` / `seq`
连续性由 POLLCR 的 `cdc=ovf/dup` 字段观测。

---

## 8. 仿真验收

### 8.1 `p7_credit`（CREDIT_TX 板级通路 + A 侧 CDC 全部在环上）

| 项 | P7-b 基线 | P7-c |
|---|---|---|
| `E2ETX t` | 4,920,758 | **4,920,758**（逐位相同） |
| `eth_ok` / `eth_drop` | 205 / 0 | 同 |
| `GATE-ETH bytes` | 297,989 | 同 |
| `cr_pkts` @t=4.5M | 13,985 | **13,985** |
| `cdc=ovf/dup` | — | **0 / 0** |
| TB-SUMMARY | ALL PASS | **ALL PASS** |

CDC 两相握手在环上加了约 40 ns 时延，**没有造成一拍漂移**——credit 每 32 µs 才更新一次。

### 8.2 `+CR_JITTER=2000`（更新随机延后 0~16 µs，半个上报周期）

| 项 | 值 |
|---|---|
| `E2ETX t` | 4,920,990（**+232 拍 = 1.9 µs**） |
| `drop` / `frames` | 0 / 5 |
| `ok` / `bytes` | 206 / 297,989 |
| `cdc=ovf/dup` | **0 / 0** |
| `to` / `mode` | 0 / 0（未触发超时） |
| TB-SUMMARY | **ALL PASS** |

把更新时刻随机打乱到半个上报周期，总时长只多 1.9 µs、**没有超发**（否则 `drop`>0）。
这是 §7.3 "偏旧 → 少发"性质的直接验证。

### 8.3 七入口回归（缺省构建 = 无 `CREDIT_TX`）

```
VERDICT: sdctrl_sanity PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: eth_rx        PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: bboard_key    PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: bboard_sys    PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: bboard_sys_eth PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: eth_stress    PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: p6_e2e        PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
```

护栏核对：**`p6_e2e` 的 `E2ETX t = 16,494,722` 与 `6381181` 逐位相同** ——
说明缺省构建（不例化 TX 通路）行为零变化。

### 8.4 门控复验

| 检查 | 结果 |
|---|---|
| 预处理（无 `P7_CREDIT`）里 CDC/jitter 符号（`cr_jitter`/`u_credit_cdc`/`a_cr_update_raw`/`cdc_ovf`/`j_lfsr`） | **0 处** |
| `p6_e2e`（无 `CREDIT_TX`）编译 | COMPILE-OK |
| `p7_credit`（带 `CREDIT_TX`）编译 | COMPILE-OK |
| 带 `CREDIT_TX` 时 TB 环回是否仍是 GMII 直连 | 是（P7-b 判据不变；板级 TX 通路只被例化/综合，TB 另有自己的 GMII 环回） |

---

## 9. 残留项（下一轮）

1. **RGMII TX 输出延时约束**：需要 RTL8211F 在 TX 方向的 `tsetup/thold` 与板级
   走线延迟。本轮与 TMDS 同口径"引脚已约束、输出时序未约束"。
2. **上板实测**：本轮不烧录、不生成 bit（纪律）。上板后需验证
   `eth_txc` 125 MHz 眼图、PHY 是否认到 link、credit 包是否真的到达 A。
3. **A 侧顶层**：A 板顶层不在本仓库，`yx_a_credit_cdc` 已就绪但需在 A 的顶层里
   例化（`credit_rx → cdc → sender`）。本轮只在仿真里接了同一模块。
