# 任务书 R9：R8 收口 + A 板 credit RX 路径（先布局、后逻辑）

- 文档编号：TASK_P8_R9
- 签发日期：2026-12-20
- 基线：`D:\yingxu-repo`，`main` = **`a35491d`**（R8 已提交，**ahead 2 未推**）
- 工作区现状：`M docs/YX_ABOARD_P7G3T_20261216.md`、`M tools/sim/run_sim.ps1`（未提交）
- 资源上限：沿用 R8 放宽后的 LUT ≤ 14,500 / REG ≤ 9,000 / BRAM9K ≤ 40 / **BRAM32K 仍 4/16**
- 本轮不做：bitgen、烧录、下载、1080p、FAT32、30×2 长跑

---

## 0. 起点：R8 成功了一半，但有三个未收口的缺口

### 0.1 R8 确实做成的

| 项 | 结果 |
|---|---|
| 125M TX 域 SWNS | **+0.117 → +0.351**（改善 0.234 ns） |
| `u_prefetch` 是否真实存在 | ✅ route 后为 `mem_syn_133.c[0]`（LUTRAM，非 BRAM） |
| `a_loop` 四条 GATE | **逐字节同基线**（`ok=324 drop=0 bytes=469,164`） |
| 两个假 TB | ✅ 修好，且在**未改 RTL** 的基线上验证 |
| LUT | 12,578 → **12,855（+277）** |
| 73.3M 域 | +0.507 → **+0.811** |

### 0.2 三个未收口的缺口（本轮必须先处理）

**缺口 1：credit `cap0` 档 FAIL，且文档没有记录**

实际跑的六档（`out/sim/r8_credit_20261218_124817/chain.log`）：

| 档 | 结果 |
|---|---|
| default | **ABORT**（1 秒退出，`-ExtraArgs` 未生效时的编译问题） |
| **cap0** | **FAIL（两次）** |
| cap4096 / cap8192 / loss7 / silent20 | PASS |

`cap0` 的失败现场（`p7_credit_20261218_133715_sim.log`）：

```
GATE-ETH ok=0(want 0=A.pkt: OK) drop=0(want 0: OK) bytes=0(want 297989:BAD) a_bytes=2048
GATE dec_frames=0(want 5:BAD) ... cpdeliv=0(want 166212:BAD)
VERDICT: p7_credit FAIL
```

`POLLCR` 显示 B 侧 credit 一直在发（`tx_sent` 涨到 15126、`cr_room=0`），
但 A 侧 `a_bytes` 只有 **2048**、`a_laun=1472` 后不动。

**必须先判定这是 R8 引入的回归，还是历史遗留。** 方法见 §1.1。

**缺口 2：§10.5 是空的**

文档 `§10.5 长回归` 只有一行「（credit 六档 / `p6_e2e` / 音频 F-5 的结果见下）」，
下面什么都没有。需要按实测补全（含 `cap0` 的 FAIL）。

**缺口 3：`p6_e2e` 的 t 值与任务书要求不符**

| 判据 | 任务书 R8-F | 实测 |
|---|---|---|
| `E2ETX t=` | **16494722** | **16494210**（差 512） |

TB 自己判 `VERDICT: PASS`（它的判据是 GATE 行），但任务书要求「逐位命中」。
512 拍差异需要解释：是预取缓冲改变了 SD→sender 的流水深度，还是 TB 判据本身
不含该字段。**不得直接宣称 R8-F 通过。**

---

## 1. 任务 A（必做，先做）：R8 收口

### 1.1 `cap0` 归因（第一步，不许跳）

在 **R8 改动之前**的 commit 上用**完全相同的参数**跑一次：

```bash
cd /d/yingxu-repo
git stash                                    # 先存未提交的 docs/run_sim.ps1
git checkout 1098b33                         # R8 之前的基线
# 用 r8_credit_chain.sh 里 cap0 那档的同一组参数
powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 \
    -Entry p7_credit -ExtraArgs "+CR_CAP=0" "+CR_CAP_REL=3000"
```

判据：

| 情况 | 结论 | 处理 |
|---|---|---|
| 基线也 `a_bytes≈2048` FAIL | **历史遗留**，非 R8 引入 | 记录为已知问题，R8 不背锅，但要在 §10.5 写明 |
| 基线 PASS，R8 FAIL | **R8 引入的回归** | 立即回退 `a35491d`，重新设计预取缓冲 |
| 两者都 PASS（环境差异） | 需查明参数/环境差异 | 用同一脚本、同一日志目录重跑两遍 |

**同时要查清一件事**：`r8_credit_chain.sh` 里 `cap0` 用了
`"+CR_CAP=0" "+CR_CAP_REL=3000"`，而任务书 R8-E 只写了 `+CR_CAP=0`。
`CR_CAP_REL` 是 YX2 自己加的参数——**要说明它的语义、为什么加、是否是解除 cap 的必要条件**。
若 `p7_credit` TB 根本没有 `CR_CAP_REL` 这个 plusarg，那这个档的用法本身就有问题。

### 1.2 补全 §10.5

按实测填表，**包括 `cap0` 的 FAIL**，不要只写通过项。

| 项 | 要求 |
|---|---|
| 六档表 | 逐档列出 VERDICT + 关键数字（`drop`/`a_bytes`/`bytes`），含 default 的 ABORT 原因 |
| `p6_e2e` | `t=16494210` 与 `16494722` 的 512 差，给出解释 |
| 音频 F-1/F-5 | `errs=0`，若未跑要写明未跑 |

### 1.3 提交与推送

- 提交 `docs/YX_ABOARD_P7G3T_20261216.md`（含补全的 §10.5）
- 提交 `tools/sim/run_sim.ps1`（`-ExtraArgs` 是本轮 credit 六档的必要基建）
- 推送 `main`（当前 ahead 2，加这两笔后 ahead 3~4）

提交信息建议：
```
docs(r8): 补全 §10.5 长回归 + cap0 归因（<结论>）
fix(sim): run_sim.ps1 支持 -ExtraArgs（credit 六档需要切 plusarg）
```

---

## 2. 任务 B（主攻）：A 板 credit RX 路径

### 2.1 已定位的瓶颈

R8 后全局最差（`+0.106`）不在 125M TX，而在 `b_eth_rxc_125m` 域：

```
Path Group : b_eth_rxc_125m -> b_eth_rxc_125m
Begin      : u_vq/u_cr_rx/u_mac/mux21_syn_28.clk
End        : u_vq/u_cr_rx/u_mac/curr_state_reg[7]_syn_4.d[0]
Logic Level: 7 (LUT5×5 + ADDER×2)
Data Path  : 7.614 ns (cell 3.540 (46%) / net 4.074 (54%))
```

**关键特征：走线占 54%（4.074 ns），只有 7 级逻辑。**
这不是"组合锥太深"，而是**布局把这条路径拉远了**。

### 2.2 因此本轮优先做「零逻辑改动」的两件事

#### B-1（先做）：布局收敛

`u_cr_rx` 的 MAC 与其它 125M 域逻辑（sender / afifo / TX 核）在物理上被摆得很散。
先试**不动任何 RTL**的手段：

1. 给 `u_cr_rx` 加一个层次边界（若 TD 支持 `create_region` / `set_placement` 类命令，
   查本版 TD 的实际命令名，不要照抄其它工具语法）
2. 或用 `set_max_fanout` / 逻辑分组把 `u_mac` 的输入扇入收窄

**判据**：走线从 4.074 ns 降到 ≤ 3.4 ns，全局 SWNS ≥ +0.20。
若 TD 不支持这些命令，**如实记录并直接进 B-2**，不要耗时找偏方。

#### B-2（B-1 无效才做）：`curr_state` 的次态打拍

`src/eth_udp_rx_gmii.v` 里：

```verilog
reg  [8:0]  curr_state;
reg  [8:0]  next_state;
```

现状是 `curr_state` 的 D 端由 7 级组合直接算出。可以在中间插一级：

```verilog
reg [8:0] next_state_q;   // 次态中间寄存
```

**但这是共用核**，必须同时考虑：

| 使用者 | 影响 |
|---|---|
| A 板 `u_vq/u_cr_rx/u_mac` | 本轮目标 |
| B 板 `yx_b_eth_rx/u_ethrx` | 视频通路，**绝对不能坏** |
| B 板 `yx_b_ctrl_rx` | 暂停协议，**绝对不能坏** |

**加一级会改变状态机的拍数**，等于改变整个以太网接收的时序。虽然理论上只是
多一拍延迟，但会牵动 `rx_data_dly1/dly2`、`cnt_ip_header` 等一堆按拍计数的逻辑。

**因此 B-2 的准入条件（三条全满足才许动）**：

1. B-1 已做且记录为无效
2. 能证明"多一拍"不破坏 `rx_datav_dly1/dly2` 的对齐（必须在文档里给出分析，不是"应该没事"）
3. 想清楚替代方案：**能否只在 A 侧包一层**（例如在 `yx_a_credit_rx.v` 里对
   `curr_state` 相关的输入做寄存），而不动共用核

**优先第 3 条**。若能在 A 侧解决，就不许改 `eth_udp_rx_gmii.v`。

### 2.3 判据

| 判据 | 要求 |
|---|---|
| **R9-A** | A 全局 SWNS **≥ +0.20** |
| R9-B | `b_eth_rxc_125m` 域 SWNS **≥ +0.20** |
| R9-C | 125M TX 域**不劣化**（≥ +0.30，R8 是 +0.351） |
| R9-D | 73.3M 域 **≥ +0.70**（R8 是 +0.811） |
| R9-E | 全局 HWNS ≥ +0.02，0 违例 |
| R9-F | LUT ≤ 14,500；REG ≤ 9,000；BRAM32K 仍 4/16 |
| R9-G | 同网表两次 route，SWNS 逐位一致 |
| R9-H | `USR-8225=0`、`HDL-8007=0`、bitguard ×2 OK |

---

## 3. 任务 C：回归（动 credit RX 必须全跑）

| 判据 | 要求 |
|---|---|
| R9-I | **`a_loop` 三圈** GATE 逐字节同基线（`ok=324 drop=0 bytes=469,164`） |
| R9-J | **credit 六档**：默认（正常档）+ `cap4096` + `cap8192` + `loss7` + `silent20` 全 `drop=0`；`cap0` 按 §1.1 的归因结论处理 |
| R9-K | `p6_e2e` PASS，并说明 `t=` 值 |
| R9-L | **B 板 6 入口全 PASS**（`bboard_key`/`p6_e2e`/`bboard_sys`/`bboard_sys_eth`/`eth_stress`/`eth_rx`）——若动了共用核，这是必跑项 |
| R9-M | 音频 F-1/F-5 `errs=0` |

**R9-L 是动 `eth_udp_rx_gmii.v` 的前提**。没跑过 B 板 6 入口，不许宣称共用核安全。

---

## 4. 实施顺序

| 步 | 内容 | 通过条件 |
|---|---|---|
| 1 | `cap0` 在 `1098b33` 上的归因实验 | 给出「回归 / 遗留」结论 |
| 2 | 补全 §10.5 + 提交推送 | 文档与实测一致 |
| 3 | B-1 布局收敛（不动 RTL） | 走线 ≤ 3.4 ns 且全局 ≥ +0.20，否则进步 4 |
| 4 | （条件性）A 侧包一层 或 共用核打拍 | 见 §2.2 三条准入 |
| 5 | R9-I / R9-J / R9-K / R9-L / R9-M 回归 | 全 PASS |
| 6 | A TD route ×2 | R9-A ~ R9-H |

**步 1 未给出归因结论，不许进步 3**。R8 的 `cap0` FAIL 现在是个不明状态的洞。

---

## 5. 护栏

- **不改 B 板 RTL**（`yx_b_*`、`IO_b.adc`、`timing_b*.sdc`）
- 不改 `yx_b_afifo.v`
- 不改 `u_afifo` 的 `g_arr` 分支
- 不改 credit 协议格式、分片逻辑、DEGRADED 行为、暂停协议、端口号（5000/5001/5002/5003）
- **改 `eth_udp_rx_gmii.v` 必须满足 §2.2 三条准入 + 跑 B 板 6 入口**
- 不用 multicycle / false_path；不降接口速率；不新增时钟域
- 不 bitgen、不烧录、不下载
- 长仿真后台跑、60 秒轮询、日志名唯一
- 报告与日志只增不改
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 6. 停止条件

- `cap0` 归因判定为「R8 引入的回归」→ **立即回退 `a35491d`**，本轮转回设计方案
- B-1 走线降不到 3.4 ns 且 B-2 三条准入不满足 → 停止，如实记录「+0.106 是当前架构上限」
- 任何改动使 B 板 6 入口任一失败 → 立即回退
- `a_loop` 任何 GATE 项变化 → 立即回退
- LUT 超 14,500 → 停止

---

## 7. 本轮明确不做

| 项 | 原因 |
|---|---|
| 改 `eth_udp_rx_gmii.v` 的协议逻辑（状态编码、计数宽度） | 共用核，影响两板 |
| 把 credit RX 搬到 100M 域 | 新增时钟域，违反护栏 |
| 继续压 125M TX（已 +0.351） | 已达标，不是瓶颈 |
| B 板 RGMII RX hold | 仍 blocked，缺 RTL8211F-CG 手册 |
| HDMI 听感验证 | 需上板，被禁止 |
| 1080p / FAT32 / 30×2 | 各自独立线 |

---

## 附：当前可引用数字

```
R8（a35491d，main，ahead 2 未推）
  A: SWNS +0.106 / HWNS +0.027 / 0 违例；LUT 12,855（+277）；REG 6,951
     125M TX  +0.351（u_sender/win_sent[7] → win_sent[23]，7.369 ns）
     73.3M    +0.811
     全局最差 b_eth_rxc_125m：u_cr_rx/u_mac/mux21 → curr_state[7].d[0]
              7 级（LUT5×5+ADDER×2），7.614 ns（cell 3.540 / net 4.074）
     BRAM9K 27 / BRAM32K 4/16 / DSP 3 / IO 124
  B: SWNS +0.283 / HWNS −2.564（hold blocked 未恶化）；LUT 5,486
  功能: tb_a_link rn=297989 npkt=206 tx_frame=5 errs=0
        a_loop GATE 逐字节同基线
        p6_e2e PASS 但 t=16494210（任务书要求 16494722，差 512）

R8 遗留（本轮先处理）
  credit cap0: FAIL，a_bytes=2048（期望 297989），两次均 FAIL
  default 档: ABORT（1 秒退，-ExtraArgs 未生效的编译问题）
  §10.5: 空的
  docs + run_sim.ps1: 未提交
```