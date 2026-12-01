# P7-b — A→B credit 回传通道（把"猜安全速率"换成"按 B 的余量发"）

日期：2026-11-28/29 / 基线：`fcb9ba1`（P7-a 闭合）
状态：**`p7_credit` 全量 ALL PASS（drop=0 / frames=5 / ax=0 / scan=0），速率 6.06 MB/s
为开环档的 3.35 倍并超过源码率。P7-b 补强已完成：`+CR_CAP` 七档扫描、`+CR_LOSS` /
`+CR_SILENT` 注入、**DEGRADED 降级兜底**（credit 永久失效仍能播完 5 帧、零丢包）、
七入口回归全 PASS。**板级集成未做**（PLL/引脚/SDC/CDC，见 §7）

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

### 2.4b 丢包 / 静默下 A 侧的行为（补强新增）

TB 在 credit 的 GMII 环回线上注入（`+CR_LOSS` / `+CR_SILENT`，见 §5.5），
与真实链路丢包等价（`rxdv` 拉低 = 这个包根本没到 A）：

| 注入 | A 的响应 | 方向 |
|---|---|---|
| `+CR_LOSS=K`（每发 K 包丢 1 个） | 只损失**一次上报**：下一次上报（常规 32 µs、低水位 2 µs）就把窗口基座重新校准 | **保守（少发）** |
| `+CR_SILENT=us`（短暂停上报） | 用最后一份 room 发到 `win_over` 后停；恢复后第一份 credit 立即续发。`cr_idle_cnt` 增长但 < 10 ms → 模式仍 CREDIT | 保守，不丢包 |
| `+CR_SILENT=0`（永久停止） | 发完窗口余量 → 停 → **10 ms 后进 DEGRADED**，以 ≤2.0 MB/s 开环继续播（§3.5）。`cr_timeout_seen=1`、`cr_mode=1` | 降级但不冻结 |

**为什么丢包只会让 A 少发、不会多发**：窗口记账是
`基座 + 已发射 + 待发 ≤ CREDIT_WIN`，其中基座只在 `cr_update` 时刷新。
丢掉一份 credit 等于基座**停留在更旧（更大）的占用值**上，而 `launched_cnt` 仍在累加
→ `win_over` 更早成立 → 门控提前关闭。**缺少新 credit 时，A 没有任何路径把基座改小。**
`yx_a_credit_rx` 的 `cr_seq_gaps` 会记下跳号，可观测。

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

## 3. A 侧发送：credit 驱动 + 降速 + 超时 + DEGRADED 兜底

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

### 3.5 DEGRADED 降级兜底（P7-b 补强新增）

**为什么需要**：credit 通道是全新硬件（新 125 MHz TX PLL、6 个 RGMII TX 引脚、
新 CDC）。板上最可能的故障模式就是"这条通道根本不工作"——没有兜底时 credit
永不回来 → A 停在等待态 → 画面冻结，整个视频功能**归零**而不是降级。

**状态机**（`yx_a_vq_sender.v`，`USE_CREDIT=1`）：

| 状态 | `cr_mode` | 进入条件 | 退出条件 | `credit_go` | 节拍 |
|---|---|---|---|---|---|
| `MODE_WAIT` | 2 | 复位 | 收到第一个合法 credit | **0**（不发） | CR_PACE_DIV |
| `MODE_CREDIT` | 0 | 收到合法 credit / 从 DEGRADED 回 | 10 ms 无 credit | `!win_over` | CR_PACE_DIV（12.5 MB/s 上限） |
| `MODE_DEGRADED` | 1 | `cr_idle_cnt ≥ CR_TMO_CYC` | 收到合法 credit | **1**（不看窗口） | Bresenham（≤2.0 MB/s） |

参数（都不写死）：

| 参数 | 默认 | 依据 |
|---|---|---|
| `CR_TMO_MS` | 10 | credit 常规上报 32 µs、低水位 2 µs → 10 ms = 312 个上报周期；正常链路不可能连丢 312 包。而 10 ms 的冻结在上板观感上已明显，再长就失去意义 |
| `DEGRADED_KBPS` | 2000（2.0 MB/s） | P7-a 在 **16 KB FIFO** 下实测 `drop=0` 的交付档（KEY 7.2M clk125 窗、平均 1.81 MB/s）——不依赖 credit 的唯一有实测背书的速率 |

**降级速率的实现**：不另设分频器，直接回到 P7-a 的"按帧类型 Bresenham"，
并对 `period` 施加峰值上限
`period ≥ win_total × DEG_DIV`，`DEG_DIV = ceil(125000 / DEGRADED_KBPS) = 63` 拍/字节
（= 1.984 MB/s；向上取整 → **宁可比目标慢，不可超发**）。
因此 DEGRADED ≈ P7-a 曲线（KEY 2.0 / DELTA 0.64 / PRO 2.0），唯一被压低的是序幕
（原 4.1 → 2.0，方向更安全）。

**几个实现要点**：
- 进入 DEGRADED **不重置**窗口记账（DEGRADED 不看窗口）；回到 CREDIT 时由
  `cr_update` 用新 room 重算基座、`launched_cnt` 置 1472（在途 1 片），自校准。
- DEGRADED 期间已发出未到达 B 的分片 ≤ 1 片（2 MB/s 下喂完一片 1472 B 要
  92,736 拍，而一片在线上只有 ~1.5k 拍），所以"在途 1 片"的假设在两边都成立。
- `cr_timeout_seen` 改为 **sticky（进过降级就置 1，供告警）**；模式本身可来回切。
- `USE_CREDIT=0` 的开环构建里 `cr_mode` 恒读 0，该引脚只在 `USE_CREDIT=1` 有意义。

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

### 5.4 `+CR_CAP=N` 窄带扫描（补强 §2.1）

`+CR_CAP=N` 在 TB 侧把 B 上报的 room 钳到 N（`cr_room_eff = min(real, N)`），
同一 vvp、同一码流，只变 N：

| N | `a_base` 稳态 | 平均 MB/s | `drop` | `ok` | `mode` | 结论 |
|---|---|---|---|---|---|---|
| 0 | 8192 | **0** | 0 | 0 | 0 | A 完全停发；credit 仍在到（`cr_pkts=5126`、`to=0`）→ 不死锁 |
| 1472 | 6720 | **0** | 0 | 0 | 0 | `6720+1472+1472=9664 > 8192`，放不出一片 |
| 2944 | 5248 | **6.06** | 0 | 205 | 0 | `5248+1472+1472 = 8192` 恰好放行 → 满速 |
| 6144 | 2048 | **6.06** | 0 | 205 | 0 | 同下（窗口已非瓶颈） |
| 8192 | 0 | **6.06** | 0 | 205 | 0 | 同上 |
| 16384（=不钳位） | 0 | **6.06** | 0 | 205 | 0 | 基线 |
| 0 → 3 ms 解除（`+CR_CAP_REL`） | — | **5.75** | 0 | 205 | 0 | 解除后跑完整条流：**停发不是死锁** |

判据逐条核对：

- **`drop=0` 全档成立**（0/1472 档因为没有发包，天然为 0）。
- **平均速率单调不减**：0 → 0 → 6.06 → 6.06 → 6.06 → 6.06。台阶落在 N=2944 = **2×FRAG_LEN**。
- **N=0 完全停发但不死锁**：`cr_pkts` 每 2.5 ms 仍 +≈1300、`mode` 恒 0、`to=0`；
  注意 A 的 frag FIFO 里暂存了 2048 B（`sp=2048`）但**一片都没上链路**
  （B 侧 `ok=0 / bytes=0 / room=16384`）→ **不多发一片**。3 ms 后解除钳位即恢复并跑完全流。
- **A 确实按钳位后的 room 记账**：`a_base` 稳态逐档等于 `8192 − N`
  （0→8192、1472→6720、2944→5248、6144→2048、8192→0），与 §3.1 的公式完全吻合。

**为什么门槛是 2944**：
`(8192 − room) + launched(1472) + pend(1472) ≤ 8192` ⇒ `room ≥ 2 × FRAG_LEN = 2944`。
其中 `launched=1472` 是"已发出、尚未到达 B"的在途分片（§3.1 修 `drop=1` 时引入的保守项），
`pend=1472` 是本地待发的一片。**代价是：room 落在 1472~2943 时 A 宁可停发**，
不冒超发风险 —— 与"宁可比目标慢，不可超发"一致。

**为什么 N≥2944 时速率完全一样**：瓶颈是 B 的消费者（实测能力 6.81 MB/s），不是窗口。
三档的 `E2ETX t` **逐位相同（4,920,758）**，说明窗口一旦 ≥2944，A 就能持续拉满 B 的能力；
再放宽窗口不会更快。

### 5.5 credit 丢包 / 静默注入（补强 §2.2）

注入点在 TB 的 credit GMII 环回线上（把 `rxdv` 拉低 → 包根本没到 A），**不改任何
credit RTL**，与真实链路丢包等价。同一 vvp、同一码流：

| 用例 | 注入 | `E2ETX t` | 平均 MB/s | `drop` | `gaps` | `to` | `mode` | 整轮 |
|---|---|---|---|---|---|---|---|---|
| 基线 | — | 4,920,758 | 6.06 | 0 | 0 | 0 | 0 | ALL PASS |
| `+CR_LOSS=10` | 每 10 包丢 1 | **4,920,758** | **6.06** | 0 | **1407 = 14077/10** | 0 | 0 | ALL PASS |
| `+CR_SILENT=200` | 1 ms 起静默 200 µs | **4,920,758** | **6.06** | 0 | 1 | 0 | 0 | ALL PASS |
| `+CR_SILENT=20000` | 1 ms 起静默 20 ms | 6,708,406 | 4.44 | 0 | 1 | **1** | **0→1→0** | ALL PASS |
| `+CR_SILENT=0` | 1 ms 起永久静默 | 17,654,965 | 1.69 | 0 | 0 | **1** | **1** | ALL PASS |

**① 丢包自愈 ≤ 一个上报周期（32 µs，低水位 2 µs）**
`+CR_LOSS=10` 的 `E2ETX t` 与基线**逐位相同**（4,920,758）——单次 credit 丢失被下一次
上报完全吸收，吞吐不受影响。`gaps=1407` 精确等于 `tx_sent/10`，`mag=0 / len=0`
（没有畸形包）。`to` 全程 0，连 10 ms 的门槛都没碰到。

**② A 的估计只会偏保守（少发）**
窗口基座（`win_used_base`）只在 `cr_update` 刷新。丢包 → 基座停留在更旧（更大）的占用值，
而 `launched_cnt` 继续累加 → `win_over` 更早成立。**没有任何路径能让它多发**，
实测 `drop=0`、速率不升。

**③ 短静默 200 µs：无感**
A 用最后一份 room 发到窗口余量耗尽（`a_laun` 冻结）后停；200 µs 后上报恢复即续发。
`cr_idle_cnt` 峰值远低于 10 ms → `to=0`、`mode` 恒 0，`E2ETX t` 与基线相同
（这点停顿被 8 KB 窗口吸收掉了）。

**④ 永久静默：10 ms 后降级，5 帧播完不冻结**
`mode` 在 ~11 ms 由 0→1、`to` 置 1（sticky），随后以开环 ≤2.0 MB/s 继续播。
`dec_frames=5 / bands=900 / golden=0 / drop=0 / bytes=297989`，总时长 **176.5 ms**
= P7-a 开环 164.9 ms + **11.6 ms** 净增量。★ 这 11.6 ms 不是"10 ms 超时 + 8.4 ms
序幕限速"的简单相加：静默从 1 ms 开始时就落在序幕窗内，10 ms 的超时等待与
"序幕被限速到 2.0 MB/s（原 4.1）"这段**在时间上重叠**，重叠部分只算一次。
★ **没有兜底时这里就是"画面冻结"**；现在是"慢但完整"。

**⑤ 降级 → 恢复（20 ms 静默，一轮内看全生命周期）**

| t (clk100) | `cr_pkts` | `to` | `mode` | `a_laun` | 说明 |
|---|---|---|---|---|---|
| 0.25M–1.0M | 35（冻结） | 0 | 0 | 7360（冻结） | 静默期，A 用完窗口余量 |
| 1.25M | 35 | **1** | **1** | 11776 | 超时 → DEGRADED（开环继续发） |
| 1.5M–2.0M | 35 | 1 | 1 | 17664→26900 | 降级期间持续发送（不冻结） |
| 2.25M | 98 | 1 | **0** | 2944 | credit 恢复 → 立即回 CREDIT |

★ **`+CR_SILENT=300`（300 µs）不能用来验证"降级→恢复"**：300 µs < `CR_TMO_MS`=10 ms，
根本进不了 DEGRADED（实测 `to=0`、`mode` 恒 0）。要验证恢复必须让静默 ≥ `CR_TMO_MS`，
本轮用 20 ms。

★ **WD 口径**：渲染尾段固定要"`E2ETX` 之后 ~4.3M 拍"。`+CR_SILENT=20000` 的流在 6.71M 结束，
WD=10M 会在收尾段被掐断（`frames_done=4 / bands=721`，假 FAIL；credit 判据
`dec_frames=5 / drop=0 / bytes=297989` 仍然全 OK），改 12M 后 ALL PASS。
⇒ 通用规则：**WD ≥ `E2ETX` + 4.5M 拍**（标准流取 10M；流结束得晚的档按此加）。

---

## 6. 与开环方案对比

| | 开环（P7-a） | credit（P7-b） |
|---|---|---|
| 速率决定 | 人猜的常数（KEY 2.0 MB/s） | B 的实时余量 |
| 丢包 | 需要余量留足（2.9× 才安全） | 结构性为 0（A 不超发） |
| 速率上限 | 受最坏死窗约束（~1.8 MB/s 平均） | 跟随 B 的瞬时能力（实测相位可达 ~10 MB/s） |
| 回传依赖 | 无 | 需要 B 的 TX 通路（引脚已确认齐全，**板级未做**） |
| 失效模式 | 死窗变长 → 丢包 | ①credit 丢 → 变慢（安全方向）②credit 全失 → 10 ms 后 DEGRADED，退化为 1.69 MB/s 但**播完不冻结**（§3.5、§5.5④） |

---

## 7. 未完成（下次接手）

1. ~~全量 `p7_credit` 跑分~~ ✅ ALL PASS（见 §5.1b）
2. ~~7 个既有入口回归~~ ✅（见 §8.1）
3. ~~TD route~~ ✅（见 §8.2）
4. ~~`+CR_CAP=N` 窄带用例~~ ✅ 七档跑完（见 §5.4）
5. ~~`+CR_LOSS` / `+CR_SILENT` 注入用例 + DEGRADED 兜底~~ ✅（见 §5.5、§3.5）
6. ~~**板级集成**~~ ✅ **P7-c 已完成**（2026-12-01）：
   - 125 MHz TX PLL（`al_ip/pll_eth_tx_125m`，VCO 1000M / DIV 8）
   - `gmii_to_rgmii` TX 通路（`ODDR_0` × 3），顶层 `CREDIT_TX` 门控
   - 6 个 RGMII TX 引脚约束（`E15`/`F16`/`E16`/`F14`/`F13`/`D16`）
   - SDC 第 8 时钟域 + 4 条异步组（USR-8225=0）
   - A 侧 `yx_a_credit_cdc`（两相握手，seq 旧包丢弃）
   - TD：SWNS **+0.228 ns**、`bram32k` 14/16、`#IO` 19→**25**、新域零违例
   详见 [YX_BBOARD_P7C_BOARD_20261201.md](YX_BBOARD_P7C_BOARD_20261201.md)。
   残留（不影响仿真链路）：RGMII TX 输出延时约束（缺 PHY TX 侧 tsetup/thold）、
   上板实测（本轮按纪律不烧录/不生成 bit）。

---

## 8. 回归与综合（本轮实测）

### 8.1 七个既有入口（P7-b 补强后复跑，2026-12-01）

`VERDICT` 原文（`tools/sim/run_sim.ps1`）：

```
VERDICT: sdctrl_sanity PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: eth_rx        PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: bboard_key    PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: bboard_sys    PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: bboard_sys_eth PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: eth_stress    PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
VERDICT: p6_e2e        PASS exit=0 summary="=== TB-SUMMARY: ALL PASS ==="
```

**p6_e2e 是开环对照组，逐项与 P7-a 基线一致**——这是"DEGRADED 状态机没有误伤开环路径"
的直接证据：

| 项 | P7-a 基线 | 本轮（含 DEGRADED） |
|---|---|---|
| `E2ETX t` | 16.49M | **16,494,722** |
| `GATE-ETH` | ok=206 drop=0 bytes=297989 | 同 |
| `stall2` | 2% | **2%**（354,253/17,701,381） |
| `ax_beats` | — | 5,078,551（逐项 OK） |

#### 8.1b ifdef 门控（本轮修掉一个真问题）

TB 是七个入口共用的，新注入逻辑必须完全被 `ifdef P7_CREDIT` 包住。审计（带嵌套栈追踪，
逐个符号查声明+语句）发现 **1 处外露**：`E2ETX-STALL` 转储里引用了 `a_cr_mode`，
而该块只在 `P6_E2E` 内 —— 也就是 **`p6_e2e` 入口当时会编译失败**（引用未声明信号）。
修法：credit 专属字段用 `ifdef P7_CREDIT` 分支，`HB`/`STALLDUMP` 探针再嵌一层 `P6_E2E`。

复验：
- 预处理（`iverilog -E`，不带 `P7_CREDIT`）：`CR_CAP/CR_LOSS/CR_SILENT/cr_pkt_seen/
  cr_block/cr_drop_pkt/cr_txen_d/cr_cap_on/cr_cap_active/cr_room_eff/a_cr_mode/
  cr_in_silence` **命中 0 处**；带 `P7_CREDIT` 命中 35 处。
- 双向编译：`p6_e2e`（无 P7_CREDIT）与 `p7_credit`（带）均 `COMPILE-OK`。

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

---

## 9. 两个"假失败"（避免重复排查）

### 9.1 `+WD=6000000` 会掐断渲染收尾段

现象：`dec_frames=4 / frames_done=3 / bands=541`、`GATE-ETH bytes=286759 < 297989`
→ `TB-SUMMARY FAIL`，但同一轮 `E2ETX ok=205 drop=0 a_pkt=205 a_frm=5`（流是好的）。

根因：p7_credit 的**流**在 4.92M 拍跑完，但 GATE 还要求
`frames_done=5 && bands_scanned>=900 && ax_lines>=720`；实测整轮 **9,264,107 拍**
（`r_probe2` 的 `CNT` 总数，即流结束后还有约 4.3M 拍的渲染/扫描收尾）。
WD=6M 在收尾段把仿真掐断。

结论：**全量档 WD ≥ `E2ETX` + 4.5M 拍**。标准码流的 `E2ETX` 在 4.92M → 取 **10M**
（`tools/sim/sweep_cap.sh` 已固化）；流结束得更晚的档（如 `+CR_SILENT=20000` 的 6.71M）
要按此加成 12M，否则会得到 `frames_done=4 / bands=721` 的假 FAIL。
开环 `p6_e2e` 的流本身 16.5M 拍，WD=18M 一直是对的（整轮 17.7M）。

### 9.2 `r_hb.log` 没有 TB-SUMMARY

现象：日志停在 `POLL t=4750000`，vvp 仍在跑、CPU 100%，看起来像死锁。

根因：同配置又起了更快的探针运行，`r_hb` 的进程被后续运行终止；日志没有 summary
不是设计失败。**教训**：仿真在渲染尾段会明显变慢（同一 250k 拍的墙钟时间可差数倍），
"几分钟不出 POLL"不等于死锁。判死锁的正确姿势：

| 现象 | 结论 |
|---|---|
| `$time` 不推进 + CPU 100% + 内存不涨 | 真零延时死循环 |
| `$time` 推进但 `cyc` 不变 | clk100 域问题（`STALLDUMP` 里有 `clk100X` 标志） |
| `$time`/`cyc` 都推进、只是 POLL 稀疏 | 只是慢（渲染/解码重相位），继续等 |

本轮的 `STALLDUMP`（源停滞 1.2 ms 即转储 A 全部内部状态）与 `HB`（gmii_clk 域心跳）
就是为这条教训加的，留在 TB 里（`ifdef P7_CREDIT`+`P6_E2E` 内，不影响其他入口）。
