# 任务书 R3：P7-g3T 路径级补测与收口

- 文档编号：TASK_P7G3T_R3
- 签发日期：2026-12-16
- 基线：`D:\yingxu-repo`，`main` = **`bca4900`**（已推送，工作区干净）
- 路线：`TASK_P7G3T_CLOSEOUT.md` → `TASK_P7G3T_R2.md` → 本文件
- 本轮性质：**只补测与对账，不改 RTL**（除 §4 明确允许的一种情况）
- 本轮不做：bitgen、烧录、下载、15 小时长链、30×2 长跑

---

## 0. 上轮已完成、本轮不再重做

| 项 | 结果 | 证据 |
|---|---|---|
| G0 基线 cosim | `COSIM: MATCH - 3887 zero-diff` | 提交 `1d802ba` |
| 任务 A（B 板 hold） | **blocked**，六条排除清单齐全 | `docs/YX_ABOARD_P7G3T_20261216.md` §2 |
| `tb_rgmii_loop` 旁证 | `errs=0 ALL PASS` | 同上 §2.4 |
| P1 实现（`flag_z` 下移） | 功能双证通过 | 提交 `bca4900` |
| A 板 TD route | 基线 −0.012（1 违例）→ P1 **0.000（0 违例）** | `out/atd_g3t/timing_*_full.rpt` |
| LUT / REG | 12,373 → 12,351（−22）/ 6,821 → 6,808 | `area_base.rpt` / `area_p1.rpt` |
| 两次 route 一致性 | 路径 slack 逐条相同 | `12_route_p1_rerun.log` |
| 顺带修掉的构建缺陷 | `yx_a_vq_top` 4 条空连接；`tb_cart_soc` 两处失效 | 提交 `f7b7a91`、`6b2da88` |

**结论：全局口径已收口，功能与资源都无问题。本轮不重跑这些。**

---

## 1. 本轮唯一硬指标：路径级 before/after 对账

### 1.1 为什么必须补

任务书 P1 的验收写的是「**CPU 这条路径**自身 slack ≥ +0.25」，而不是全局 SWNS。
上一轮报的是全局口径（−0.012 → 0.000），**目标路径的 slack 从未单独测量**：

- 基线报告里含 `flag_z` 网名的路径共 10 级、Slack 1.011 ns，但**端点是 `u_cpu/wb_data[7]`**，
  不是任务书指定的 `u_cpu/flag_z_reg[0]`。
- P1 后整份 `timing_p1_full.rpt` 中 `flag_z` 网名命中 **0 次**，`alu_q` 命中 **0 次**。
- 也就是说：「改前 11 级 → 改后 ? 级」这条账现在是断的。

不能因为全局 0 违例就默认路径达标，也不能默认它失败。**必须单独抓出来。**

### 1.2 要抓的三条路径

| # | 起点 | 终点 | 用途 |
|---|---|---|---|
| P-1 | `design_top_wrapper/u_cart/u_prog/clkb`（RAM 输出寄存） | `design_top_wrapper/u_cart/u_cpu/flag_z_reg*` 任一 `.d` | 任务书原始目标路径 |
| P-2 | 同上 | `design_top_wrapper/u_cart/u_cpu/wb_data[7]*` | 基线报告里实际存在的那条（10 级、1.011 ns） |
| P-3 | `design_top_wrapper/u_cart/u_cpu/alu_q*` 或其后继 | `flag_z_reg*` | P1 新结构下的判零链 |

三条都要在 **base 与 p1 两份网表**上各抓一次，同一 `a_vq_route.tcl`、同一 seed。

### 1.3 抓取方法

优先用 TD 的按端点报告，不要靠 `grep` 报告正文猜（正文只列每域前 10 条，抓不全）：

```tcl
# 在 a_vq_route.tcl 的 route 之后、area 之前插入，路径名先 get_pins 探测
set pins [get_pins -hier -filter {name =~ *flag_z_reg*}]
puts "### FLAGZ-PINS: $pins"

report_timing -from [get_pins design_top_wrapper/u_cart/u_prog/clkb] \
              -to   [get_pins -hier -filter {name =~ *flag_z_reg*/d}] \
              -max_paths 20 -file $out/path_p1_flagz.rpt
```

要点：

- 网表里寄存器会被改名（基线已见 `flag_z_reg_syn_386`、`_syn_317` 这类后缀），
  **必须用 `get_pins -hier -filter {name =~ ...}` 通配**，不能写死名字。
- 若 `report_timing` 的 `-from/-to` 语法在本版 TD 不支持，退化为：
  先 `get_pins` 列出真实名字 → 用 `report_timing -through` 或
  临时提高 `report_timing_summary` 的每域路径条数（如 `-max_paths`/`-nworst`）再抓。
- **报告必须带 `Logic Level` 与 `Data Path Delay` 两栏**，否则无法证明级数下降。

### 1.4 判据

| 判据 | 要求 |
|---|---|
| R3-A | P-1 在 base 与 p1 两份网表上都抓到，且给出明确 slack、Logic Level、Data Path Delay |
| R3-B | P1 的 P-1 级数 **≤ 9**（原 11 级） |
| R3-C | P1 的 P-1 slack **≥ +0.25 ns**（任务书原判据） |
| R3-D | P-2、P-3 至少各抓到一份，用于解释结构变化 |
| R3-E | 若 P-1 因综合改名/吸收而无法抓到，必须给出**等价路径**并说明等价理由（不能一句"报告里没有"了事） |

**若 R3-C 不达标**：如实记录实测值，并给出「差多少 / 差在哪一级 / 是否受布局扰动」，
**不得**用全局 SWNS 或域内最差值替代路径级数字。此时由用户决定是否接受。

---

## 2. 疑点核实（与 §1 同批做，不改代码）

### 2.1 `flag_z` / `alu_q` 网名在 P1 报告里完全消失

`timing_p1_full.rpt` 中 `flag_z` 与 `alu_q` 各 0 次命中，但 `u_cpu` 命中 60 次
（基线是 38 次）。三种可能，必须给出结论：

| 可能 | 判别 |
|---|---|
| 综合把 `flag_z` 吸收进 `br_take`/`npc` 组合锥 | 在网表里找 `flag_z` 的等价网络；若被吸收，P-1 终点改为消费者寄存器 |
| 寄存器重命名（`*_syn_NNN`）导致按名检索失效 | `get_pins -hier -filter {name =~ *flag_z*}` 应仍能命中，命中数 >0 即此因 |
| P1 引入的 `alu_q` 被优化掉（判零又回到组合链） | 查 `alu_q` 是否存在于网表；若不存在，等于 P1 收益未落进硬件，**必须报告** |

**特别注意第三种**：若 `alu_q` 真的被优化掉，那 LUT −22 和 `flag_z` 退出最差表都可能是
副作用而非本改动的因果，这会推翻 §0 的收益归因。这条是本轮最需要坐实的。

### 2.2 `u_cpu` 出现次数 38 → 60

基线 38 次、P1 60 次。需要说明这是「重命名后同一批路径换了名字被更多次引用」，
还是「CPU 域路径整体变多」。若最差的那几条 slack 变好，次数增加不影响结论，但要写清。

### 2.3 任务书原 125M TX 瓶颈

R2 §5 写「A 板 125M TX 的 +0.189 仍是全局瓶颈」。而 R3 基线报告显示 73.3M 域最差
+0.521、全局违例在 `u_sender/frag_cnt → launched_shadow`（9 级）。两处数字口径不同
（一个是历史 P7-g2b 值，一个是本轮统一源码集实测），**需在文档里统一说明，避免以后误引**。

---

## 3. 文档与提交

- 追加 `docs/YX_ABOARD_P7G3T_20261216.md` 的 **§4.3 路径级对账**（新增小节，不改 §4.2 已有数字）
- 内容：P-1/P-2/P-3 三表（base vs p1）、§2 三个疑点的结论、§1.4 五条判据的 PASS/FAIL
- 若 R3-C 不达标：明确写「路径级目标未达成，实测 X ns，缺口 Y ns」，不掩饰
- 提交到 main（或 `p7g3t-timing` 后 ff-only），信息格式：
  `test(ab): P7-g3T 路径级补测——u_prog→flag_z before/after + 网名消失归因`
- 报告落 `out/atd_g3t/path_*.rpt`，日志名唯一，不覆盖既有文件

---

## 4. 允许的唯一代码改动

**只有在 §2.1 判定「`alu_q` 被综合优化掉、P1 收益未落进硬件」时**，才允许改 RTL，
且只允许加 `(* keep *)` / `(* preserve *)` 之类的综合属性（TD 支持则用 TD 写法），
用来阻止该寄存器被吸收。

改完必须：

1. 重跑 `tb_yx8_cosim` → 仍 `COSIM: MATCH`
2. 重跑 `tb_cart_soc` → 仍 `PONG PASS`
3. 重跑 TD route ×2 → 仍 `USR-8225=0`、`HDL-8007=0`、无新违例
4. 单独一笔提交，注明「仅为让 P1 结构可观测，不改功能语义」

其余任何情况**不得**改 RTL。

---

## 5. 验收

1. §1.4 的 R3-A…R3-E 逐条有结论
2. §2 三个疑点逐条有结论，尤其 2.1 的第三种可能
3. 文档 §4.3 落盘，含三张表与归因
4. 提交完成；若合并 main 则 ff-only
5. **不得**把未测的路径写成达标；**不得**用全局数字替代路径级数字

---

## 6. 护栏

- 不 bitgen、不烧录、不下载
- B 板 RTL / `IO_b.adc` / `timing_b*.sdc` 一行不改
- 不改暂停协议、视频包格式、credit 语义
- 不用 multicycle / false_path 掩盖组合路径
- 不新增时钟域；不动 `CREDIT_WIN`
- 报告与日志只增不改；判据只看 `COSIM` / `GATE` / `TB-SUMMARY` / TD 报告字段
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 7. 停止条件

- 若 P-1 在 base 网表里就抓不到（说明 11 级那条从来不是这条路径）：停止，回到
  P7-g2b 的原始报告核对端点，不要凭推测补数
- 若 §2.1 判定 `alu_q` 被优化掉且加属性后仍被吸收：停止并报告，由用户决定
  是否改用「结果寄存 + 显式使能」的写法重做
- 任何动作导致 125M TX 或 RGMII setup 劣化 >0.05 ns：放弃

---

## 8. 本轮明确不做

| 项 | 原因 |
|---|---|
| 继续压 73.3M 域其他路径（`video_source_test→sprite` +0.521、`sprite ovl` +0.666） | 不在 P7-g3T 范围，全局已 0 违例 |
| 125M TX 的 credit 记账切片 | 单开任务 |
| HDMI 48kHz 音频、FAT32、30×2 长跑 | 各自独立线，仍未启动/未通过 |
| 上板 PHY/MDIO 实测 | 需解禁 bitgen |

---

## 附：可直接复用的基线数字

```
基线（HEAD 版 CPU，统一 repo 源码集）
  全局  SWNS -0.012 / STNS -0.012 / HWNS 0.027 / HTNS 0.000
  违例  1 端点：u_vq/u_sender/frag_cnt → launched_shadow（125M TX，9 级 LUT5×5+ADDER×4）
  73.3M 域最差  +0.521 ns（U_video_source_test/S_x_reg[1] → U_sprite/ovl_syn_28.dia[2]，10 级）
  含 flag_z 网名路径：Slack 1.011 ns / 10 级 / 端点 u_cpu/wb_data[7]
  LUT 12,373（63.13%）/ REG 6,821 / BRAM32K 4/16 / BRAM9K 27 / DSP 3 / IO 124

P1（flag_z 下移）
  全局  SWNS 0.000 / STNS 0.000 / HWNS 0.027 / HTNS 0.000（0 违例）
  73.3M 域最差  +0.592 ns（u_cart/dram_syn_885.e[0]，11 级 LUT5×4+LUT2×3+LUT3×2+DRAM×1）
  flag_z / alu_q 网名命中：0 / 0
  LUT 12,351（63.02%）/ REG 6,808 / BRAM32K 4/16 / BRAM9K 27 / DSP 3 / IO 124
```