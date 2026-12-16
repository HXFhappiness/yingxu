# 任务书：P7-g3T 收口（基线 cosim 门槛 + B 板 blocked + A 板 flag_z 流水）

- 文档编号：TASK_P7G3T_CLOSEOUT
- 签发日期：2026-12-16
- 基线：`D:\yingxu-repo`，分支 `p7g3t-timing`，HEAD `2cea13b`
- 活树（TD 脚本的根）：`C:\Users\HXF\Desktop\YX`（无 `.git`，与仓库手工同步）
- 本轮目标：把上一轮断在第一步的验证链接上，并把 B 板 RGMII RX hold 以 blocked 正式收口
- 本轮不做：bitgen、烧录、下载、15 小时长链、30×2 长跑

---

## 0. 现状核实（先看清再动手）

| 项 | 事实 | 证据 |
|---|---|---|
| 分支 | `p7g3t-timing` 存在，但**比 main 多 0 个提交** | `git log --oneline p7g3t-timing -3` 顶端仍是 `2cea13b` |
| 工作区 | 干净，无 stash，无额外 worktree | `git status -sb` / `git stash list` / `git worktree list` |
| 上轮产物 | 只有 `out/g3t/{t.asm,t.yxc,prog.hex,gold.txt,tb_yx8.vvp,rtl_base.txt}` | 均被 `.gitignore` 的 `out/` 忽略 |
| 上轮 TD | **没跑**。`td_20261215_145839.log` 是 `--version` 探测失败 | 日志正文 `couldn't read file "--version"` |
| `yx8_cpu.v` | **未被修改** | 与 `2cea13b` 一致 |
| 上轮实际进度 | P0 定性完成、P1 方案设计完成、验证链第一步即断 | 见下节 |

结论：上一轮不是「跑完」，是上下文用尽被压缩。本轮从断点续。

---

## 1. 前置门槛 G0：基线 cosim 必须 MATCH

**这是本轮第一件事。未过 G0，禁止改动 `yx8_cpu.v` 任何一个字符。**

### 1.1 复现命令

```bash
cd /d/yingxu-repo
python tools/yxem.py out/g3t/t.yxc --cosim --goldtrace out/g3t/gold.txt --maxinsn 50000
iverilog -g2005 -DCOSIM -o out/g3t/tb_yx8.vvp tb/tb_yx8_cosim.v src/user_source/hdl_source/yx8_cpu.v
vvp out/g3t/tb_yx8.vvp +prog=out/g3t/prog.hex \
    +trace=out/g3t/rtl_base.txt +maxret=50000 +maxcyc=400000
python tools/cosim_diff.py out/g3t/gold.txt out/g3t/rtl_base.txt
```

`-DCOSIM` 不可省：`yx8_cpu.v` 的 `dbg_*` 在 `ifdef COSIM` 内，缺了会在
`tb/tb_yx8_cosim.v:140/157` 报 `Unable to bind wire/reg/memory 'dut.dbg_valid'`。

### 1.2 当前失败现象

```
COSIM-GOLD: insns=3887 frames=2
TB-DONE ret=50003 cyc=105364 halted=0
COSIM: 3887 MISMATCHES in first 3887
```

```
gold: 0 80 22 0 0 0 0 0 0 0 0 0 0 0 0 511 0
rtl : 0 80 22 0 0 0 0 0 0 140 0 0 0 0 1 511 0
gold: 22 69 0 24 ...
rtl : 278 48 6 102 ...
```

### 1.3 已核实、不必重查

- `t.yxc` 自 0x20 起字节为 `50 16 00 | 00 00 00 | 26 05 8C | 20 02 48 | 30 00 A3`，
  按 3 字节分组与 `t.asm` 逐条吻合，**文件编码正确**。
- `prog.hex` 首行 `501600`，与 `t.yxc` 同源一致。
- CPU 译码：`op = instr[23:16]`、`A = instr[15:8]`、`B = instr[7:0]`、
  `is_jmp_jsr = (op==0x50)||(op==0x51)`；`S_F2: npc = {instr[15:8], lo_r}`。
- TB 取指：`always @(posedge clk) instr_r <= prom[next_pc[9:0]];`，与 CPU 头注释的顶层约定一致；
  `entry` 两侧都是 0。

### 1.4 待解释的三点（按顺序排查，逐条给结论）

**矛盾一**：文件里 op 是 `0x50`，gold 与 RTL **都**打印 `0x80`。
两边一致，说明装载器与 RTL 对同一条指令的解释相同，分叉不在 op 译码本身。

**矛盾二**：RTL 第一行已带上 `XORI R5,0x8C` 的结果（`r5=0x8C`、`n=1`），
说明 dbg 的寄存器/标志与 pc/op **不同拍**。

**矛盾三**：RTL 第二条 pc=278，gold 是 22（`JMP 0x16` 的正确目标）。

排查假设表：

| # | 假设 | 检查方法 | 判定依据 |
|---|---|---|---|
| H1 | yxc 装载器对 op 做了重编码，与 `yxc2hex` 输出的原始字节不同源 | 读 `tools/yxem.py` 的 yxc 装载函数，打印 `self.code[0..3]` 原始元组 | `code[0][0] != 0x50` 即为口径分歧 |
| H2 | `prog.hex` 位序与 `prom` 的 24 位装载不一致 | TB 加 `+debug` 探针，打印前 8 拍 `prom[0..3]` / `instr_r` / `dut.pc_r` / `dut.op` | `prom[0] != 24'h501600` 即位序问题 |
| H3 | dbg 在 retire 拍读到的是下一拍的 `regs[]`/`fz` | `S_F2` 与 `S_RUN` 两组 retire 分别打印 `pc_r, op, regs[5], fz` | 字段不同源即为同拍问题 |
| H4 | torture 程序含 RTL 未实现的指令 | 统计 `t.asm` 用到的 opcode，与 `yx8_cpu.v` 的 `case(op)` 覆盖对比 | 有缺口即 H4 |

### 1.5 G0 判据

未改 `yx8_cpu.v` 的前提下：

- `cosim_diff.py` 输出 `COSIM: MATCH - 3887 instructions zero-diff`
- vvp 输出 `halted=1`（不是 `ret=50003`）

处置规则：

- H1 / H2 / H3 成立 → 只改测试基础设施（TB 或工具），文档写清改了哪一侧、原口径为什么错。
- H4 成立 → **停下来报告**，另立任务补指令，不在本轮顺手改 CPU 语义。

---

## 2. 任务 A：B 板 RGMII RX hold —— 以 blocked 收口

**不改 RTL、不重跑 B 板 TD。** 证据用现有 `out/p5td/timing_p7c_viol.rpt`。

### 2.1 必须产出的表

| 项 | 值 | 来源 |
|---|---|---|
| PHY 手册 RX tsetup / thold | 缺失 | RTL8211F-CG datasheet（未获取） |
| RXD0/RXDLY strap 极性 | 缺失 | 同上 |
| SDC 当前值 | max +0.500 / min −0.400 | `timing_b.sdc` |
| 数据插入延时（实测） | PAD 1.748 ns（INDEL=3） | TD route |
| 时钟插入延时（实测） | 1.831 + 0.000 + 1.874 = 3.705 ns | TD route |
| Skew | 3.705 ns | `timing_p7c_viol.rpt` |
| Setup 余量 | +0.194 ns | 同上 |
| Hold 余量（TD 判据） | −2.564 ns，10 端点 | 同上 |
| 物理采样点 | 48.9%（INDEL=3），余量 1.75 ns | `rgmii_to_gmii.v` 三档实测注释 |

三档实测（`rgmii_to_gmii.v` 已记录，直接引用）：

| TAP | 采样点 | 物理余量 | TD hold slack |
|---|---|---|---|
| INDEL=1 | 54.0% | 1.64 ns | −2.765 |
| **INDEL=3** | **48.9%** | **1.75 ns** | **−2.564** |
| INDEL=32 | 17.0% | 0.68 ns | −0.092 |

### 2.2 结论必须写明的三句

1. TD 的 hold 判据 `hold_slack = input_delay_min + data_path − (clk_latency + hold)`
   要求「数据晚于捕获时钟到达」，本设计为让 IDDR 采样居中而故意「时钟晚于数据」，
   判据方向与物理余量相反。
2. 让 slack 变好的唯一手段（INDEL=32）把采样点从 48.9% 推到 17.0%、余量降到 0.68 ns，
   属实质性劣化，**禁止采用**。
3. `yx_b_phy_init` 上电即清扩展页 `0xd08` / `RXCR 0x15` bit3，PHY 侧无 ~2 ns 内部延时可用；
   缺 RTL8211F-CG 的 RGMII RX tsetup/thold 与 strap 极性两份数据，故记 **blocked**。

### 2.3 排除方案清单（逐条写「为什么不」）

- `false_path`：掩盖真实采样关系，板上会间歇性错包
- 删 IDDR：破坏 DDR 采样语义
- 降 RGMII 速率：降低接口速率，违反护栏
- RGMII 改 GMII：改变接口定义，违反护栏
- 调 `set_input_delay` 凑 slack：无 PHY 手册/走线依据，属「调绿」
- 开 RXDLY 反向偏移：会把采样点推出 4 ns 眼图

### 2.4 可选旁证

跑一次 `tb_rgmii_loop`，确认 TAP=3 未变时接口仍逐字节 PASS，为 blocked 结论补功能侧证据。

---

## 3. 任务 B：A 板 `flag_z` 路径流水化（P1）

**前置：G0 已 MATCH。**

### 3.1 只动这条路径

`design_top_wrapper/u_cart/u_prog` RAM → `u_cart/u_cpu/flag_z_reg[0]`，
73.3 MHz，11 级逻辑（LUT5×7、LUT4×2、ADDER×2），Slack +0.170 ns。
不改 VQ、不改暂停通路、不改 `u_hw_inv` 其他逻辑。

### 3.2 四步改动（`src/user_source/hdl_source/yx8_cpu.v`）

1. `0x17` / `0x27`（CMP / CMPI）补 `alu_r = dif9[7:0]`。
   安全：这两条 `we_reg=0`、`is_ldr=0`，`wb_data` 永不写回。
2. 新增译码：
   ```verilog
   wire fz_en = (op[7:4] == 4'h1)
             || ((op[7:4] == 4'h2) && (op[3:0] <= 4'h9))
             || (op == 8'h2C);
   ```
3. 新增打拍：
   ```verilog
   reg [7:0] alu_q;
   reg       fz_en_q;
   // 复位清零；exec_cyc 拍：alu_q <= alu_r; fz_en_q <= fz_en;
   ```
4. 从 `exec_cyc` 块移除 `flag_z <= fz;`，改在 `S_WAIT`：
   ```verilog
   if (fz_en_q) flag_z <= (alu_q == 8'h00);
   ```

### 3.3 为什么不动周期语义

每条指令都必经 `S_WAIT`，而 `S_WAIT` 的 `exec_cyc=0`；
`flag_z` 的消费者（`br_take` / `npc`）只在下一个 `S_RUN` 读它。
所以判零晚一拍不改变任何可观测行为。

### 3.4 验证（缺一不可）

| 项 | 判据 |
|---|---|
| `tb_yx8_cosim` + `out/g3t` torture | `COSIM: MATCH`，指令数与 golden 一致 |
| `tb_cart_soc` | 现有卡带用例 `BADC0UNT=0` |
| 逻辑级数 | 11 → ≤9，记录新的最差端点与级数拆解 |
| LUT | 增量 ≤300 |
| BRAM32K | 仍 4/16 |
| 未劣化 | `u_hw_inv` 其他路径不劣化；125M TX 与 RGMII setup 劣化 ≤0.05 ns |

### 3.5 判据修订（**需用户确认后才生效**）

A 板全局 SWNS 由 125M TX 的 +0.189 封顶，原「SWNS ≥ +0.25」在全局口径下不可达。
建议改为：

- CPU 这条路径自身 slack **≥ +0.25**
- 全局 SWNS **≥ +0.189**（瓶颈转移到 125M TX，本轮不处理）
- 若全局 < +0.189，视为本轮引入新瓶颈，必须给出新最差端点与逻辑级数

未获确认前，按原判据执行并在文档中如实记录「不可达 + 原因」，不得自行改判据。

---

## 4. 任务 C：TD 复测与归档

- A 板：先 `ANALYZE_ONLY=1` 过分析，再 route。记录 SWNS / HWNS / STNS / 最差端点 /
  逻辑级数 / LUT / reg / BRAM9K / BRAM32K / DSP / IO，落 `out/atd_g3t/`。
- 同一网表**连跑两次 route**，两次 SWNS 必须逐位一致（TD 确定性已有先例）。
- 必须检查：`USR-8225 = 0`（空时钟组会让整条 `set_clock_groups` 失效）、
  `HDL-8007 = 0`（多驱动）。上一轮 A 板首次例化 sender 就是靠 TD 抓出 `acc` 多驱动，
  iverilog 静默放过——这类问题只有 TD 能发现。
- B 板不重跑，引用 `out/p5td/timing_p7c_viol.rpt` 并注明日期。

---

## 5. 验收汇总

1. **G0**：未改 CPU 时 `COSIM: MATCH - 3887 ... zero-diff`，`halted=1`
2. **任务 A**：2.1 表格齐、2.2 三句结论齐、2.3 排除清单齐
3. **任务 B**：cosim MATCH、卡带用例 PASS、逻辑级数下降、LUT/BRAM 达标、无新瓶颈
4. **任务 C**：两次 route 一致，`USR-8225=0`、`HDL-8007=0`
5. **文档**：新增 `docs/YX_ABOARD_P7G3T_20261216.md`（或追加到
   `docs/YX_ABOARD_P7G2_SOAK_20261204.md` §5.12），含 G0 结论、blocked 表、
   P1 改法、TD 前后对比、残留风险
6. **提交**：`p7g3t-timing` 分支，提交信息写清「改了哪条路径/约束 + 前后 setup/hold + 验证项」；
   全绿后 ff-only 合并 main 并推送

**红线**：不得把未跑的项写成通过；不得用 blocked 掩盖本该做的排查；不得改 PASS 判据让测试变绿。

---

## 6. 护栏

- 不 bitgen、不烧录、不下载，连「生成 bit 看看」也不做
- B 板 RTL、`IO_b.adc`、`timing_b*.sdc` 一行不改
- 不改暂停协议、视频包格式、credit 语义
- 不用 multicycle / false_path 掩盖真实组合路径
- 不新增时钟域；不动 `CREDIT_WIN`
- 长仿真后台跑、60 秒轮询、日志名唯一；判据只看 `VERDICT` / `GATE` / `TB-SUMMARY` / `COSIM`
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 7. 停止条件

- G0 落到 H4（torture 含 RTL 未实现指令）：停止并报告，另立任务，不在本轮改 CPU
- P1 若使 CPU/游戏行为变化且无法等价修复：回退，不做「为时序改坏功能」
- 任何方案导致 125M TX 或 RGMII setup 劣化 >0.05 ns：放弃该方案

---

## 8. 本轮明确不做

| 项 | 原因 |
|---|---|
| HDMI 48kHz 音频链路 | 独立功能线，建议单开 P8：A 出 PCM → UDP → B `I_audio_left/right` + `I_audio_valid`，不与时序混做 |
| FAT32 文件系统 | 当前自定义 `YXVQ` 卡带目录够用，A 的资源与余量都紧 |
| 30×2 长跑 | 仍是未通过项，如实保留，不写成通过 |
| 上板 PHY / MDIO 实测 | 需解禁 bitgen |
| A 板 125M TX 的 +0.189 | 本轮只记录为瓶颈，不处理；单开任务 |

---

## 附：命令速查

```bash
# G0 基线
cd /d/yingxu-repo
python tools/yxem.py out/g3t/t.yxc --cosim --goldtrace out/g3t/gold.txt --maxinsn 50000
iverilog -g2005 -DCOSIM -o out/g3t/tb_yx8.vvp tb/tb_yx8_cosim.v src/user_source/hdl_source/yx8_cpu.v
vvp out/g3t/tb_yx8.vvp +prog=out/g3t/prog.hex +trace=out/g3t/rtl_base.txt \
    +maxret=50000 +maxcyc=400000
python tools/cosim_diff.py out/g3t/gold.txt out/g3t/rtl_base.txt

# 改 CPU 后复跑（换输出名，不覆盖历史日志）
vvp out/g3t/tb_yx8.vvp +prog=out/g3t/prog.hex +trace=out/g3t/rtl_p1.txt \
    +maxret=50000 +maxcyc=400000
python tools/cosim_diff.py out/g3t/gold.txt out/g3t/rtl_p1.txt

# TD（活树根，只到 route，不 bitgen）
# tools/td/a_vq_route.tcl，ANALYZE_ONLY=1 先预检，再正式 route
```