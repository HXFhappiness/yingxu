# 任务书 R4：P7-g3T 落地验证（保留 keep + 修好路径级测量）

- 文档编号：TASK_P7G3T_R4
- 签发日期：2026-12-17
- 基线：`D:\yingxu-repo`，`main` = **`9b9597d`**（已推送，工作区干净）
- 路线：`TASK_P7G3T_CLOSEOUT.md` → `_R2.md` → `_R3.md` → 本文件
- 上级决策：**保留 `(* keep, preserve *)` 不回退**（用户在 R3 结论后指定）
- 本轮不做：bitgen、烧录、下载、15 小时长链、30×2 长跑

---

## 0. 起点与已确认事实

| 事实 | 数值 | 来源 |
|---|---|---|
| P1 无 keep | route 后 `*alu_q*` 引脚 **0**，综合 retiming 吸收 | R3 §4.3.2 |
| P1 加 keep | `*alu_q*` 132 引脚存活，`*flag_z*` **0** | 同上 |
| 加 keep 全局 | SWNS 0.000 / HWNS 0.000，LUT **12,495**（基线 12,373，+122） | R3 §4.3.4 |
| 基线 | SWNS −0.012（1 违例在 125M TX）/ LUT 12,373 | `out/atd_g3t/` |
| 功能 | cosim MATCH 3887、PONG PASS（三种构建均不变） | R3 |

**已判定**：`bca4900` 提交信息里的「11 级降 2 级、LUT −22」是被证伪的表述；
−22 来自 `alu_q` 被吸收后的逻辑复用，不是判零链变短。R4 不得沿用该表述。

**R4 要解决两件事**：

1. 加 keep 后 `flag_z` 网名也消失，**路径级 slack/级数仍未测到** → 先把测量修好
2. `alu_q` 存活了，但**该结构到底有没有缩短关键路径**仍无证据 → 用修好的测量去量化

---

## 1. 第一步（硬前置）：修好路径级测量

R3 的探针**有 bug**，必须先修，否则后面所有数字都不可信。

### 1.1 R3 探针为什么失败

```tcl
set eps [get_pins -hier *flag_z*]
foreach p $eps { if {[regexp {\.d\[[01]\]$} $p]} { lappend cand $p } }
```

基线网表里 `*flag_z*` 命中 64 个引脚，但按 `\.d\[[01]\]$` 过滤后候选为 **0**。
说明**实际引脚名后缀不是 `.d[0]`/`.d[1]`**（`flag_z` 是单 bit，D 脚很可能是 `.d` 或带
`_syn_NNN` 的其它写法）。用推测的格式去匹配，等于自己把路堵死。

**规则：不许再猜引脚名格式。先 dump 原始返回，再按实际名字取。**

### 1.2 正确做法

```tcl
# (1) 先把原始列表完整打印出来，人工/日志确认实际格式
set eps [get_pins -hier *flag_z*]
puts "### FLAGZ-RAW($tag) n=[llength $eps]"
foreach p $eps { puts "###   $p" }

# (2) 直接对每个原始 pin 试报告，不做名字过滤；只保留 rc=0 且文件非空的
set i 0
foreach p $eps {
    incr i
    set f $out/path_${tag}_flagz_$i.rpt
    set rc [catch { report_timing -to $p -file $f } e]
    if {$rc == 0 && [file exists $f] && [file size $f] > 0} {
        puts "### FLAGZ-OK($tag) $i pin=$p"
    } else {
        file delete -force $f
    }
}
```

要点：

- **`report_timing -max_paths` 在本版 TD 非法（USR-8011）**，`get_pins -filter` 也不可用
  ——这两条 R3 已确认，不要再试。
- 逐个 pin 出报告，成功的留下、失败的删掉，避免 64 个空报告把目录灌满。
- 若 `report_timing -to` 对单个 pin 也报错，退化顺序：
  1) `report_timing -through $p`
  2) `report_timing_summary`（提高每域条数后用 grep 找网名）
  3) 直接解析 `report_timing_summary` 的 `Begin Point`/`End Point` 字段做匹配

### 1.3 验收（测量本身）

| 判据 | 要求 |
|---|---|
| M-1 | 日志里能看到 `flag_z` 相关 pin 的**完整原始列表**（base 与 keep 版各一份） |
| M-2 | 至少一条 `report_timing` 报告成功产出，且含 `Slack` / `Logic Level` / `Data Path Delay` |
| M-3 | 同一条路径在 base 与 keep 版都用**同一定位方法**取得，方法一致 |

**M-1~M-3 未达成，则本轮停止**，不得用「报告里没有」或全局数字替代。

---

## 2. 第二步：量化 keep 版的结构收益

测量修好后，在 **baseline（HEAD CPU 前的身）与 keep 版**上各抓一次同样的路径。

### 2.1 要抓的路径

| # | 起点 | 终点 | 意义 |
|---|---|---|---|
| P-1 | `u_cart/u_prog/clkb` 或 RAM 输出寄存 | `flag_z` 相关 FF 的 D 脚 | 原始目标路径 |
| P-2 | 同上 | `wb_data[7]` 相关 FF 的 D 脚 | 基线报告里真实存在的那条（10 级 / 1.011 ns） |
| P-3 | `alu_q` 的 Q 脚 | `flag_z` 相关 FF 的 D 脚 | keep 版新结构的判零链 |

### 2.2 还要补的一项（R3 漏了）

**73.3M 域在 keep 版下的最差值**。现有数字只有：

- 基线：+0.521（`U_video_source_test/S_x_reg[1]` → `U_sprite/ovl_syn_28.dia[2]`，10 级）
- P1 无 keep：+0.592
- **keep 版：未记录**

必须补，否则无法判断 keep 是改善还是恶化。

### 2.3 判据

| 判据 | 要求 |
|---|---|
| R4-A | P-1 在 base 与 keep 版都有 slack / 级数 / Delay，且方法一致 |
| R4-B | keep 版 P-1 级数 **≤ 9**（基线该路径 11 级） |
| R4-C | keep 版 P-1 slack **≥ +0.25 ns** |
| R4-D | keep 版 73.3M 域最差值 **不劣于基线 +0.521** |
| R4-E | 全局 SWNS **≥ 0.000**、HWNS **≥ 0.000**、0 违例 |

**R4-B/C 若不达标**：如实记录实测与缺口（差多少 ns / 差在哪一级），由用户决定是否接受。
不得用全局 SWNS、也不得用「退出了最差路径表」代替路径级数字。

---

## 3. 第三步：若 `flag_z` 本身被综合消除，则钉住标志寄存器组

### 3.1 现象与判断

R3 实测：`alu_q` 加 keep 后存活（132 引脚），但 `*flag_z*` 从 64 个变成 **0**。
`flag_z` 只有两个读者（`br_take` 的分支选择、`dbg_z`、`adc9/sbc9` 用 `flag_c`），
综合很可能把它**复制传播**进 `br_take` 的组合锥，于是寄存器本身被消除。

**若 §2 的 M-2/M-3 因 `flag_z` 不存在而无法达成**，才执行本步。

### 3.2 允许的改动（只此一种）

```verilog
(* keep = "true", preserve = "true" *) reg flag_z, flag_c, flag_n;
```

只加属性，**不改任何逻辑、不改赋值语句、不改状态机**。
`flag_c`/`flag_n` 一并钉住，因为 `adc9`/`sbc9` 直接读 `flag_c`，单独留 `flag_z` 会让
三个标志的实现方式不一致，反而更难解释。

### 3.3 改完必须验证

| 项 | 判据 |
|---|---|
| 功能 | `tb_yx8_cosim` → `COSIM: MATCH - 3887 instructions zero-diff` |
| 功能 | `tb_cart_soc` → `PONG PASS`，`commits=5993` |
| 资源 | LUT 增量 **≤300**（相对基线 12,373；R3 加 keep 已用掉 122，余 178） |
| 资源 | BRAM32K 仍 **4/16**、BRAM9K 27、IO 124 |
| 时序 | 全局 0 违例；`USR-8225=0`、`HDL-8007=0` |
| 一致性 | 同一网表连跑两次 route，路径 slack 逐条相同 |

### 3.4 若属性仍无效

若加 keep 到三个标志后网表里仍无 `flag_z`，说明该寄存器被更激进地消除。
此时**停止并报告**，不要继续叠 `dont_touch` 之类的更强约束试运气——
那会开始影响优化质量，收益不可控。

---

## 4. 提交与文档

- 追加 `docs/YX_ABOARD_P7G3T_20261216.md` 的 **§4.4**：R4 测量方法修正、keep 版量化表、
  73.3M 域 keep 版最差值、§3 是否触发的结论
- 若 §3 触发：文档需写明「加的是属性不是逻辑」，并给出 LUT 消耗与功能验证
- 提交信息要求：
  - 测量修正：`test(td): 修路径级探针——不猜引脚名后缀，逐 pin 出报告`
  - 属性改动（如触发）：`fix(a): 钉住 flag_z/c/n 使 P1 结构可观测（不改逻辑语义）`
  - **不得**在提交信息里写「降 N 级」除非 R4-B 真有量化证据
- 报告落 `out/atd_g3t/path_*`，日志名唯一，不覆盖 R3 已有文件
- 全绿后 ff-only 合并 main 并推送

---

## 5. 护栏

- **保留 keep 不回退**（本轮上级决策），但也不得再追加其它综合属性，除 §3.2 明列者
- 不改暂停协议、视频包格式、credit 语义
- 不改 CPU 状态机、不改 `flag_z` 的赋值时机（判零留在 `S_WAIT`）
- 不用 multicycle / false_path / 假约束
- 不新增时钟域；B 板 RTL、`IO_b.adc`、`timing_b*.sdc` 一行不改
- 不 bitgen、不烧录、不下载
- 报告与日志只增不改；判据只看 TD 报告字段与 `COSIM`/`TB-SUMMARY`
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 6. 停止条件

- M-1/M-2/M-3 任一不达成 → 停止，回到报告解析层排查，不用替代数字
- §3.4（加属性后仍无 `flag_z`）→ 停止报告
- 任何改动导致 125M TX 或 73.3M 域最差值劣化 >0.05 ns → 放弃该改动
- 任何改动导致 cosim 或 PONG 失败 → 立即回退

---

## 7. 本轮明确不做

| 项 | 原因 |
|---|---|
| 继续压 `U_sprite/ovl_*`（+0.666 等） | 不在 P7-g3T 范围，全局已 0 违例 |
| 125M TX credit 记账切片 | 单开任务 |
| 回退 `bca4900` | 上级已定保留 keep；历史表述由 §4.4 文档勘误 |
| HDMI 48kHz 音频 / FAT32 / 30×2 | 各自独立线 |
| 上板 PHY/MDIO | 需解禁 bitgen |

---

## 附：三套构建的当前数字（R4 对照用）

```
基线（HEAD CPU，2cea13b 的 CPU 版本）
  全局  SWNS -0.012 / STNS -0.012 / HWNS 0.027 / HTNS 0.000，1 违例
  违例   u_vq/u_sender/frag_cnt → launched_shadow（125M TX，9 级 LUT5×5+ADDER×4）
  73.3M  +0.521（U_video_source_test/S_x_reg[1] → U_sprite/ovl_syn_28.dia[2]，10 级）
  flag_z 相关路径：Slack 1.011 / 10 级 / 端点 u_cpu/wb_data[7]；网表 *flag_z* 64 引脚
  LUT 12,373 / REG 6,821 / BRAM32K 4/16 / BRAM9K 27 / DSP 3 / IO 124

P1 无 keep（已证伪，勿再引用其「降 2 级」）
  全局  SWNS 0.000 / HWNS 0.000，0 违例
  73.3M  +0.592（u_cart/dram_syn_885.e[0]，11 级）
  *alu_q* 0 引脚 / *flag_z* 64 引脚
  LUT 12,351 / REG 6,808

P1 加 keep（当前 main = 9b9597d）
  全局  SWNS 0.000 / HWNS 0.000，0 违例
  73.3M  【本任务补测】
  *alu_q* 132 引脚 / *flag_z* 0 引脚
  LUT 12,495 / REG 6,832 / BRAM32K 4/16
```

注：R3 的 `+0.189`（125M TX）属 P7-g2b 漂移活树历史值，已作废，不要再引用；
统一源码集实测为 `-0.012`（基线唯一违例）。