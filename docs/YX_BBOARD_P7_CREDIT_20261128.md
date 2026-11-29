# P7-b — A→B credit 回传通道（把"猜安全速率"换成"按 B 的余量发"）

日期：2026-11-28/29 / 基线：`fcb9ba1`（P7-a 闭合）
状态：**`p7_credit` 全量 ALL PASS（drop=0 / frames=5 / ax=0 / scan=0），速率 6.06 MB/s
为开环档的 3.35 倍并超过源码率；板级集成未做**

---

## 1. 为什么需要反压

P7-a 实测推翻了 P6 的"死窗是常数"假设：

| A 侧速率 | 实测死窗 | 结果 |
|---|---|---|
| 1.2 MB/s | ≤5.5 ms | 零丢包 |
| 2.0 MB/s | — | 零丢包（P7-a 交付档） |
| 4.11 MB/s | ~15 ms | **丢 30 包** |

死窗 = `ixdec` 吃完上一帧后的「解码收尾 + 窗口提交 + ixwr 排空」，被渲染/扫描抢占，
**随 A 的节奏超线性增长**。所以"FIFO 深度 × 固定死窗"的预算方法不成立：
开环固定节流要么丢包、要么跑不快。

credit 通道把这个问题换成：**B 周期性上报入口 FIFO 剩余空间，A 按余量发**。

---

## 2. 协议

### 2.1 报文
```
UDP payload 24 B:
  [0]   8'hA5    magic 高字节
  [1]   8'h5A    magic 低字节
  [2:3] room[15:0]    B 入口 FIFO 有效空余字节数（见 2.3）
  [4]   seq[7:0]      credit 包序号（8 位回绕）
  [5:23] 19 × 8'h00   填充
```
★ **payload 取 24 B（≥18 B）**：厂商 RX 核对 `payload < 18 B` 的包会在
RX_DATA→RX_DRP_DATA 分支空转 64K 拍（`yx_b_eth_rx.v` 头注释）。8 字节的
credit 包会把这个坑踩满。

### 2.2 地址与端口
| 字段 | 值 | 说明 |
|---|---|---|
| dst_mac | 板 A MAC `00:0a:35:01:fe:c0` | 数据流的 SRC |
| dst_ip | 板 A IP `192.168.0.2` | |
| **dst_port** | **5001** | **与数据流 5000 区分** |
| src_mac/src_ip | 板 B `00:0a:35:02:00:01` / `192.168.0.100` | |

A 侧接收用 `yx_a_credit_rx`（复用 `eth_udp_rx_gmii`，按 local_mac/ip/port 过滤 +
magic/seq 校验）。IP 头校验由厂商核完成（P6 已修其进位链/采样点问题）。

### 2.3 `room` 的定义（关键：不只是字节 FIFO）
```
room = min( 字节 FIFO 空余, 描述符 FIFO 空余 × 1472 )
```
**只报字节 FIFO 空余会 drop**（实测 `drop=1`）：死窗期间 B 的消费者停 →
描述符 FIFO（16 深）攒满 → 后续包被 `start_ok = !desc_full && fifo_room ≥ rx_len+16`
整包拒收，而字节 FIFO 仍显示有空余。P7-b 为此给 `yx_b_eth_rx` 增了
`desc_room` 输出（接口增量，不动数据通路）。

### 2.4 上报时机（取先到）
| 条件 | 周期 | 说明 |
|---|---|---|
| `room < 6144`（低水位） | 2 µs | 死窗逼近时加密 |
| `room` 变化 ≥ 1472（一个分片） | 立即 | 流式常态 |
| 常规周期 | 32 µs | 兜底 |

**带宽开销**：66 B（24 payload + 42 头/FCS）/ 32 µs = **2.06 MB/s = GMII 线速 1.6%**；
低水位时 66 B/2 µs = 33 MB/s（线速 26%），但此时 A 已被 credit 挡住、不争抢链路。

### 2.5 跨时钟域
`fifo_room` 在 **RX 125M 域**（`yx_b_eth_rx` 写侧）；credit TX 在 **B 自己的
TX 125M 域**（RGMII TXC 必须由 FPGA 输出，不能转发 RXC）。两域同频不同源，
多位总线直接采样会撕裂 → **两相握手**：
```
RX 域：每 64 拍、且上次传送已确认（ack == toggle）时，
       fifo_room → room_hold，翻转 room_toggle
TX 域：room_toggle 两级同步；变化即采 room_hold（此刻稳定）并 room_ack <= 翻转后的值
```
★ `room_ack` 必须回**翻转后**的值：回翻转前的值会让 RX 永远等不到确认 →
只采样一次（实测 `cr_room` 恒 16384 而 B 实际 456 → 超发 drop=64）。

---

## 3. A 侧发送：credit 驱动 + 降速 + 超时

### 3.1 占用窗口记账（`yx_a_vq_sender.v`，`USE_CREDIT=1`）
```
win_used_base = CREDIT_WIN − room        （cr_update 时重算）
launched_cnt  = 此后 A 发射的字节
门控：win_used_base + launched_cnt + 待发片长 ≤ CREDIT_WIN
      → 否则停发，等下一个 credit
```
`CREDIT_WIN = 8192`（= B FIFO 16384 − 安全余量 8192）。

**余量 8192 覆盖三项**（每一项都用实测标定过）：
| 项 | 量级 | 依据 |
|---|---|---|
| 往返延迟（快照 64 拍 + 上报 32 µs + 解析） | ≈4000 B @12.5 MB/s | 实测 2048/4096 余量都不够 |
| 分片量化（A 以 1472 B 为单位发射） | 1472 B | — |
| **`cr_update` 时已发出、尚未到达 B 的在途分片** | 1472 B | 若不显式计入，credit 虚高 1 个分片 → 实测 drop=1 |

### 3.2 保留"帧锁存"语义，但节拍改为快速常数
- YXV2 帧解析、1472 B 分片、帧边界冲残余片——**全部保留**（P6 确立，不退回整帧突发）
- "按帧类型分周期"的 Bresenham 由 credit 取代；但**保留一个 12.5 MB/s 的快速节拍**
  （`CR_PACE_DIV = 10` clk125/字节）：流控由 credit 负责，节拍只保证"两次上报之间的
  发射量 ≪ 余量"（32 µs × 12.5 MB/s = 400 B）。若直接放行到线速，32 µs 内可灌 4 KB → 实测 drop。

### 3.3 超时与首包
- **首次上电等第一个 credit 才发**（`win_used_base` 初值使窗口为 0），避免启动即溢出
- **5 ms 无 credit → `cr_timeout_seen` sticky**（只慢不丢；TB 观测用）
- credit 丢失（seq 跳号）只让 A 保守，不会多发

### 3.4 开环模式不受影响
`USE_CREDIT = 0` 时 `credit_go ≡ 1`、节拍走原 Bresenham —— `tb_a_sender`
单测在改动后仍 **ALL PASS**（297,989 字节逐字节一致，206 分片，5 帧）。

---

## 4. 本轮修掉的 5 个真 bug

| # | 症状 | 根因 | 修法 |
|---|---|---|---|
| 1 | `cr_room` 恒 16384（B 实际 456）→ 超发 drop=64 | 两相握手回执回了**翻转前**的值 → RX 永远等不到确认 → 只采样一次 | `room_ack <= toggle_s1` |
| 2 | credit 停发、A 超时冻结（`cr_pkts` 冻 38、`to=1`） | credit TX 的 `tx_en_pulse` 丢在厂商核 64 拍包间隔（**与 P6 数据通路同一个坑**）→ `cr_busy` 永不清零 | 加 `cr_done_pend`/`cr_gap` 等 70 拍 |
| 3 | 两次上报之间超发 | credit 模式取消了节拍器 → A 线速灌 | 加 `CR_PACE_DIV=10`（12.5 MB/s） |
| 4 | 死窗一来就溢出 | 上报周期 2 ms 太慢（A 两次上报间可灌 14 KB ≈ 16 KB 容量） | 32 µs + 低水位 2 µs；RX 快照 512→64 拍 |
| 5 | 关键点 `drop=1` | `desc_occ` 未接（我的替换静默失败）→ `desc_room = X`；接上后仍有 drop=1 | 接 `.wr_occ(desc_occ)`；credit 改 `min(字节, 描述符×1472)`；`cr_update` 时在途计入 1 个分片（不清零） |

---

## 5. 实测结果（仿真内环回）

### 5.1 关键点（上一版必丢 1 包的位置）
| 版本 | t=1.5M | t=2.25M | 结果 |
|---|---|---|---|
| `cr_update` 清零在途 | room=1437 冻结 | **drop=1** | ✗ |
| 在途计入 1 个分片（本轮） | room=2909，A 停发 | **drop=0**，`ok=118` | ✓ |

全程 `drop=0`、`cr_magic_errs=0`、`cr_len_errs=0`、`cr_seq_gaps=0`（credit 无一丢失）、
`cr_timeout=0`（从未 5 ms 无 credit）。

### 5.1b 全量跑分（判据逐项）
```
E2ETX done slen=297989 eth_ok=205 eth_drop=0 eth_bytes=286743 a_pkt=205 a_frm=5 t=4920758
GATE dec_frames=5 OK frames_done=5 OK bands=900 OK golden=0 OK scan=0 OK xz=0 OK
     mem=115200/921600 OK igold=0 OK cperr=0 OK cpdeliv=166212 OK hdrerr=0 OK
     axerr=0 OK axlines=2527 OK mutex=0 OK dstall=6950 OK
GATE-WR1 eq_errs=0 OK
GATE-ETH ok=206(want 206=A.pkt) OK drop=0 OK bytes=297989(want 297989) OK
=== TB-SUMMARY: ALL PASS ===
CNT: frames=5 bands=900 scan_errs=0 ax_errs=0 stall2=2,094,718/9,264,107 (22%)
```
（`eth_bytes=286,743` 是**已交付给消费者**的字节，剩余 11,246 B 在 B 的 16 KB FIFO 里
未消费；GATE 在排空后判 `bytes=297,989` ✓）

### 5.1c 速率对比（同一测试流、同一 B 配置）
| 方案 | 流跑完 | 平均速率 | drop | stall2 |
|---|---|---|---|---|
| 开环 KEY 2.0 MB/s（P7-a） | 16.49M clk100（165 ms） | 1.81 MB/s | 0 | 2% |
| **credit（P7-b）** | **4.92M clk100（49.2 ms）** | **6.06 MB/s** | **0** | **22%** |
| 文件馈送基线（bboard_key，无网络） | — | ~3.95 MB/s 需求 | — | 36% |

**3.35 倍提速且零丢包**；6.06 MB/s ≥ 源码率 3.532 MB/s（60fps）→ **实时达成**，
已达 B 实测能力的 89%（6.81 MB/s）。`stall2` 2%→22% 说明限速方已回到 B 侧
（离文件馈送基线 36% 还差，因为 credit 周期仍带来少量等待）。

### 5.2 A 严格跟随 B（目标状态的直接证据）
| t (clk100) | B 的 room | A 是否发 | 说明 |
|---|---|---|---|
| 1.25M | 16,237 | 发 | B 空，A 全速（~10 MB/s 相位）|
| 1.50M | 2,909 | **停**（`a_laun=0`）| B 进入死窗，A 立刻让路 |
| 2.25M | 1,835 | 少量 | B 缓慢排水，A 跟着小步走 |
| 3.75M | 2,826 | 停 | 同上 |

**这就是 credit 的目的**：不再是"猜一个安全速率"，而是 B 有多少余量 A 就发多少。

### 5.3 credit 通道自身开销
| 项 | 值 |
|---|---|
| payload / 整帧 | 24 B / 66 B |
| 常规包率 | 1 / 32 µs = 31.25 kpps |
| 常态带宽 | 2.06 MB/s = **GMII 线速 1.6%** |
| 低水位带宽 | 33 MB/s（线速 26%，仅死窗期间，此时 A 已停发） |
| LUT | 设计目标 <300（待 TD 综合确认） |
| BRAM | **0**（LUT-only，不占剩余的 2 块 bram32k） |

---

## 6. 与开环方案对比

| | 开环（P7-a） | credit（P7-b） |
|---|---|---|
| 速率决定 | 人猜的常数（KEY 2.0 MB/s） | B 的实时余量 |
| 丢包 | 需要余量留足（2.9× 才安全） | 结构性为 0（A 不超发） |
| 速率上限 | 受最坏死窗约束（~1.8 MB/s 平均） | 跟随 B 的瞬时能力（实测相位可达 ~10 MB/s） |
| 回传依赖 | 无 | 需要 B 的 TX 通路（引脚已确认齐全，**板级未做**） |
| 失效模式 | 死窗变长 → 丢包 | credit 丢 → 变慢（安全方向） |

---

## 7. 未完成（下次接手）

1. ~~全量 `p7_credit` 跑分~~ ✅ ALL PASS（见 §5.1b）
2. ~~7 个既有入口回归~~（本轮已跑，见 §8）
3. ~~TD route~~（本轮已跑，见 §8）
4. **`+CR_CAP=N` 窄带用例**：把上报的 room 压到 N，验证 A 正确降速而不是丢包
   （TB 已支持，未跑）
5. **板级集成（完全未做）**：
   - 新增 125 MHz TX PLL（EG4S20 共 4 个，B 现用 2 个，余 2 个）
   - `gmii_to_rgmii` TX 通路（含 ODDR）
   - 6 个 RGMII TX 引脚约束（`E15`/`F16`/`E16`/`F14`/`F13`/`D16`，LVCMOS33 /
     DRIVESTRENGTH=8 / PULLTYPE=NONE）
   - SDC：新 125 MHz 域与 sdram/pixel 域异步，`set_false_path` 只用于真跨域
   - **A 侧 credit RX 的跨域 CDC**：仿真内环回同域，板上 RX/TX 域不同源，
     需在 `yx_a_credit_rx` 输出口加两级同步 + 拍对齐

---

## 8. 回归与综合（本轮实测）

### 8.1 七个既有入口（`yx_b_eth_rx` 新增 `desc_room` 后必须全 PASS）
| 入口 | 结果 |
|---|---|
| `eth_rx` | PASS（`cmp_errs=0`、`out_bytes=295941` 精确匹配） |
| `eth_stress` | PASS（压力换判据：过载发生 + 设计仍推进） |
| `bboard_sys_eth` | PASS（`GATE-ETH ok=292/292`、`drop=0`） |
| `bboard_key` | PASS（`stall2=36%`，与 P7-a 基线逐项一致） |
| `bboard_sys` | PASS |
| `sdctrl_sanity` | PASS |
| `p6_e2e` | **PASS**（`GATE-ETH ok=206/206`、`drop=0`、`bytes=297989`；开环 USE_CREDIT=0 路径不受影响，与 P7-a 逐项一致） |

### 8.2 TD route（`out/p5td/p5_pr2.tcl`，双 bit 预检无 bit）
| 指标 | P7-a | P7-b |
|---|---|---|
| SWNS | +0.199 ns | **+0.068 ns**（仍为正 ✓，但薄了 131 ps） |
| STNS | 0.000 | 0.000 ✓ |
| `bram32k` | 14/16 | **14/16** ✓（credit 模块 LUT-only） |
| `#lut` | 4,320 | 4,314 ✓ |
| `u_ethrx` LUT | 581 | 545（反而降） |
| 违例 | 仅已知 RGMII hold（10 端点） | 同（`b_eth_virtual_125m → b_eth_rxc_125m`） |

★ **SWNS 从 +0.199 降到 +0.068**：唯一新增逻辑是 `desc_room` 的
`16 − desc_occ` 减法（`desc_occ = wbin − rbin_w_q`，125M 写域）。该输出在 B 顶层
未使用（悬空），但 TD 仍实现了减法器。131 ps 的差异也可能含 P&R 种子/布线噪声
（同一脚本两轮之间 SWNS 本就有 ±100 ps 量级波动）。**判据"SWNS 仍为正"满足**，
但余量已薄，若要更安全的余量，可把 `desc_room` 改为寄存器输出（多 1 拍延迟，
credit 周期 32 µs，完全可接受）。

★ **TD 源单不含 credit 模块**（`grep -c credit p5_pr2.tcl` = 0）：`yx_b_credit_tx` /
`yx_a_credit_rx` 尚未接入 B 顶层，因此**本轮 TD 不覆盖 125 MHz TX 域**。
按任务护栏第 3 条，新 TX 通路须用 `-DCREDIT_TX` 门控、缺省构建不例化——
这正是"板级集成未做"的状态，需在下一轮连同 PLL/引脚/SDC 一起完成。
