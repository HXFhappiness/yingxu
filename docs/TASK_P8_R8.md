# 任务书 R8：A 板 125M TX 余量回收（放宽资源 + LUTRAM 预取缓冲）

- 文档编号：TASK_P8_R8
- 签发日期：2026-12-18
- 基线：`D:\yingxu-repo`，`main` = **`99d9630`**（R7 已回退，工作区干净）
- 前置：`TASK_P7G3T_*`、`TASK_P8_HDMI_AUDIO`、`TASK_P8_R6`、`TASK_P8_R7`
- **本轮资源上限放宽**（见 §1），这是与 R7 最大的区别
- 本轮不做：bitgen、烧录、下载、1080p、FAT32、30×2 长跑

---

## 1. 资源上限调整（上级决定）

| 项 | R6/R7 上限 | **R8 新上限** | 现状 |
|---|---|---|---|
| A LUT | ≤ 12,700（+122） | **≤ 14,500（+1,922）** | 12,578（64.2%） |
| A REG | 未限 | ≤ 9,000 | 7,0xx |
| A BRAM9K | 未限 | ≤ 40 / 64 | 27 |
| A BRAM32K | **不得增加** | **不得增加**（仍 4/16） | 4/16 |

**理由**：器件还剩 7,022 LUT（35.8%）闲置。R7 的失败不是资源不够，而是
「给 `rd_data` 加寄存破坏了 sender 契约」。既然契约问题绕不开，
就应该用**资源换路径切分**——把长路径用一个小缓冲切开，而不是继续在 8 ns 里抠。

BRAM32K 仍锁死 4/16，因为 32K 池是 B 板 VQ 解码的余量来源，A 板不得侵占。

---

## 2. 已确认的事实（R7 的遗产，不必重查）

### 2.1 R7 两方案都失败，失败原因已实证

| 方案 | 结果 | 根因 |
|---|---|---|
| B：`rd_data` 后加 `dob_q` | `a_loop` FAIL（`hdr_ok` 3→1、`golden` 0→3371） | **只延了数据，没延 `rd_valid`**，两者错位 |
| A：`REGMODE_B("OUTREG")` | 仿真与 `NOREG` 逐行相同 | shim 无法体现差异；且 `"REG"` 是非法值 |

### 2.2 `u_afifo` 的真实读节奏是 `0,0,1` 三分频

`rd_more` 的格雷比较链给每次消费留两拍气泡。**任务书 R7 §2.2 的
「latency+1、吞吐不变」假设是错的**——加延迟进入的是已有气泡。

### 2.3 sender 早就用过「打一拍再比」的手法

`yx_a_vq_sender.v:317-322` 原文：

```
//   ★ 'Y' 检测单独打一拍（done_is_y），不要把 src_data 的 8 位比较塞进
//     src_ready_r 的组合锥（pr14 实测该比较让 125M TX 从 +0.146 掉到 −0.151）。
//   先把 src_data 打一拍，再用寄存副本判 'Y' —— 路径拆成
//   BRAM→src_data_q（短）与 src_data_q→done_is_y（寄存器→LUT→寄存器）。
```

**这说明「用一级寄存器把 BRAM 读切开」这条路本身是对的**，R7 失败只是没做全。

### 2.4 两个 TB 当前是坏的（必须先修，见 §3）

| TB | 状态 | 原因 |
|---|---|---|
| `tb_a_link` | **不可用** | P7-e2 给 sender 加 `restart_hdr` 后未更新，`PS_DONE` 下反复重启，`rn` 涨到源长 10.7 倍 |
| `tb_a_sender` | **不可用** | 例化的 sender 端口缺 credit 信号，`win_total` 卡 32768，`rn=0` |

---

## 3. 任务 A（前置，必做）：修复两个 TB

**没有可信的判据，任何 RTL 改动都无法验证。** 这是本轮第一步。

### 3.1 `tb_a_link`

| 项 | 要求 |
|---|---|
| 对齐 `restart_hdr` | TB 侧按当前 sender 接口更新；`PS_DONE` 后只允许在**真实段首** `'Y'` 处重开，不得无限重启 |
| 判据 | `rn=297989`、`npkt=206`、`tx_frame=5`、`rxerr=0`（与 P7-e 文档一致） |
| 验收 | 在 `main` 未改 RTL 的前提下先跑通，`checks=11 errs=0` |

**若无法在不改 RTL 的前提下修好，先报告**，不要为了修 TB 去改 sender。

### 3.2 `tb_a_sender`

| 项 | 要求 |
|---|---|
| 补 credit 端口 | 按 `yx_a_vq_sender` 当前端口表补 `cr_update/cr_room/cr_mode/cr_seq` 等 |
| 判据 | `win_total` 正常推进，时间判据与 P7-e 记录（`TIME 1,100,030`）同量级 |
| 验收 | 在未改 RTL 的 `main` 上 PASS |

### 3.3 附加：把 R7 新增的两个 TB 纳入回归

`tb_a_afifo`（MODE=0/1）保留，作为 FIFO 契约的常驻回归。
`tb_afifo_trace` 是调试工具，不入回归。

---

## 4. 任务 B（主方案）：LUTRAM 预取缓冲，切分 BRAM→sender 路径

### 4.1 思路

不在 8 ns 里抠，而是**用一个小缓冲把路径一分为二**：

```
u_afifo (BRAM, clk2q 3.97ns)
      │  rd_data / rd_valid / rd_en
      ▼
  u_prefetch  ← 新增：深度 32 × 8bit，**LUTRAM（分布式 RAM）**
      │  src_data / src_valid / src_ready   （对 sender 呈现）
      ▼
  yx_a_vq_sender
```

两条新路径都比原来短：

| 路径 | 组成 | 预估 |
|---|---|---|
| P1: BRAM → 预取写 | `clk2q 3.97` + 短走线 + FIFO 写口 | 3.97 + ~1.2 = **~5.2 ns** |
| P2: 预取读 → sender | LUTRAM 组合读（~0.6）+ 走线（~1.0）+ `src_data_q` | **~2.0 ns** |

关键约束：

1. **必须用 LUTRAM，不能用 BRAM**。用 BRAM 会把 `clk2q 3.97` 又带回 P2。
   深度 32 × 8bit = 256 bit，LUTRAM 约 100~200 LUT，在放宽后的预算内。
2. **`src_valid`/`src_data`/`src_ready` 三者保持同拍**。这是 R7 失败的直接教训：
   任何延迟都要**成组**延迟，不能只动数据。
3. 预取缓冲要**吸收 afifo 的 `0,0,1` 三分频**：写侧按 `rd_valid` 写入，
   读侧只要非空就给出 `src_valid`，让 sender 看到更平滑的数据可用性。

### 4.2 不改的东西（护栏）

- **`yx_a_vq_sender` 一行不改**（R7 的教训：动 sender 会把 credit 语义拖进来）
- `u_afifo` 的 `g_arr` 分支一行不改（音频/ B 板音频复用）
- `yx_b_afifo.v` 不动
- credit 窗口语义、分片逻辑、DEGRADED 行为不动

### 4.3 备选方案（只在主方案收益不足时）

若 LUTRAM 预取后仍 < +0.15，才考虑**完整 sender 接收端流水化**：
把 `src_data/src_valid/src_ready` 整体后移一级，等价于把 sender 当作下一个
pipeline stage。**这需要改 sender，必须重跑 credit 六档**，风险显著更高，
必须单独汇报后再动。

### 4.4 可选辅助：降 clk125 扇出

`clk125 网络 = 2.201 ns @ fo=628`。若主方案后仍有余量缺口，可查 125M 域
721 个寄存器里是否有本可放到 100M/50M 域的（如某些计数器）。
**不得**为此新增时钟域或改接口速率。此项优先级最低。

---

## 5. 判据

### 5.1 功能（每一项都不可省）

| 判据 | 要求 |
|---|---|
| R8-A | `tb_a_afifo` MODE=0/1，2000 B，`errs=0` |
| R8-B | `tb_a_link` **（修好后）** `rn=297989 npkt=206 tx_frame=5 rxerr=0` |
| R8-C | `tb_a_sender` **（修好后）** PASS，时间判据同量级 |
| R8-D | **`a_loop` 三圈** GATE 全项与 12-17 基线**逐字节相同**（`ok=324 drop=0 bytes=469,164`） |
| R8-E | **credit 六档**（默认 / `CR_CAP=0` / `4096` / `8192` / `CR_LOSS=7` / `CR_SILENT=20000`），全部 `drop=0` |
| R8-F | `p6_e2e`：`E2ETX t=16494722` 逐位命中 |
| R8-G | 音频链路不回退：F-1 / F-5 `errs=0`（预取缓冲在视频通路上，不得影响音频 FIFO） |

**R8-D 和 R8-E 是本轮的关键**：R7 就是靠 `a_loop` 抓出了 `hdr_ok 3→1`。
只要 `a_loop` 的 GATE 有任何一项变化，立刻回退。

### 5.2 时序

| 判据 | 要求 |
|---|---|
| **R8-H** | A 全局 SWNS **≥ +0.20** |
| R8-I | 125M TX 域 SWNS **≥ +0.20** |
| R8-J | A 全局 HWNS **≥ +0.02**，0 违例 |
| R8-K | 73.3M 域 **≥ +0.45** |
| R8-L | 同网表两次 route，SWNS 逐位一致 |
| R8-M | `USR-8225=0`、`HDL-8007=0`、bitguard 两次 OK |

### 5.3 资源

| 判据 | 要求 |
|---|---|
| R8-N | LUT **≤ 14,500** |
| R8-O | BRAM32K **仍 4/16**（不得增加） |
| R8-P | REG ≤ 9,000 |

---

## 6. 实施顺序

| 步 | 内容 | 通过条件 |
|---|---|---|
| 1 | 修 `tb_a_link` | 在未改 RTL 的 `main` 上 PASS |
| 2 | 修 `tb_a_sender` | 同上 |
| 3 | 新增 `u_prefetch`（LUTRAM，32 深），接入 afifo 与 sender 之间 | 编译通过 |
| 4 | `tb_a_afifo` + `tb_a_link` + `tb_a_sender` | 全 PASS |
| 5 | **`a_loop` 三圈** | GATE 逐字节同基线 |
| 6 | **credit 六档** | 全 `drop=0` |
| 7 | `p6_e2e` | `E2ETX t=16494722` |
| 8 | A TD route ×2 | R8-H ~ R8-P |

**步 1/2 不通过就不许进步 3**。R7 的教训：用坏 TB 做判据会导致错误归因。

---

## 7. 护栏

- **不改 B 板任何文件**
- **不改 `yx_a_vq_sender`**（主方案内）。若走 §4.3 备选，必须先单独汇报
- **不改 `u_afifo` 的 `g_arr` 分支**（音频与 B 板音频复用）
- 不改 `yx_b_afifo.v`
- 不改 credit 窗口语义、分片逻辑、DEGRADED 行为、暂停协议、端口号、包格式
- 不用 multicycle / false_path
- 不 bitgen、不烧录、不下载
- 长仿真后台跑、60 秒轮询、日志名唯一
- 报告与日志只增不改
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 8. 停止条件

- 步 1/2 无法在不改 RTL 的前提下修好 → 停止报告，不为修 TB 去改 sender
- 步 5 任何 GATE 项变化 → 立即回退
- 步 6 任一档 `drop>0` → 回退
- LUT 超 14,500 → 停止，重新评估预取深度（32 → 16）
- 两方案都试过仍 < +0.15 → 停止如实记录，不再叠招

---

## 9. 本轮明确不做

| 项 | 原因 |
|---|---|
| 改 `u_afifo` 的 BRAM 原语参数 | R7 已证 `OUTREG` 仿真不可验，上板风险最高 |
| 缩小 FIFO 深度换 LUTRAM | P7-a 扩到 AW=14 是为吸 KEY 死窗，缩回会退化 |
| 改 BRAM 位宽 / 双字预取 | 会改读节奏，风险与 R7 同类 |
| B 板 RGMII RX hold | 仍 blocked，缺 RTL8211F-CG 手册 |
| sprite `ovl` ADDER 链 | 非全局瓶颈 |
| HDMI 听感 / 1080p / FAT32 / 30×2 | 各自独立线 |

---

## 附：当前可引用数字

```
R7 收口（99d9630，main）
  A: SWNS +0.117 / HWNS +0.022 / 0 违例；LUT 12,578；73.3M +0.507
     125M TX 最差: u_afifo BRAM dob → sender LUT3，1 级，7.740/8.000
       （clk2q 3.970 + clk125 网络 2.201 + 走线 1.692 + LUT3 0.431）
     BRAM9K 27 / BRAM32K 4/16 / DSP 3 / IO 124
  B: SWNS +0.283 / HWNS −2.564（hold blocked 未恶化）；LUT 5,486
  u_afifo 读节奏: rd_valid 为 0,0,1 三分频（rd_more 格雷比较链留 2 拍气泡）

坏掉的 TB（本轮先修）
  tb_a_link   : rn 涨到源长 10.7 倍（restart_hdr 未同步）
  tb_a_sender : win_total 卡 32768、rn=0（缺 credit 端口）
```