# 任务书 R2：P7-g3T 第二阶段（G0 放行 + B 板 blocked + A 板 flag_z）

- 文档编号：TASK_P7G3T_R2
- 签发日期：2026-12-16
- 取代：`docs/TASK_P7G3T_CLOSEOUT.md` 的 §1.5（G0 判据有误，见 §1）
- 基线：`D:\yingxu-repo`，分支 `p7g3t-timing`，HEAD `2cea13b`
- 起点工作区：`M tb/tb_yx8_cosim.v`（G0 修复，+11/−2）、`?? docs/TASK_P7G3T_CLOSEOUT.md`
- 本轮不做：bitgen、烧录、下载、15 小时长链、30×2 长跑

---

## 0. 上轮走到哪

| 项 | 状态 |
|---|---|
| G0 根因定位 | 完成：TB 取指比 SoC 少一级 |
| G0 修复 | 完成：`tb/tb_yx8_cosim.v` 加 `raddr_q` 打拍 |
| G0 逐指令对齐 | 完成：`COSIM: MATCH - 3887 instructions zero-diff` |
| G0 判据 "halted=1" | **判据本身写错**，见 §1 |
| 任务 A/B/C | 未启动 |

---

## 1. 勘误（先看这条，否则会一直卡住）

上一份任务书 §1.5 把 G0 的第二条判据写成 `vvp 输出 halted=1`。**这条是错的。**

依据：

1. `torture_gen.py` 生成的程序**不使用 HLT 指令**，它的退出路径是写 `SYS(0xF6)` 的 bit7：
   ```verilog
   if (daddr == 8'hF6 && dwdata[7]) sys_halt <= 1'b1;   // tb_yx8_cosim.v 写侧
   ```
   以及 `yxem.py` 侧：
   ```python
   if a == SYS:
       if v & 0x80: self.halted = True   # 热重启请求（模拟器：停机）
   ```
2. 轨迹末条 `435 51 3 75`（十进制）= `pc=435 op=0x33 a=0x03 b=0x4B` =
   `STR R3, [0x4B+X]`，与 `t.lst` 第 435 行 `33 03 4B | 463 STR R3, [0x4B+X]` 一致。
   该拍 `R3=0xAB`，地址 `0x4B + 0xAB = 0xF6`，写入值 `0xAB` 的 bit7=1 → 双方同时停机。
3. `TB-DONE` 打印的 `halted` 是 `dut.halted`（=`halted_r`，只在 `op==0x05` 置位），
   本程序根本不走这条，所以恒为 0，与是否正常结束无关。
4. RTL 比 gold 多 3 条（3890 vs 3887），是 `sys_halt` 到 `done` 的固定延迟窗口，
   且这 3 条与程序字逐条吻合：
   ```
   436 32 3 179 -> 0x20 0x03 0xB3 = ADDI R3, -77
   437 48 6 241 -> 0x30 0x06 0xF1 = LDR R6, [0xF1]
   438 18 1 7   -> 0x12 0x01 0x07 = SUB R1, R7
   ```
   与 `t.lst` 436/437/438 完全一致，**不是错位，也不是模拟器未建模的指令**。

结论：G0 事实上已经通过，上一轮的卡点是我给的判据写错，不是 YX2 没做完。

---

## 2. G0 放行判定（改后的判据）

四条同时满足才允许改 `yx8_cpu.v`：

| # | 判据 | 现状 |
|---|---|---|
| G0-A | `cosim_diff.py` 输出 `COSIM: MATCH - 3887 instructions zero-diff` | ✅ 已达成 |
| G0-B | 停机由 `SYS(0xF6)` 写 bit7 触发，`sys_halt=1`；`dut.halted=0` **不扣分** | 需在日志里补记 |
| G0-C | RTL 尾部多出的条数 ≤ 8，且多出的每条都能在 `t.lst` 同地址找到对应指令 | ✅ 3 条，已逐条对上 |
| G0-D | 取指口径与 SoC 一致：`raddr_q` 打拍 + 寄存读，共 2 拍 | ✅ 已改 |

**可选加固（推荐但不强制）**：把 TB 的 `done` 改成停机即生效，消除 3 条尾巴，
便于以后一套脚本对所有程序套用同一判据：

```verilog
// 现：wire done = sys_halt || halted || (ret >= maxret) || (cyc >= maxcyc);
// 改：在写侧检测到 SYS bit7 的同一拍把 done 拉高（或用 sys_halt 的组合旁路）
```

改与不改都要在文档里写明本次采用的是哪种口径。

**G0 放行后**：把 `tb/tb_yx8_cosim.v` 的这处修复单独提交（不要和 P1 改动混在一个提交里），
提交信息注明「测试基础设施：取指对齐 SoC 两级，不改 RTL 语义」。

---

## 3. 任务 A：B 板 RGMII RX hold —— 以 blocked 收口

不改 RTL、不重跑 B 板 TD，证据用 `out/p5td/timing_p7c_viol.rpt`。

### 3.1 必须产出的表

| 项 | 值 | 来源 |
|---|---|---|
| PHY 手册 RX tsetup / thold | **缺失** | RTL8211F-CG datasheet |
| RXD0/RXDLY strap 极性 | **缺失** | 同上 |
| SDC 当前值 | max +0.500 / min −0.400 | `timing_b.sdc` |
| 数据插入延时 | PAD 1.748 ns（INDEL=3） | TD route |
| 时钟插入延时 | 1.831 + 0.000 + 1.874 = 3.705 ns | TD route |
| Skew | 3.705 ns | `timing_p7c_viol.rpt` |
| Setup 余量 | +0.194 ns | 同上 |
| Hold 余量（TD 判据） | −2.564 ns，10 端点 | 同上 |
| 物理采样点 | 48.9%（INDEL=3），余量 1.75 ns | `rgmii_to_gmii.v` 三档实测 |

三档实测（直接引用 RTL 注释，不必重测）：

| TAP | 采样点 | 物理余量 | TD hold slack |
|---|---|---|---|
| INDEL=1 | 54.0% | 1.64 ns | −2.765 |
| **INDEL=3** | **48.9%** | **1.75 ns** | **−2.564** |
| INDEL=32 | 17.0% | 0.68 ns | −0.092 |

### 3.2 结论三句（原文照抄进文档）

1. TD 判据 `hold_slack = input_delay_min + data_path − (clk_latency + hold)` 要求
   「数据晚于捕获时钟到达」；本设计为让 IDDR 采样居中，故意「时钟晚于数据」，
   判据方向与物理余量相反。
2. 唯一能让 slack 变好的手段（INDEL=32）把采样点从 48.9% 推到 17.0%、余量降到 0.68 ns，
   属实质劣化，**禁止采用**。
3. `yx_b_phy_init` 上电即清扩展页 `0xd08` / `RXCR 0x15` bit3，PHY 侧无 ~2 ns 内部延时可用；
   缺 RTL8211F-CG 的 RGMII RX tsetup/thold 与 strap 极性两份数据，故记 **blocked**。

### 3.3 排除清单（逐条写「为什么不」）

`false_path`、删 IDDR、降 RGMII 速率、RGMII 改 GMII、无依据调 `set_input_delay`、
反向开 RXDLY —— 六条各一句理由。

### 3.4 旁证

跑一次 `tb_rgmii_loop`，确认 TAP=3 未变时接口仍逐字节 PASS，为 blocked 结论补功能侧证据。

---

## 4. 任务 B：A 板 `flag_z` 流水化（P1）

**前置：§2 四条全绿。**

### 4.1 范围

只动 `design_top_wrapper/u_cart/u_prog` RAM → `u_cart/u_cpu/flag_z_reg[0]`
（73.3 MHz，11 级：LUT5×7、LUT4×2、ADDER×2，Slack +0.170）。
不改 VQ、不改暂停通路、不改 `u_hw_inv` 其他逻辑。

### 4.2 四步改动（`src/user_source/hdl_source/yx8_cpu.v`）

1. `0x17` / `0x27`（CMP / CMPI）补 `alu_r = dif9[7:0]`。
   安全：两条 `we_reg=0`、`is_ldr=0`，`wb_data` 永不写回。
2. 新增译码：
   ```verilog
   wire fz_en = (op[7:4] == 4'h1)
             || ((op[7:4] == 4'h2) && (op[3:0] <= 4'h9))
             || (op == 8'h2C);
   ```
3. 新增打拍（复位清零，`exec_cyc` 拍加载）：
   ```verilog
   reg [7:0] alu_q;
   reg       fz_en_q;
   // exec_cyc: alu_q <= alu_r; fz_en_q <= fz_en;
   ```
4. 从 `exec_cyc` 块移除 `flag_z <= fz;`，改在 `S_WAIT`：
   ```verilog
   if (fz_en_q) flag_z <= (alu_q == 8'h00);
   ```

### 4.3 为什么不动周期语义

每条指令必经 `S_WAIT`（`exec_cyc=0`），`flag_z` 的消费者（`br_take` / `npc`）
只在下一个 `S_RUN` 读取 → 判零晚一拍对可观测行为无影响。

### 4.4 验证

| 项 | 判据 |
|---|---|
| `tb_yx8_cosim` + `out/g3t` torture | `COSIM: MATCH`，条数与 golden 一致 |
| `tb_cart_soc` | 现有卡带用例 `BADC0UNT=0` |
| 逻辑级数 | 11 → ≤9，记录新最差端点与级数拆解 |
| LUT | 增量 ≤300 |
| BRAM32K | 仍 4/16 |
| 未劣化 | `u_hw_inv` 其他路径不劣化；125M TX 与 RGMII setup 劣化 ≤0.05 ns |

### 4.5 判据口径（需用户确认，未确认前按原判据执行并如实记录）

A 板全局 SWNS 由 125M TX 的 +0.189 封顶，「全局 SWNS ≥ +0.25」不可达。建议改为：

- CPU 这条路径自身 slack **≥ +0.25**
- 全局 SWNS **≥ +0.189**
- 若全局 < +0.189，视为引入新瓶颈，必须给出新最差端点与逻辑级数

---

## 5. 任务 C：TD 复测与归档

- A 板：`ANALYZE_ONLY=1` 先预检，再 route；记录 SWNS / HWNS / STNS / 最差端点 /
  逻辑级数 / LUT / reg / BRAM9K / BRAM32K / DSP / IO，落 `out/atd_g3t/`。
- 同一网表**连跑两次 route**，两次 SWNS 必须逐位一致。
- 必检：`USR-8225 = 0`、`HDL-8007 = 0`。
  上一轮 A 板首次例化 sender 就是靠 TD 抓出 `acc` 多驱动，iverilog 静默放过。
- B 板不重跑，引用 `out/p5td/timing_p7c_viol.rpt` 并注明日期。

---

## 6. 验收

1. G0 四条（§2）齐，含 B/C 两条的日志证据
2. TB 修复单独一笔提交，未与 P1 混提
3. 任务 A：3.1 表 + 3.2 三句 + 3.3 六条排除 + `tb_rgmii_loop` 结果
4. 任务 B：cosim MATCH、卡带 PASS、级数下降、LUT/BRAM 达标、无新瓶颈
5. 任务 C：两次 route 一致，`USR-8225=0`、`HDL-8007=0`
6. 文档：新增 `docs/YX_ABOARD_P7G3T_20261216.md`，含勘误、G0 证据、blocked 表、
   P1 改法、TD 前后、残留风险
7. 提交：`p7g3t-timing`，全绿后 ff-only 合并 main 并推送

**红线**：不把未跑的写成通过；不用 blocked 掩盖该做的排查；不改 PASS 判据让测试变绿。

---

## 7. 护栏

- 不 bitgen、不烧录、不下载
- B 板 RTL、`IO_b.adc`、`timing_b*.sdc` 一行不改
- 不改暂停协议、视频包格式、credit 语义
- 不用 multicycle / false_path 掩盖真实组合路径
- 不新增时钟域；不动 `CREDIT_WIN`
- 长仿真后台跑、60 秒轮询、日志名唯一；判据只看 `VERDICT` / `GATE` / `TB-SUMMARY` / `COSIM`
- 仓库只收源码 + 文档；`*.enc.v` 不入库；推送前做密钥扫描

---

## 8. 停止条件

- G0-A 复跑不再 MATCH：停止，回查 TB 改动
- P1 使 CPU/游戏行为变化且无法等价修复：回退
- 任何方案使 125M TX 或 RGMII setup 劣化 >0.05 ns：放弃该方案
- 若发现 torture 用了 RTL 未实现的指令：停止报告，另立任务补指令

---

## 9. 本轮明确不做

| 项 | 原因 |
|---|---|
| HDMI 48kHz 音频 | 独立功能线，建议单开 P8 |
| FAT32 | 自定义 `YXVQ` 卡带目录够用，A 资源与余量都紧 |
| 30×2 长跑 | 仍未通过，如实保留 |
| 上板 PHY / MDIO 实测 | 需解禁 bitgen |
| A 板 125M TX 的 +0.189 | 只记录为瓶颈，单开任务 |

---

## 附：命令速查

```bash
cd /d/yingxu-repo

# G0 复跑
python tools/yxem.py out/g3t/t.yxc --cosim --goldtrace out/g3t/gold.txt --maxinsn 50000
iverilog -g2005 -DCOSIM -o out/g3t/tb_yx8.vvp tb/tb_yx8_cosim.v \
    src/user_source/hdl_source/yx8_cpu.v
vvp out/g3t/tb_yx8.vvp +prog=out/g3t/prog.hex +trace=out/g3t/rtl_g0.txt \
    +maxret=50000 +maxcyc=400000
python tools/cosim_diff.py out/g3t/gold.txt out/g3t/rtl_g0.txt

# P1 后复跑（换输出名，不覆盖历史日志）
vvp out/g3t/tb_yx8.vvp +prog=out/g3t/prog.hex +trace=out/g3t/rtl_p1.txt \
    +maxret=50000 +maxcyc=400000
python tools/cosim_diff.py out/g3t/gold.txt out/g3t/rtl_p1.txt
```

注：`iverilog` 必须带 `-DCOSIM`，否则 `dbg_*`（在 `ifdef COSIM` 内）绑不上，
报 `Unable to bind wire/reg/memory 'dut.dbg_valid'`。

轨迹文件是**十进制**打印：`435 51 3 75` = `pc=435 op=0x33 a=0x03 b=0x4B`，
对照 `t.lst` 时注意换算，别当成十六进制读。