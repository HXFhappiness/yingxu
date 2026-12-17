# 任务书 R6：P8 合并 + A 板 125M TX 余量回收

- 文档编号：TASK_P8_R6
- 签发日期：2026-12-17
- 基线：分支 `p8-hdmi-audio`，HEAD **`9484c79`**（含时序数字更正）
- `main` 停在 `9c4f428`，P8 分支领先 **11 个提交**，尚未合并
- 本轮不做：bitgen、烧录、下载、1080p、FAT32、30×2 长跑

---

## 0. 起点：两个必须一起处理的事实

### 0.1 P8 功能全绿，但分支没合

14 条判据全 PASS（F-1~F-6、C-1~C-4、T-1~T-4），`main` 却还在 `9c4f428`。
分支不合并，音频改动就是悬空的。

### 0.2 A 板余量被音频改动吃掉大半

| 项 | P7-g3T（`9c4f428`） | P8（`9484c79`） | 变化 |
|---|---|---|---|
| LUT | 12,482 | **13,000** | +518 |
| 全局 SWNS | +0.000 | **+0.103** | −0.103（仍正） |
| 全局 HWNS | +0.000 | **+0.022** | — |
| 全局最差域 | 73.3M | **125M TX（clk2）** | **转移** |
| 73.3M 域最差 | +0.686 | +0.610 | 略降 |

**新的全局瓶颈（已定位到行）**：

```
Path Group : u_vq/u_pll/pll_inst.clkc[0] -> ...clkc[0]     （125M TX）
Slack      : +0.103 ns        ← 全局最差 setup
Begin      : u_vq/u_sender/win_sent_reg[1]
End        : u_vq/u_sender/nf_left_reg[4].ce
Delay      : 7.617 ns（cell 3.897 / net 3.720）
Logic      : 6 级（ADDER×4、LUT4×2）
```

这是 **credit 记账的算术链**（`win_sent` / `nf_left`），不是音频核本身。
但它是 A 板现在唯一低于 0.2 ns 的位置，任何一次布局扰动都可能把它推负。

---

## 1. 任务 A：合并 P8 到 main

### 1.1 做法

```bash
cd /d/yingxu-repo
git checkout main
git merge --ff-only p8-hdmi-audio      # 必须 ff-only，不做 merge commit
git push origin main
```

### 1.2 合并前必须复核（不重跑，只核对已有日志）

| 项 | 核对方式 |
|---|---|
| F-5 端到端 | 日志里 `nsmp=1008 pkts=63 got=1008 errs=0` |
| F-6 ACR | `cts=73344 n=6144`，误差与手算 73_333.3 一致 |
| C-1 视频 7 入口 | `bboard_sys` 7/7 PASS |
| C-2 暂停协议 | `a_pause=430 b_pause=420 a_pkt=433 b_resume=2 seq=176` 与基线逐字相同 |
| 时序数字 | A **+0.103/+0.022**、B **+0.283**（已由 `9484c79` 更正） |
| 文档一致性 | `§7.4` 表格与 `out/atd/timing_vq.rpt`、`out/p5td/timing_p7c.rpt` 对得上 |

任何一项对不上 → 不合并，先查。

---

## 2. 任务 B：A 板 125M TX 余量回收（P0）

### 2.1 目标

把 125M TX 域从 **+0.103** 拉回 **≥ +0.25**，同时回收 LUT。

### 2.2 两条路径，按优先级

**B-1（先做，收益确定）：TX 核共用，回收 LUT**

现状：`yx_a_ctrl_tx`（24B 控制包）与 `yx_a_audio_tx`（100B 音频包）**各自例化了一份
`eth_udp_tx_gmii`**。P7-g2b 已实测同类实例约 **287 LUT**，本轮 A 侧 +518 里它占大头。

做法：把 `eth_udp_tx_gmii` 提到 `yx_a_vq_top` 内**共用一份**，两路只 mux：

- `tx_en_pulse` 的发起源（控制优先，音频其次，视频仍走 `yx_a_vq_sender` 自己的路径）
- `data_length`
- `payload` 数据源

**护栏**：`yx_a_vq_sender` 的发送逻辑**不动**（它内部可能也有一份 TX 核，本轮只合并
`ctrl_tx` 与 `audio_tx` 这两份；若 `sender` 也共用，改动面过大，列为后续）。

**B-2（次之）：`win_sent → nf_left.ce` 这条 6 级 ADDER 链**

若 B-1 做完余量仍 < +0.25，再看这条。它是 credit 记账：

```
win_sent[1] → ... → ADDER×4 → nf_left.ce
```

候选改法（按最小改动排序）：

1. **`nf_left` 的使能条件寄存一拍**：把 `.ce` 的组合条件在上一拍算好（类似 P1 的思路），
   但**必须先用 `get_pins -hier` 确认新寄存器在 route 后仍存在**——P7-g3T 的教训：
   综合会静默 retiming 掉整级流水。
2. `win_sent` 的更新提前一拍（会改变 credit 窗口语义，**必须重跑 credit 六档回归**）
3. 若两者都不可行，记录并接受 +0.103

**B-2 是可选**：B-1 若能把全局拉回 +0.25 以上，就不做 B-2。

### 2.3 判据

| 判据 | 要求 |
|---|---|
| R6-A | A 全局 SWNS **≥ +0.25**，HWNS ≥ 0，0 违例 |
| R6-B | A LUT **≤ 12,700**（即从 13,000 回收 ≥300） |
| R6-C | 125M TX 域 SWNS **≥ +0.25** |
| R6-D | 73.3M 域不劣化（≥ +0.55） |
| R6-E | 同网表两次 route，SWNS 逐位一致 |
| R6-F | `USR-8225=0`、`HDL-8007=0` |

---

## 3. 任务 C：功能回归（B-1 动的是发送通路，必须全跑）

| 判据 | 要求 |
|---|---|
| R6-G | **F-1** `tb_a_audio_tx`：`errs=0`，包数正确 |
| R6-H | **F-5** 端到端逐样本：`errs=0` |
| R6-I | **C-2** `tb_pause_proto`：**与基线逐字相同**（`a_pause=430 b_pause=420 a_pkt=433 b_resume=2 seq=176`） |
| R6-J | **C-1** `bboard_sys` 7/7 PASS |
| R6-K | `a_loop` GATE 全项与 12-17 基线逐项相同（`ok=324 drop=0 bytes=469,164`） |

**R6-I 是重点**：合并 TX 核会改变控制包的发起路径，若仲裁时序有偏差，
`a_pause`/`a_pkt` 计数必然变化。数字不变才能证明控制通道未被污染。

---

## 4. 验收

1. 任务 A：合并完成并推送，`main` 与 `origin/main` 一致
2. 任务 B：R6-A~R6-F
3. 任务 C：R6-G~R6-K
4. 文档：在 `docs/YX_ABOARD_P7G3T_20261216.md` 新增 **§8**（P8 合并与 125M TX 回收），
   含合并前后的 LUT/时序对照、TX 核共用的改法、回归结果
5. 提交信息：
   - `refactor(a): ctrl/audio 共用 UDP TX 核（LUT -N，125M TX +X ns）`
   - `docs(p8): P8 合并 + 125M TX 余量回收记录`

---

## 5. 护栏

- **不改 B 板任何 RTL**（本轮 B 板已收口）
- 不改 `yx_a_vq_sender` 的 credit 窗口语义、分片逻辑、DEGRADED 行为
- 不改暂停协议格式、端口号（5000/5001/5002/5003）
- 不改视频包格式
- 不用 multicycle / false_path
- 不 bitgen、不烧录、不下载
- 长仿真后台跑、60 秒轮询、日志名唯一
- 报告与日志只增不改
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 6. 停止条件

- 合并前复核有任何一项对不上 → 停止合并
- B-1 导致 C-2 的 `a_pause`/`a_pkt` 数字变化 → 立即回退（说明仲裁被污染）
- B-2 若需改 `win_sent` 语义 → 必须先过 credit 六档（`CR_CAP=0/4096/8192`、`CR_LOSS=7`、
  `CR_SILENT=20000`、默认档），未过不得合入
- 任何改动使 73.3M 域跌到 +0.55 以下 → 放弃该改动

---

## 7. 本轮明确不做

| 项 | 原因 |
|---|---|
| B 板 RGMII RX hold | 仍 blocked，缺 RTL8211F-CG 手册数据 |
| HDMI 听感验证 | 需上板，被禁止 |
| `yx_a_vq_sender` 内部 TX 核也共用 | 改动面太大，留作后续 |
| sprite `ovl` ADDER 链（73.3M +0.610） | 非全局瓶颈 |
| 1080p / FAT32 / 30×2 | 各自独立线 |

---

## 附：当前可引用数字

```
P8（9484c79，分支 p8-hdmi-audio）
  A: SWNS +0.103 / HWNS +0.022 / 0 违例；LUT 13,000（+518）；REG 7,063
     全局最差 = 125M TX：u_sender/win_sent[1] → nf_left[4].ce，6 级 ADDER×4，+0.103
     73.3M 域：+0.610（U_video_source_test/S_x_reg[2] → U_sprite/ovl_syn_40.dia[5]，10 级）
     50M +4.513 / 125M RX +0.412 / 100M +1.826 / u_vqpix +0.564 / 366M +0.369
     BRAM9K 27 / BRAM32K 4/16 / DSP 3 / IO 124
  B: SWNS +0.283 / HWNS −2.564（RGMII hold，blocked 未恶化）；LUT 5,486（+23）
      BRAM32K 4/16 / IO 25

P7-g3T 收口（9c4f428，仅供对比）
  A: SWNS 0.000 / HWNS 0.000；LUT 12,482
```