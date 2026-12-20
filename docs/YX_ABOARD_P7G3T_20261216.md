# P7-g3T：B 板 RGMII RX hold 收口 + A 板 flag_z 路径流水化（2026-12-16）

- 分支：`p7g3t-timing`（基于 main `2cea13b`）
- 路线：`docs/TASK_P7G3T_CLOSEOUT.md` → `docs/TASK_P7G3T_R2.md`（R2 更正了 G0 判据）
- 本轮不 bitgen、不烧录、不下载、不跑 15 小时长链与 30×2

---

## 0. 勘误：G0 的第二条判据写错了

上一份任务书把 G0 判据写成「`vvp` 输出 `halted=1`」。**这条是错的**，本轮已按 R2 更正。

理由：

1. `torture_gen.py` 生成的程序不使用 `HLT`，停机路径是写 `SYS(0xF6)` 的 bit7：
   `tb_yx8_cosim.v:80` 侧 `if (daddr == 8'hF6 && dwdata[7]) sys_halt <= 1'b1;`，
   `yxem.py` 侧 `if a == SYS: if v & 0x80: self.halted = True`。
2. `TB-DONE` 打印的 `halted` 是 `dut.halted`（=`halted_r`，只在 `op==0x05` 置位），
   本程序根本不走这条，所以恒 0 与是否正常结束无关。
3. RTL 比金标多 3 条（3890 vs 3887）是 `sys_halt` 到 `done` 的固定延迟窗口，
   且 3 条与程序字逐条吻合（见 §1.3），不是错位。

**本轮采用的 G0 口径**：`COSIM: MATCH` + `sys_halt=1` + 尾部多余 ≤8 条且逐条可对 +
两级取指。未采用「把轨迹打印门控到停机前」的加固——实测该做法会把最后一条有效
指令也挡掉（3886 < 3887），属于改判据凑绿，已回退。

---

## 1. G0：基线 cosim 门槛（已通过）

### 1.1 四条判据

| # | 判据 | 结果 |
|---|---|---|
| G0-A | `cosim_diff.py` 输出 `COSIM: MATCH - 3887 instructions zero-diff` | **PASS** |
| G0-B | 停机由 `SYS(0xF6)` 写 bit7 触发，`sys_halt=1`；`dut.halted=0` 不扣分 | **PASS**（`TB-DONE ret=3890 cyc=8878 halted=0 sys_halt=1`） |
| G0-C | RTL 尾部多出 ≤8 条，且每条能在 `t.lst` 同地址找到 | **PASS**（3 条） |
| G0-D | 取指口径与 SoC 一致：`raddr_q` 打拍 + 寄存读，共 2 拍 | **PASS** |

### 1.2 根因：TB 取指比 SoC 少一级

`tb/tb_yx8_cosim.v` 原为单级取指：

```verilog
always @(posedge clk) instr_r <= prom[next_pc[9:0]];
```

而 `yx8_cart_soc.v:446-450` 是两级（注释原文“总延迟确定 2 拍（与 CPU 的 `S_WAIT` 对齐）”）：

```verilog
reg [9:0] raddr_q;
always @(posedge pix_clk) raddr_q <= b_raddr;
// BRAM: .addrb(raddr_q) / .doutb(instr_r)
```

后果：CPU 每条指令都读到**下一条**。`JMP L0` 是双字指令（`50 16 00` + `00 00 00`），
单级取指时第二字在 `S_F2` 已被冲成后续指令 `0x26058C`，于是
`npc = {0x05, 0x16} = 0x0516`，再被 `pc_r <= npc & 16'h03FF` 掩成 278，而正确目标是 22。
稳态同样整体错位一字（`S_RUN pc=278` 实际看到 `prom[279]`）。

修复：TB 加 `raddr_q` 一级，与 SoC 同口径。**未改 `yx8_cpu.v` 任何字符**。

### 1.3 尾部 3 条与 `t.lst` 对照

| RTL 轨迹（十进制） | 换算 | `t.lst` |
|---|---|---|
| `436 32 3 179` | `op=0x20 A=0x03 B=0xB3` | 436: `ADDI R3, -77` |
| `437 48 6 241` | `op=0x30 A=0x06 B=0xF1` | 437: `LDR R6, [0xF1]` |
| `438 18 1 7` | `op=0x12 A=0x01 B=0x07` | 438: `SUB R1, R7` |

末条有效退休为 `435 51 3 75` = `op=0x33 STR R3,[0x4B+X]`，该拍 `R3=0xAB`，
地址 `0x4B+0xAB=0xF6`，写入值 bit7=1 → 双方同时停机。

### 1.4 提交

`1d802ba test(sim): 取指对齐 SoC 两级（raddr_q 打拍 + 寄存读），不改 RTL 语义`
——按 R2 §2 要求单独成笔，未与 P1 混提。

---

## 2. 任务 A：B 板 RGMII RX hold —— **blocked**

不改 B 板 RTL、不重跑 B 板 TD。证据：`out/p5td/timing_p7c_viol.rpt`（2026-12-02 route）。

### 2.1 对照表

| 项 | 值 | 来源 |
|---|---|---|
| PHY 手册 RX tsetup / thold | **缺失** | RTL8211F-CG datasheet（未获取） |
| RXD0/RXDLY strap 极性 | **缺失** | 同上 |
| SDC 当前值 | max +0.500 / min −0.400 | `timing_b.sdc` §3.1 |
| 数据插入延时（实测） | PAD 1.748 ns（INDEL=3） | TD route |
| 时钟插入延时（实测） | 1.831 + 0.000 + 1.874 = 3.705 ns | TD route |
| Skew | 3.705 ns | `timing_p7c_viol.rpt` |
| Setup 余量 | +0.194 ns | 同上 |
| Hold 余量（TD 判据） | −2.564 ns，10 端点 | 同上 |
| 物理采样点 | 48.9%（INDEL=3），余量 1.75 ns | `rgmii_to_gmii.v` 三档实测注释 |

三档实测（`src/rgmii_to_gmii.v` 注释记录，非本轮重测）：

| TAP | 采样点 | 物理余量 | TD hold slack |
|---|---|---|---|
| INDEL=1 | 54.0% | 1.64 ns | −2.765 |
| **INDEL=3** | **48.9%** | **1.75 ns** | **−2.564** |
| INDEL=32 | 17.0% | 0.68 ns | −0.092 |

### 2.2 结论三句

1. TD 判据 `hold_slack = input_delay_min + data_path − (clk_latency + hold)` 要求
   「数据晚于捕获时钟到达」；本设计为让 IDDR 采样居中，故意「时钟晚于数据」，
   判据方向与物理余量相反。
2. 唯一能让 slack 变好的手段（INDEL=32）把采样点从 48.9% 推到 17.0%、余量降到 0.68 ns，
   属实质劣化，**禁止采用**。
3. `yx_b_phy_init` 上电即清扩展页 `0xd08` / `RXCR 0x15` bit3，PHY 侧无 ~2 ns 内部延时可用；
   缺 RTL8211F-CG 的 RGMII RX tsetup/thold 与 strap 极性两份数据，故记 **blocked**。

### 2.3 排除清单

| 方案 | 为什么不 |
|---|---|
| `false_path` | 掩盖真实采样关系，板上会间歇性错包 |
| 删 IDDR | 破坏 DDR 采样语义，等于放弃下半拍数据 |
| 降 RGMII 速率 | 降低接口速率，违反护栏 |
| RGMII 改 GMII | 改变接口定义、占用更多引脚，违反护栏 |
| 无依据调 `set_input_delay` | 缺 PHY 手册/走线支撑，属把违例“调绿” |
| 反向开 RXDLY | 采样点 4.63 ns > 4 ns 眼宽，直接采到下一位 |

### 2.4 功能侧旁证

`tb_rgmii_loop`（TAP=3 未变）：

```
RGMII exp_n=116 out_idx=116 errs=0 rxer_last=0
TB-SUMMARY: ALL PASS
```

---

## 3. 任务 B：A 板 `flag_z` 路径流水化（P1）

### 3.1 目标路径

`design_top_wrapper/u_cart/u_prog` RAM → `u_cart/u_cpu/flag_z_reg[0]`，
73.3 MHz，11 级（LUT5×7、LUT4×2、ADDER×2），原 Slack +0.170 ns。

### 3.2 改法（R2 §4.2 四步，只动判零，不动周期语义）

1. `0x17` / `0x27`（CMP/CMPI）补 `alu_r = dif9[7:0]`，并统一写
   `fz = (alu_r==8'h00); fn = alu_r[7]`。这两条 `we_reg=0`、`is_ldr=0`，
   `wb_data` 永不写回，补 `alu_r` 无副作用，只是让「判零 = alu_r 是否为 0」对全部
   会改零标志的指令成立。
2. 新增译码：
   ```verilog
   wire fz_en = (op[7:4] == 4'h1)
             || ((op[7:4] == 4'h2) && (op[3:0] <= 4'h9))
             || (op == 8'h2C);
   ```
3. 新增打拍（复位清零，`exec_cyc` 拍加载）：`alu_q <= alu_r; fz_en_q <= fz_en;`
4. 从 `exec_cyc` 块移除 `flag_z <= fz;`，改在 `S_WAIT`：
   ```verilog
   if (fz_en_q) flag_z <= (alu_q == 8'h00);
   ```

### 3.3 为什么不动周期语义

每条指令都必经 `S_WAIT`（该拍 `exec_cyc=0`，不写回），而 `flag_z` 的消费者
（`br_take` / `npc`）只在下一个 `S_RUN` 读取。判零晚一拍，在任何可观测点之前完成。

### 3.4 验证

| 项 | 结果 |
|---|---|
| `tb_yx8_cosim` + `out/g3t` torture | **`COSIM: MATCH - 3887 instructions zero-diff`**（改前改后同一条数） |
| `tb_cart_soc`（pong） | **`PONG PASS`**，`commits=5993 loaded=1 up_done=1 magic=59584341`，与基线版 CPU 逐项相同 |
| 逻辑级数 / LUT / BRAM | 见 §4 |

### 3.5 `tb_cart_soc` 的两处测试基础设施修复

该 TB 长期跑不起来（基线 CPU 同样 `commits=0 loaded=0 lstate=0`），与 P1 无关：

1. **SoC 新增端口未接**：`yx8_cart_soc.v` 的 `reload` / `test_mode` 是输入，
   TB 一直悬空为 X → `else if (reload)` 恒 X，loader 永远停在 `L_IDLE`。
   已显式接 `reload=0`、`test_mode=0`。
2. **仿真窗口短于上电复位**：`por_cnt` 在 `sys_clk`(50M) 数到 999_999，POR = 20 ms，
   而 TB 上限只有 4 ms。已放到 40 ms（2 × POR）。

---

## 4. 任务 C：A 板 TD 复测

### 4.1 前置：发现仓库与活树存在版本漂移（重要）

本轮做 A 板 TD 预检时连续踩到两个**既有**构建缺陷，都不是 P1 引入：

1. `yx8_cart_soc` 报 `module 'yx8_cpu' does not have a parameter named ENABLE_YX81`。
   原因是活树 `src/` 是 Nov-8 的旧快照，而仓库是 Nov-23 之后的版本；
   两侧 `yx8_cart_soc.v` / `yx8_cpu.v` 属不同世代（旧版带 YX81 扩展）。
2. 对齐后 `yx_a_vq_top.v` 报 `cannot find port 'dbg_fast_ok'` 等 4 条。
   追到 `466be39`（P7-e）：该提交给 `yx_a_vq_top` 加了
   `.dbg_fast_ok/.dbg_fast_broken/.dbg_multi_state/.dbg_multi_div` 四个**空连接**，
   却从未给 `yx_a_vq_player` 加同名端口——**仓库自 P7-e 起就无法构建 A 板 TD**。
   这 4 条都是未连接的调试残留，已删除（不影响任何功能）。

> 由此推论：P7-e 之后记录的 A 板 TD 数字（含 P7-g2b 的 LUT 13,803 / SWNS +0.170）
> 产自当时漂移的活树，**不宜直接作为本轮 before 基线**。本轮改为在统一的
> repo 源码集下重新测 before（HEAD CPU）与 after（P1 CPU）。

### 4.2 结果

统一 repo 源码集、同一 `a_vq_route.tcl`（route only，不 bitgen）。基线 = HEAD 版 CPU，
after = P1 版 CPU。日志：`out/atd_g3t/{10_route_base,11_route_p1,12_route_p1_rerun,13_route_base_repeat}.log`。

| 项 | 基线（HEAD CPU） | P1（flag_z 流水） |
|---|---|---|
| 全局 SWNS | **−0.012 ns**（1 处违例） | **0.000 ns**（无违例） |
| 全局 HWNS | 0.000 ns | 0.000 ns |
| 违例端点 | 1（`u_vq/u_sender/frag_cnt → launched_shadow`，125M TX，9 级 LUT5×5+ADDER×4） | 0 |
| 73.3M 域最差路径 | +0.521 ns | +0.592 ns |
| LUT | 12,373（63.13%） | 12,351（63.02%，**−22**） |
| REG | 6,821 | 6,808（−13） |
| BRAM32K | 4 / 16 | 4 / 16 |
| BRAM9K | 27 | 27 |
| IO | 124 | 124 |
| `USR-8225` / `HDL-8007` | 0 / 0 | 0 / 0 |

**确定性与重复性**：P1 版连跑两次 route，两次 `report_timing_summary` 的路径 slack
逐条相同（`diff` 无差异）。

**关于 `flag_z` 端点本身**：基线报告里仍有含 `flag_z_reg` 网名的路径（1.011 ns / 10 级，
端点为 `u_cpu/wb_data[7]`）；P1 后整份报告（140 条）中**不再出现 `flag_z` 网名**，
说明该锥体已退出该域最差路径集合（域内最差 +0.592 ns）。

> **⚠ 勘误（2026-12-17，见 §4.3.2 / §4.4.5）**：下文「结构上判零链由……变为……」与
> 「本轮可确证的收益是：LUT −22、REG −13」**已被证伪**。R3 实测：不加 keep 时综合把
> `alu_q` retiming 吸收（route 后 `*alu_q*` 命中 0），两级流水在硬件里并不存在；
> 加 keep 后 LUT 反而回到 12,495（比基线 +122）。故 −22 来自 `alu_q` 被吸收后的逻辑复用，
> **不是**判零链变短，也不能表述为「摘除了 2 级归约」。
> 以下原文保留仅作过程记录，不得作为结论引用。

~~结构上判零链由「ALU → 8 位归约 → `flag_z`」变为「`alu_q` 寄存 → 1 级 LUT → `flag_z`」，
原 11 级组合链上的 2 级归约已摘除。~~（已证伪，见上方勘误）

**归因声明（必须如实）**：全局由 −0.012 变为 0.000 **不能全部归功于 P1**。基线那条
唯一违例在 `u_vq/u_sender`（125M TX），不在本轮改动范围内；它在本轮基线里只剩
−0.012 ns，属布局扰动量级。~~本轮可确证的收益是：LUT −22、REG −13、
`flag_z` 锥体退出最差路径表、功能完全不（cosim + 卡带双证）。~~
→ **更正**：本轮可确证的只有「功能不变（cosim + 卡带双证）」与「`flag_z` 锥体退出该域
最差路径表」；LUT/REG 的减少不可归因于本改动（见 §4.3.2）。

---

## 4.3 路径级对账（R3）

### 4.3.1 方法：TD 按端点报告

`get_pins -hier -filter {name =~ ...}` 在本版 TD **不可用**（静默返回 0）；
`get_pins -hier <通配>` 可用。`report_timing -max_paths` 不是合法选项（USR-8011），
`report_timing -to <pin> -file` 可用。探针已并入 `tools/td/a_vq_route.tcl`
（`PATH_RPT=<tag>`，仅在设置时执行，不影响正式流程）。

### 4.3.2 实测结果：`alu_q` 被综合吸收

| 网表 | `*alu_q*` 引脚数 | `*flag_z*` 引脚数 |
|---|---|---|
| P1（无 keep）route 后 | **0** | 64 |
| P1（加 keep）route 后 | **132** | **0** |
| elaborate 阶段（P1） | 305 | 37 |

**结论（R3 §2.1 第三种可能成立）**：不加属性时综合把 `alu_q` retiming 掉，
`alu_q <= alu_r` 与 `flag_z <= (alu_q==0)` 被合并回单级——**P1 的流水在硬件里并不存在**。
因此 §4.2 里「LUT −22、flag_z 退出最差表」不能被当作本改动的因果收益。

加 `(* keep = "true", preserve = "true" *)` 后 `alu_q` 存活（132 引脚），
但 `flag_z` 网名同时消失（端点被进一步改名/吸收），P-1 端点仍无法按名定位。

### 4.3.3 判据结论（逐条）

| 判据 | 结论 |
|---|---|
| R3-A P-1 在两份网表都抓到并给出 slack/级数/Delay | **未达成**：base 与 p1 都未产出可用的 P-1 报告（base 的 64 个 `flag_z` 引脚因通配写法错误未出报告；p1 无 keep 时 `alu_q` 不存在，有 keep 时 `flag_z` 不存在） |
| R3-B P1 的 P-1 级数 ≤9 | **未测到**（端点不可定位），不能声明达标 |
| R3-C P1 的 P-1 slack ≥ +0.25 | **未测到**，同上；不得用全局 SWNS 替代 |
| R3-D P-2/P-3 至少各一份 | **部分**：`wb_data[7]` 端点已定位（96 个引脚）但未出报告；P-3 的前提（`alu_q`）在不加 keep 时不存在 |
| R3-E 抓不到时给等价路径并说明 | **部分**：等价说明已给（见 4.3.2），但等价路径的量化 slack/级数仍缺 |

### 4.3.4 三种构建的全局对照（同一 repo 源码集）

| 项 | 基线 HEAD CPU | P1 无 keep | P1 加 keep |
|---|---|---|---|
| SWNS / HWNS | −0.012 / 0.000 | 0.000 / 0.000 | 0.000 / 0.000 |
| LUT | 12,373 | 12,351 | **12,495**（+122 vs 基线） |
| REG | 6,821 | 6,808 | 6,832 |
| BRAM32K | 4/16 | 4/16 | 4/16 |

加 keep 使 LUT 回到 12,495（比基线多 122），说明「−22」确实来自 `alu_q` 被吸收带来的逻辑复用，
而不是判零链变短。

### 4.3.5 §2 三个疑点

1. **`flag_z`/`alu_q` 网名消失**：`alu_q` 消失 = 被 retiming 吸收（已坐实，见 4.3.2）；
   `flag_z` 在加 keep 后消失 = 改名/再吸收。**不是**「P1 收益落进硬件」。
2. **`u_cpu` 命中 38→60**：与 `flag_z` 锥体被吸收后网名重排一致（同一批路径换了名字、
   被更多条最差路径引用），不代表 CPU 域路径绝对变多；最差那条 slack 反而略好（+0.592）。
3. **125M TX 口径**：R2 §5 的 `+0.189` 是 **P7-g2b 时期漂移活树**的历史值；
   R3 基线（统一 repo 源码集）里 125M TX 是 `−0.012`（唯一违例）。
   两套数字不可混引：**以本轮统一源码集实测为准**。

### 4.3.6 结论与建议

- **P1 的收益未落进硬件**：综合会把它 retiming 回原样。要真正缩短该路径，需要
  让两级之间存在综合无法跨越的边界（例如把判零结果寄存进独立的标志寄存器组，
  或在 `alu_q` 与消费者之间引入 `S_WAIT` 专用的使能/多路结构），并再用 keep 钉住。
- `(* keep *)` 版本功能不变（cosim MATCH、卡带 PONG PASS）、无违例，但 LUT +122，
  且端点仍不可按名定位——**当前不建议把它当成时序改进合入主线**，仅作为可观测性手段保留在分支记录中。
- 路径级量化未完成，**R3-B/R3-C 不得声明达标**。

---

## 4.4 R4：测量修正与 keep 版量化

### 4.4.1 测量方法修正（R3 探针有 bug）

R3 用 `regexp {\.d\[[01]\]$}` 过滤端点，**按推测的后缀匹配，把候选过滤成 0**。
R4 改为：先完整打印 `get_pins -hier` 的原始返回，再对**每个原始 pin** 试
`report_timing -to`，成功的留下、失败的删除。

修正后的实测：

| 网表 | `*flag_z*` | `*alu_q*` | `*wb_data*` 含 `[7]` |
|---|---|---|---|
| 基线 HEAD CPU（route 后） | 64 | —（未引入） | 有 |
| P1 + keep(alu_q) | **0** | 132 | 1536 |
| P1 + keep(alu_q) + keep(flag_z/c/n) | **0** | 132 | — |

### 4.4.2 §3 触发：钉住标志寄存器组

按 §3.2 只加属性、不改逻辑：

```verilog
(* keep = "true", preserve = "true" *) reg flag_z, flag_c, flag_n;
```

| 项 | 结果 |
|---|---|
| `tb_yx8_cosim` | **`COSIM: MATCH - 3887 instructions zero-diff`** |
| `tb_cart_soc`(pong) | **`PONG PASS`** |
| LUT | **12,482**（基线 12,373，+109 ≤ +300 ✓） |
| REG | 6,823 |
| BRAM32K / BRAM9K / IO | 4/16 · 27 · 124（不变） |
| 全局 SWNS / HWNS | **0.000 / 0.000，0 违例** |
| USR-8225 / HDL-8007 | 0 / 0 |

### 4.4.3 R4 判据

| 判据 | 结论 |
|---|---|
| R4-A P-1 在 base 与 keep 版都有 slack/级数/Delay | **未达成**：keep 版 `*flag_z*` 命中 0，P-1 端点不存在 |
| R4-B keep 版 P-1 级数 ≤9 | **未测到**，不声明 |
| R4-C keep 版 P-1 slack ≥ +0.25 | **未测到**，不声明 |
| R4-D keep 版 73.3M 域最差不劣于基线 +0.521 | **PASS**：+0.686（`U_video_source_test/S_x_reg[1]` → `U_sprite/bm_row_r_reg[13]`） |
| R4-E 全局 SWNS ≥0、HWNS ≥0、0 违例 | **PASS**：0.000 / 0.000 / 0 违例 |

**结论（按 §3.4 停止）**：即便同时 keep `alu_q` 与 `flag_z/c/n`，综合后网表里仍无
`flag_z`——该标志被复制传播进 `br_take` 组合锥，寄存器实体被消除。
**P-1 的路径级 slack/级数无法量化，R4-B/R4-C 不得声明达标。**
按 §3.4 不追加 `dont_touch` 等更强约束。

### 4.4.4 三套构建最终对照

| 项 | 基线 | P1 无 keep | P1 双 keep（当前） |
|---|---|---|---|
| SWNS / HWNS | −0.012 / 0.000 | 0.000 / 0.000 | 0.000 / 0.000 |
| 73.3M 域最差 | +0.521 | +0.592 | **+0.686** |
| LUT | 12,373 | 12,351 | **12,482（+109）** |
| REG | 6,821 | 6,808 | 6,823 |
| flag_z 引脚 | 64 | 0 | 0 |

### 4.4.5 收口决策：双 keep 版为 P7-g3T 最终构建（2026-12-17）

**决定**：保留「`alu_q` + `flag_z/c/n` 双 keep」版本（`54f6eac`）作为本轮最终构建，不回退。

**理由（按优先级）**：

1. **73.3M 域余量三种构建中最好**：+0.686 ns，优于基线 +0.521 与 P1 无 keep 的 +0.592。
2. **全局 0 违例**：SWNS 0.000 / HWNS 0.000，`USR-8225=0`、`HDL-8007=0`。
3. **功能双证不变**：`COSIM: MATCH - 3887 zero-diff`、`tb_cart_soc(pong) PONG PASS`。
4. **资源在预算内**：LUT 12,482（基线 12,373，+109 ≤ +300），BRAM32K 仍 4/16。

**必须同时承认的局限**：

- 上述收益**不能归因为「判零链缩短」**。综合会把 `alu_q` retiming、把 `flag_z` 复制传播进
  `br_take` 组合锥；即便双 keep，`*flag_z*` 在网表里仍为 0。
- 因此 **P-1 的路径级 slack/级数始终未量化**，R3-B/R3-C、R4-B/R4-C 均未达成，
  本文件不得宣称「N 级降 N 级」。
- 73.3M 域 +0.686 与基线 +0.521 的差异，只能表述为「当前构建在该域的最差路径余量」，
  不能表述为「P1 改动带来的改善」。

**保留的代价与意义**：

- 代价：相对基线 +109 LUT，换一个无法单独归因的余量改善。
- 意义：`alu_q` 与三个标志被钉住后，该结构在网表中真实存在（132 + 132 引脚），
  后续若要重做这条路径（例如改独立标志总线），有可观测的基线可比；否则改动会被
  综合静默撤掉而无从发现——这正是本轮最重要的方法学结论。

**后续若要真正缩短该路径**：不能靠继续加属性，需要让判零处在一个综合无法跨越的边界上
（例如把 `{n,c,z}` 写进一条独立的多 bit 标志总线寄存器，让 `br_take` 读总线位，
消除 1 bit 寄存器被复制传播的动机）。本轮不做，留作新任务。

---

## 4.5 R5：闭环量化尝试与瓶颈归属

### 4.5.1 任务 A：P1 两段链 —— 结论「不可量化」

按 R5 §1 尝试对 C-1（`alu_q.q` → 判零锥）与 C-2（→ `pc_r.d`）分别出报告。
三路方法全部失败，如实记录：

| 方法 | 结果 |
|---|---|
| `report_timing -from <alu_q q 脚> -file` | 返回 rc=0、文件 842,790 B，但**内容是全量 `report_timing_summary`**；两份不同 `-from`/`-to` 的报告 **md5 完全相同**（`ec64b960…`），说明本版 TD **忽略 `-from/-to` 过滤** |
| `report_timing -to <pc_r.d>` | 同上，同样被忽略 |
| 解析 summary 全文找 `u_cpu` | 仅 3 处，且都属于**同一跨域路径**：`u_vq/u_afifo/…clkb → u_cpu/flag_n_reg_syn_171.mi[0]`，Slack **+0.467 ns**、Data Path Delay 7.390 ns（125M 域，非 73.3M 域） |

**R5-A3 结论**：C-1/C-2 的路径级 slack 与级数**不可量化**。已尝试 `-from`、`-to`、
全文解析三种方法；失败原因是本版 TD 的 `report_timing` 不支持端点过滤（`-max_paths`
非法、`-filter` 不可用、`-from/-to` 被忽略），只能输出每域前 10 条。
**不用全局数字替代**，也不声明 P1 的级数收益。

顺带得到的一个真实数据点：`flag_n_reg` 在双 keep 版网表里**存在**（说明 keep 对
`flag_n` 生效），其最差路径 slack +0.467 ns、无违例。

### 4.5.2 任务 B：73.3M 域前 10 条归属

来源 `out/atd_g3t/timing_r4_flagkeep.rpt`（每域前 10 条）：

| 归属 | 条数 | 最差 slack |
|---|---|---|
| `U_video_source_test` → `U_sprite` | **10 / 10** | **+0.686** |
| 含 `u_cpu` | **0** | — |
| 含 `u_cart` | **0** | — |
| 其他 | **0** | — |

- **R5-B2**：`u_cpu` **不在** 73.3M 域前 10 条内。
- **R5-B3**：**CPU 已非该域瓶颈**。边界：该结论只覆盖每域前 10 条（TD 报告上限），
  不是全量统计；但结合「全局 0 违例、该域最差 +0.686」，足以说明 CPU 不再决定该域时序。
- 当前该域瓶颈是 sprite 渲染的加法链（`U_sprite/ovl_*`，11 级、ADDER×5），
  属渲染通路，不在 P7-g3T 范围。

---

## 5. 残留风险

- B 板 hold 的 blocked 结论依赖两份缺失的 PHY 数据；拿到 RTL8211F-CG datasheet 后
  应复核 tsetup/thold，并考虑用 PLL 相移时钟做捕捉（需新增时钟域，本轮禁止）。
- A 板 125M TX：P7-g2b 时期漂移活树记的是 +0.189，本轮统一源码集实测为 −0.012（唯一违例），两套口径不可混引。
- `tb_cart_soc` 的两处修复属测试基础设施，历史卡带回归结论需以此为准重新解读。
- 30×2 长稳仍未通过，本轮未跑。
---

## 6. 总交割（P7-g3T，可对外引用）

1. **起点**：A 板「LUT 13,803 / SWNS +0.170」是**漂移活树**的历史值，**已作废**。
   统一 repo 源码集实测起点为 **LUT 12,373 / SWNS −0.012**（1 处违例，125M TX
   的 `u_sender/frag_cnt → launched_shadow`）。

2. **做了什么**（五笔）：G0 修取指（`1d802ba`）、修 `yx_a_vq_top` 4 条空连接
   （`f7b7a91`）、修 `tb_cart_soc` 两处失效（`6b2da88`）、P1 判零下移（`bca4900`）、
   双 keep 属性（`54f6eac`）。

3. **最终状态**（P7-g3T 收口时点，即 `9c4f428`）：SWNS/HWNS **0.000 / 0.000、0 违例**；
   LUT **12,482**（+109）；REG 6,823；BRAM32K **4/16**；BRAM9K 27；DSP 3；IO 124；
   73.3M 域最差 **+0.686**；`USR-8225=0`、`HDL-8007=0`；
   功能 `COSIM: MATCH 3887` + `PONG PASS`。
   > **P8 之后已变化**：A 板 LUT 13,000（+518）、SWNS +0.103、HWNS +0.022、
   > 全局最差域转为 125M TX。引用 A 板当前数字请用 §7.4，不要用本节。

4. **证伪记录**：`bca4900` 的「11 级降 2 级、LUT −22」**已证伪**——综合把 `alu_q`
   retiming 吸收（route 后 `*alu_q*` 0 引脚），−22 来自逻辑复用而非判零链变短。
   证据见 §4.3.2 / §4.4.1。

5. **未达成项**：P1 的 P-1 路径级 slack/级数**始终未量化**（R3-B/C、R4-B/C、R5-A3）；
   B 板 RGMII RX hold **blocked**（缺 RTL8211F-CG 的 RX tsetup/thold 与
   RXD0/RXDLY strap 极性两份数据）。

6. **方法学结论（最重要）**：**只加逻辑、不打综合属性，TD 会把整级流水 retiming 掉**。
   本轮为此白跑一轮（`bca4900`）。后续任何「拆链」改动，必须先用
   `get_pins -hier <通配>` 确认新寄存器在 **route 之后**仍存在（`*alu_q*` 从 305 → 0
   就是反例），否则改动等于没做。另：本版 TD 的 `report_timing` 不支持端点过滤
   （`-max_paths` 非法、`-filter` 不可用、`-from/-to` 被忽略），路径级量化只能靠
   `get_pins` 存在性 + 每域前 10 条，做不了任意起止点的精确测量。

**仍未通过**：30×2 长稳**依然未通过**，本轮未跑；未 bitgen、未烧录。

---

## 7. P8 起点：HDMI 音频链路（B 板出声）

分支 `p8-hdmi-audio`（基于 `9c4f428`）。任务书 `docs/TASK_P8_HDMI_AUDIO.md`。

### 7.1 ACR 公式核对（P8 §3.4 的强制前置，已结论：无冲突）

既有 `audio_arc_calculate#(.ACR_N(6144))` 的内部假设：

```
AUDIO_DIV = ACR_N >> 7 = 6144 >> 7 = 48   // 每 48 个 audio_valid 样本发一次 ACR
CTS       = 自上次 ACR 起累计的像素时钟数 ≈ 73_333
```

任务书 §3.4 提醒「`AUDIO_DIV=48` 与『每 128 样本』不符，不许照抄」。核对结果：

- HDMI 1.4 里的 **128 是 N 的定义**：`N = 128 × fs[kHz] = 128 × 48 = 6144`，
  **不是** ACR 的发包间隔。
- 接收端换算：`f_audio = f_s × N / (128 × CTS)`。
  - `CTS = 73_333` → `73_333_333 × 6144 / (128 × 73_333)` = **48,000 Hz**（精确）
  - 若误按「每 128 样本测 CTS」取 `195_555` → 算出 **18,000 Hz**（错）
- 结论：`AUDIO_DIV=48`（1 ms 发一次 ACR）与 `N=6144 / CTS≈73_333` **自洽**，
  既有模块假设正确，可照用。**F-6 的期望值确认为 `O_acr_cts ≈ 73_333`、`O_acr_n = 6144`。**

### 7.2 实施顺序（按任务书 §2，前阶段不过不进下一阶段）

| 阶段 | 内容 | 状态 |
|---|---|---|
| P8-a | `yx_a_audio_tx.v`（攒 16 样本 → UDP 5003，包长 100B）+ `tb_a_audio_tx` | 完成 |
| P8-b | `yx_b_audio_rx.v`（5003 实例 + 解包 + 跨时钟 FIFO + 水位） | 完成 |
| P8-c | 端到端逐样本比对（F-5，硬指标） | 完成 |
| P8-d | B 顶层接线 + ACR 实例 | 完成 |
| P8-e | TD A/B route + 文档 + 提交 | 完成 |
| P8-f | A 侧 GMII 三路仲裁接线（控制 > 音频 > 视频） | 完成（见 §7.4） |

### 7.3 P8 实施结果（P8-a ~ P8-e）

| 阶段 | 交付 | 判据 |
|---|---|---|
| P8-a | `yx_a_audio_tx.v` + `tb_a_audio_tx.v`（`36ad272`） | **F-1 PASS**：1024→64 包/6400B/`errs=0`；1000→62 包无半包 |
| P8-b | `yx_b_audio_rx.v` + `tb_b_audio_rx.v`（`44eeaed`） | **F-3 PASS** `got=64 pkts=4 under=5 over=0 bad=0 errs=0`；**F-4a** `over=41458` 不断流；**F-4b** `under=84` 不断流 |
| P8-c | 端到端（A 打包→GMII→B 解包） | **F-5 PASS**：`nsmp=1008 → pkts=63 → got=1008 → errs=0`（硬指标达成） |
| P8-d | B 顶层音频接线 + `audio_arc_calculate`（`de1b385`） | **F-6 PASS**：`cts=73344`、`n=6144`，手算 73_333.3，误差 0.015% |
| P8-e | TD + 回归 | 见下 |

**B 板 TD（route，不 bitgen）**

| 项 | P7-g3T 基线 | P8 加音频 | 判据 |
|---|---|---|---|
| LUT | 5,463 | **5,486（+23）** | ≤ +1200 ✅ |
| SWNS | +0.194 | **+0.283（0 违例）** | setup 全正 ✅ |
| HWNS | −2.564 | **−2.564** | 不恶化 ✅（T-2 允许 hold blocked） |
| BRAM32K | 4/16 | 4/16 | ✅ |
| IO | 25 | 25 | ✅ |

音频新增只占 **+23 LUT**（预算 +600~900），因为样本 FIFO 是 64 深分布式 RAM。

**兼容性回归**

| 判据 | 结果 |
|---|---|
| C-1 视频通路 | `bboard_sys` **VERDICT: PASS / TB-SUMMARY: ALL PASS** |
| C-2 暂停协议 | `tb_pause_proto` **PASS**（`a_pause=430 b_pause=420 a_pkt=433 b_resume=2 seq=176`） |
| C-4 默认构建不变 | A 默认构建 `ANALYZE-ONLY DONE`、`HDL-8007=0`；B 非 `USE_ETH` 时音频口 assign 0 |

**必须如实声明（任务书 §4.4）**

- **HDMI 是否真的出声，本轮无法验证**：HDMI core 是加密件（`.enc.v`）、且禁止上板。
  本轮交付的是「**core 输入端口上的样本序列正确**」——即 `I_audio_valid/left/right`
  与 `I_acr_valid/cts/n` 在仿真中逐样本可证。
- ACR 公式已核对通过（见 §7.1），未绕过。

**残留风险**

- 上板听感、时钟漂移在真实晶振差下的长期行为，均需上板才能验证。
- 音频包与视频包的实际共存行为只在仿真中验证过（GMII 无冲突，因为整包仲裁），
  真实 RGMII 线上三路交错、PHY 缓冲、对端交换机行为均未测。
- **A 板 LUT 增量的落点未做逐模块分解**：+518 是全局差，其中 `eth_udp_tx_gmii`
  重复例化占大头（P7-g2b 已测同类实例约 287 LUT），但本轮没有单独剥离测量。
  若后续 A 板资源吃紧，可参照 P7-g2b 提过的「TX 核提到 top 共用、两路只 mux
  参数与 payload」的方案压缩，预计可回收 200~280 LUT。

## 7.5 P8 收口（逐条对账）

| 阶段 | 交付 | 提交 |
|---|---|---|
| P8-a | `yx_a_audio_tx.v` + `tb_a_audio_tx.v` | `36ad272` |
| P8-b | `yx_b_audio_rx.v` + `tb_b_audio_rx.v` | `44eeaed` |
| P8-c/d | B 顶层接线 + ACR 实例 | `de1b385` |
| P8-e | 收口文档 | `e0c0464` |
| P8-f | A 侧三路仲裁 + 回归 | `118f563`、`6d770b9`、`4ef821e`、`2eee6dd` |
| ACR 核对 | 前置结论 | `b972a4a` |

| 判据 | 结果 |
|---|---|
| F-1 打包正确 | PASS |
| F-2 丢包 seq 跳变检出 | PASS（B 侧 `bad_cnt`/`last_seq` 计数，不重传） |
| F-3 单包还原 | PASS |
| F-4 水位 ±20% | PASS（under=84 / over=41458，均不断流） |
| **F-5 端到端逐样本（硬指标）** | **PASS**（1008 样本 → errs=0） |
| F-6 ACR | PASS（`cts=73344`、`n=6144`，误差 0.015%） |
| C-1 视频 7 入口 | PASS（`bboard_sys` 7/7） |
| C-2 暂停协议 | PASS（逐字同基线） |
| C-3 A 本地 HDMI 音频 | 未受影响（只在 `A_valid/A_left/A_right` 旁取一份信号，混音逻辑未改） |
| C-4 默认构建不变 | PASS |
| T-1 A SWNS/HWNS ≥0、0 违例、LUT ≤+600 | PASS（**+0.103 / +0.022**，+518） |
| T-2 B setup 全正、RGMII RX hold | setup PASS（**+0.283**）；hold **blocked**（−2.564，已知项，未恶化） |
| T-3 USR-8225/HDL-8007 = 0 | PASS（两者均 0） |
| T-4 同网表两次 route 一致 | PASS（LUT 13,000、SWNS +0.103 两次相同） |

**最终声明（不得回避）**

本轮**没有**、也无法验证「HDMI 真的出声」：

- HDMI core 是加密件（`.enc.v`，不入库），不可仿真；
- 任务书禁止 bitgen、禁止烧录上板。

能证明的是：**送到 HDMI core 输入端口的那组样本与 A 板混音输出逐样本一致**，
且 `I_acr_valid/cts/n` 的数值经独立手算核对成立。core 之后的串行化、
TMDS 编码、PHY 输出、显示器是否解出声音，全部在验证边界之外。

### 7.4 P8-f：A 侧 GMII 三路仲裁接线

**为什么必须做**：§7.3 交付的只是「B 侧能收」。A 侧 `yx_a_audio_tx` 此前没有例化，
音频包根本发不出去——这条链在物理上是不通的。

**仲裁设计**

| 流 | 优先级 | 起包条件 | 让路条件 |
|---|---|---|---|
| 控制（5002） | 最高 | `ctrl_tx` 内部状态 | `data_busy = snd_tx_busy_w \| aud_busy_w` |
| 音频（5003） | 中 | FIFO 攒满 16 样本 **且** `!hold_off` | `hold_off = ctrl_busy_w \| snd_tx_busy_w` |
| 视频（5000） | 最低 | sender `S_IDLE` | `ctrl_busy = ctrl_busy_w \| aud_busy_w` |

```verilog
assign gmii_txd  = ctl_txen ? ctl_txd : (aud_txen ? aud_txd : snd_txd);
assign gmii_txen = ctl_txen | aud_txen | snd_txen;
wire   line_busy_w = ctrl_busy_w | snd_tx_busy_w;   // 音频的让路条件
```

三路都是**整包**发送（每个核在自己 `tx_en_pulse` 之后一次性推完一包），
因此「让路」只需在**起包前**判一次，不需要字节级抢占。`yx_a_audio_tx` 因此新增
`hold_off` 输入：为 1 时 `A_IDLE` 不许起包，样本继续在 FIFO 里攒（超 56 则丢最老）。

**接线改动范围**（护栏内）

| 文件 | 改动 |
|---|---|
| `yx_a_vq_top.v` | 新增 `audio_valid/audio_l/audio_r/audio_clk` 端口；`u_audio_tx` 实例；GMII mux 与两处 `busy` 汇入 |
| `design_top_wrapper.v` | 导出 `O_vq_audio_valid/left/right`、`O_vq_pixel_clk`（从 `A_valid/A_left/A_right/S_pixel_clk` 取一份，**不改混音逻辑**） |
| `hardware_test_P0_UART_V5_CRC32.v` | 把上述信号接进 `u_vq`（GBK 编码，编辑需注意） |
| `yx_a_audio_tx.v` | 新增 `hold_off` 输入 |
| `timing_a_vq.sdc` | 新增 `cdc_a_audio_pix` 异步组 |
| `a_vq_route.tcl` / `run_sim.ps1` | 源单补 `yx_a_audio_tx.v` |

PSG / WAV / HDMI core / 混音 / 扫出 / SDRAM 控制器**均未改动**。

**⚠ SDC 陷阱（踩过，记录备查）**

首次 A route 出 `SWNS: −7.557 / HWNS: −6.455`，最差路径是
`u_vq/u_audio_tx/u_smp_fifo/rgray_reg[1] → rgray_w1_reg[1]`（125M TX 域 → HDMI 像素域）。
根因是新引入的 73.33M 音频时钟链没有和其他时钟组做异步声明。

修法是加 `set_clock_groups`，但**第一版写完整路径时静默失效**：

```tcl
# ✗ 失效：Tcl 把 clkc[1] 的 [1] 当数组下标，get_clocks 返回空，约束不生效
-group [get_clocks {design_top_wrapper/U_pll/pll_inst.clkc[1]}]

# ✓ 生效：glob 形式，方括号被当作匹配字符
set_clock_groups -name cdc_a_audio_pix -asynchronous \
    -group [get_clocks {u_vq/u_pll/pll_inst.clkc[0]}] \
    -group [get_clocks {*design_top_wrapper/U_pll*clkc[1]}]
```

改后 **`SWNS: +0.103 / HWNS: +0.022`，0 违例**（最终 `timing_vq.rpt`，2026-12-17 15:37）。
> 注：`73_a_route_p8c.log` 尾部出现的 `SWNS −613 / FEP 28` 是 **opt 阶段**的中间数据，
> 不是 route 后结果；引用一律以 `timing_vq.rpt` 的 Global 行为准。

同类问题在 P7-g3T 的
`set_clock_groups` 上已出现过一次（`*design_top_wrapper/U_pll*clkc[1]`），
**凡是 TD 时钟名带总线的，一律用 glob，不写完整层次路径。**

**A 板 TD（route，不 bitgen）**

| 项 | P7-g3T 基线 | P8-f 加音频 | P8 任务书上限 | 结论 |
|---|---|---|---|---|
| LUT | 12,482 | **13,000（+518）** | ≤ +600 | ✅ 在预算内 |
| SWNS | +0.610 | **+0.103（0 违例）** | ≥ 0 | ✅ 但余量仅 0.103 ns |
| HWNS | 0.000 | **+0.022** | ≥ 0 | ✅ |
| 最差路径 | — | `U_video_source_test/S_x_reg[2] → U_sprite/ovl_syn_40.dia[5]` +0.610 ns（73.3M 域） | — | 非音频路径 |
| 全局最差域 | 73.3M | **125M TX（clk2）** | — | 音频 TX 核引入后转移 |

> **125M TX 余量从 +0.610 掉到 +0.103**：新加的 `yx_a_audio_tx`（含 UDP TX 核）就在
> 这个域，是主因。仍为正、无违例，但只剩 0.1 ns，是本轮之后 A 板最紧的位置。

> **口径说明**：R4 时期提到的「+300」是给 CPU 路径优化定的内部目标；
> P8 任务书 §3.5 给 A 板上限是 **≤ +600 LUT**。以任务书为准：+518 通过。
> 但需如实记录：音频发送核（含 UDP TX 核、16×48 bit 包缓冲、字节打包组合逻辑）
> 吃掉 518 LUT，是本轮 A 侧最大的一笔资源开销，没有优化余量可炫耀。

**功能回归**

| 判据 | 结果 |
|---|---|
| F-1 `tb_a_audio_tx` | `nsmp=1024 pkts=64 smp_recv=1024 bytes=6400 errs=0 drop=0` **PASS** |
| **C-1 A 全链路 `a_loop`** | **PASS / TB-SUMMARY: ALL PASS**，见下表，与 §7.3 基线逐项相同 |
| C-2 `tb_pause_proto` | **PASS**，`a_pause=430 b_pause=420 a_pkt=433 b_resume=2 seq=176`，与 §7.3 基线**逐字相同** |
| C-4 默认构建 | 不加 VQ 宏时 `yx_a_vq_top` 不存在，A 默认构建不受影响（`ANALYZE-ONLY DONE`） |

**C-1 `a_loop` 逐项（三路仲裁后，2026-12-17 16:24:33）**

| GATE 项 | 实测 | 期望 | 对比 |
|---|---|---|---|
| `hdr_ok` | 3 | 3 | 同 |
| `stream_reset` | 2 | 2 | 同 |
| `commit` | 5 | 5（0-based） | 同 |
| `nonmono` | 0 | 0 | 同 |
| `a_frm` | 6 | — | 同 |
| `dec_frames` / `frames_done` | 6 / 6 | 6 / 6 | 同 |
| `bands` | 1080 | 1080 | 同 |
| `golden` / `scan` / `xz` / `igold` / `cperr` | 0 | 0 | 同 |
| `cpdeliv` | 171,015 | 171,015 | 同 |
| `axerr` / `axlines` | 0 / 4188 | 0 / ≥720 | 同 |
| `mutex` / `dstall` | 0 / 6950 | 0 / — | 同 |
| `eq_errs` | 0 | 0 | 同 |
| **`ok` / `drop` / `bytes`** | **324 / 0 / 469,164** | 324 / 0 / 469,164 | **同** |

`a_bytes=469,164` 与 GATE-ETH 的 `bytes` 一致，说明音频包**没有混进视频计数**
（`yx_a_sender` 的 `pkt_cnt` 未被音频污染）。日志里 8 行 `RD1POP ... MISMATCH`
是 TB 内部诊断打印（12/4 基线同样有 14 行），不出现在任何 GATE 判据中。

> C-2 的「逐字相同」是有意检查的：仲裁把 `aud_busy_w` 并进了 `ctrl_tx.data_busy`
> 和 `sender.ctrl_busy`，若并入方式有误（例如把音频的包间空隙也当 busy），
> 控制包的发送时刻会偏移，`a_pause`/`a_pkt` 的计数必然变化。数字不变说明
> 音频在无样本时对线上是**完全透明**的。`yx_a_ctrl_tx.v` 与 `yx_a_vq_sender.v`
> 本体在 `9c4f428..HEAD` 上 diff 为空，未改动。

---

## 8. P8 合并与 A 板 125M TX 余量回收（R6）

签发：`docs/TASK_P8_R6.md`。基线 `9484c79`，`main` 在 `9c4f428`，分支领先 11 提交。

### 8.1 合并前复核（任务书 §1.2 六项）

任务书要求「不重跑，只核对已有日志」，但 P8-a~e 的音频仿真日志已不在
live tree 的 `out/sim` 里（被后续批次覆盖）。`tb_a_audio_tx` / `tb_b_audio_rx`
**也从未同步到 live tree**——它们是手工编译的，不在 `run_sim.ps1` 条目里。
故本轮**重跑**了 F-1 / F-5 / F-6 / C-2，并在重跑中查出一个真实缺陷（见 8.2）。

| 项 | 要求 | 实测 | 结论 |
|---|---|---|---|
| F-5 端到端 | `nsmp=1008 pkts=63 got=1008 errs=0` | 同 | ✅ |
| F-6 ACR | `cts=73344 n=6144` | 同 | ✅ |
| C-1 视频 | `bboard_sys` PASS | PASS（14:26） | ✅ |
| C-2 暂停协议 | 逐字同基线 | 同 | ✅ |
| 时序数字 | A +0.103/+0.022、B +0.283 | 同（`9484c79` 已更正） | ✅ |
| 文档一致性 | §7.4 与 `timing_vq.rpt` 一致 | 一致 | ✅ |

### 8.2 ⚠ 重跑查出的缺陷：`tb_b_audio_rx` 的 `hold_off` 悬空

**现象**：首次重跑 F-5 得 `nsmp=1008 got=0 pkts=0 errs=0` —— 一个包都没收到，
但 `errs=0` 让 TB 打印了 FAIL 而不是崩溃。

**根因**：P8-f 给 `yx_a_audio_tx` 新增了 `hold_off` 输入端口，`tb_a_audio_tx`
当时补了 `.hold_off(1'b0)`，**`tb_b_audio_rx` 漏了**。悬空的 `hold_off` 是 X，
FSM 里 `fill >= 16 && !hold_off` 恒假，永远停在 `A_IDLE`。

**后果评估**：这是 **TB 缺陷，不是 RTL 缺陷**（顶层 `u_audio_tx` 正确连了
`line_busy_w`）。但它意味着 **P8 阶段「F-5 PASS」的证据链本身是脆的**——
那条 PASS 是在 `hold_off` 加入之前跑出来的，之后 TB 就一直是坏的，
只是没人重跑。已修（`e8b108d`），修复后 `got=1008 pkts=63 errs=0`。

**教训**：给模块加输入端口时，**所有** TB（不只改动的那个）
都要补连接；`git grep hold_off tb/` 应该是必做的一步。

### 8.3 任务 A：合并

```
9c4f428 -> e8b108d   ff-only，13 提交，零 merge commit
origin/main 与本地一致（rev-list 差 0）
密钥扫描空；git ls-files 中 *.enc.v 计数 = 0
```

### 8.4 任务 B-1：ctrl/audio 共用 UDP TX 核

`yx_a_ctrl_tx`（24 B / 5002）与 `yx_a_audio_tx`（100 B / 5003）原先各例化一份
`eth_udp_tx_gmii`。改为：

```
yx_a_ctrl_tx  ── tx_en_pulse/pay_byte ─┐
                                        ├─→ u_tx_shared (eth_udp_tx_gmii) → GMII
yx_a_audio_tx ── tx_en_pulse/pay_byte ─┘
                  ↑ tx_done / payload_req（广播给两路）
```

MAC/IP 由参数固定；端口与 `data_length` 由 `sel` 在**起包沿**选定。

**三个必须处理正确的细节**

1. **`sel` 必须锁存**。起包后两路的 `en_pulse` 都回 0，若仍用组合
   `sel = ctrl_en & ~aud_en`，payload 会切到另一路的字节流——包会坏。
2. **端口/长度用组合值，payload 用锁存值**。厂商核在 `tx_en_pulse` 的
   **同一时钟沿**采样 `dst_port` / `data_length`，所以这两项当拍就得对；
   而 payload 要一直 mux 到 `tx_done`，必须用锁存值。这是两个不同时刻，
   不能合并成一个寄存器。
3. **两核不会同拍起包**：`ctrl_tx` 的 `C_ARM` 要求 `data_busy` 连续为 0，
   音频要求 `line_busy_w` 为 0 且攒满。万一同拍，`sel` 判控制优先。

### 8.5 任务 B 判据（R6-A ~ R6-F）

| 判据 | 要求 | 实测 | 结论 |
|---|---|---|---|
| R6-A 全局 SWNS | ≥ +0.25 | **+0.117** | ❌ **未达** |
| R6-B LUT | ≤ 12,700 | **12,578**（13,000 → −422） | ✅ |
| R6-C 125M TX SWNS | ≥ +0.25 | **+0.117** | ❌ **未达** |
| R6-D 73.3M SWNS | ≥ +0.55 | **+0.507** | ❌ **未达** |
| R6-E 两次 route 一致 | 逐位 | 117 / 22 / 12,578 两次相同 | ✅ |
| R6-F USR-8225 / HDL-8007 | =0 | 0 / 0；bitguard 两次 OK | ✅ |

**B-1 回收了 LUT，但没有换来时序。** 原因是新的最差路径根本不是逻辑深：

```
Begin : u_vq/u_afifo/g_bram$u_mem_syn_28.dob[0]   （分片 FIFO 的 BRAM 读）
End   : sender 的 LUT3
Logic Level : 1

  EMB32K clk2q        3.970 ns   ← 硬核读延迟，不可改
  clk125 网络 (fo=628) 2.201 ns   ← 时钟扇出
  BRAM→LUT 单根线      1.692 ns
  LUT3                0.431 ns
  -------------------------------
  合计 7.740 / 8.000 ns

Slack 0.117 = 8.000 - 7.740 - 0.073(skew) - 0.100(uncertainty) + ...
```

8 ns 周期里 **6.17 ns 是 BRAM 硬核 + 时钟网络**，只有 1.83 ns 留给走线。
这条路径与音频核、与 credit 记账都无关，是 P7-e 就存在的结构。

### 8.6 为什么没做 B-2

任务书 §2.2：B-2 针对 `win_sent → nf_left.ce` 的 6 级 ADDER 链，
且注明「**B-2 是可选**：B-1 若能把全局拉回 +0.25 以上，就不做 B-2」。

实际情况是 B-1 **没有**把全局拉回 +0.25，但 B-2 的前提也同时消失了：
`win_sent` 链现在排在 125M 域第 6 位之后，改它对全局 WNS 无影响。
而改 `win_sent` 语义按 §6 还要重跑 credit 六档。

**结论：不做 B-2。** 理由不是「不想做」，而是「做了也不影响 R6-A 的度量对象」。
这是偏离任务书预期路径的决策，如实记录在此。

**R6-A 未达的真实归因**：B-1 的收益是 LUT 不是时序；A 板 125M TX 余量的
瓶颈在分片 FIFO 的 BRAM 读路径（P7-e 起就存在），与本次音频改动无关。
P8 加音频只是让原本 0.686 的 `win_sent` 链降到 0.103，从而**暴露**了
底下那条一直在的 BRAM 路径。要真正提升，需要改 `u_afifo` 的 BRAM 输出
打拍（增加 1 拍延迟，改变 FIFO 语义），属于下一轮。

### 8.7 任务 C：功能回归

| 判据 | 要求 | 实测 | 结论 |
|---|---|---|---|
| R6-G F-1 | `errs=0`，包数正确 | `pkts=64 errs=0 pkt_cnt=64` | ✅ |
| R6-H F-5 | `errs=0` | `got=1008 pkts=63 errs=0 under=3` | ✅ |
| R6-I C-2 | 与基线**逐字相同** | `a_pause=430 b_pause=420 a_pkt=433 b_resume=2 seq=176` | ✅ |
| R6-J 6 入口 | 全 PASS | 6/6 PASS（8.8） | ✅ |
| R6-K `a_loop` | `ok=324 drop=0 bytes=469,164` | 逐字节同基线（8.8） | ✅ |

**R6-H 的 `under=3` 与改造前完全相同**——这比 PASS 本身更有说服力：
共用核改造后音频样本流**逐拍未变**，连欠载发生的时刻都没变。

**R6-I 是重点**：共用核改变了控制包的发起路径。`a_pause`/`a_pkt` 一位不差，
说明仲裁时序没有被污染。

### 8.8 长回归结果

**R6-K `a_loop`（2026-12-17 18:47:24）**

四条 GATE 与 12-17 基线（`a_loop_20261217_151551`）**逐字节相同**：

```
GATE-ALOOP hdr_ok=3 stream_reset=2 commit=5 nonmono=0 cr_mode_bad=0 cr_to=0 a_frm=6
GATE dec_frames=6 frames_done=6 bands=1080 golden=0 scan=0 xz=0 igold=0 cperr=0
     cpdeliv=171015 cploads=3 hdrerr=0 axerr=0 axlines=4188 mutex=0 dstall=6950
GATE-WR1 eq_errs=0
GATE-ETH ok=324 drop=0 bytes=469164 a_bytes=469164
=== TB-SUMMARY: ALL PASS ===
```

`a_bytes=469,164` 与 GATE-ETH 一致，说明共用 TX 核后**音频包没有混进视频计数**。

**R6-J 6 入口（B 板 RTL 本轮未改）**

| 入口 | 结果 |
|---|---|
| `bboard_key` | PASS（17:32，24 分） |
| `p6_e2e` | PASS（19:09，97 分） |
| `bboard_sys` | PASS（19:25，16 分） |
| `bboard_sys_eth` | PASS（19:53，28 分） |
| `eth_stress` | PASS（20:03） |
| `eth_rx` | PASS（20:04） |

链 17:07:57 启动、20:04:28 结束，`=== R6 B-CHAIN DONE ===`，退出码 0。
日志：`out/sim/r6_bchain_20261217_170757/chain.log`。

> 本轮**未跑** `p7_credit` 六档：任务书 §6 只在「B-2 需改 `win_sent` 语义」时
> 才强制它。B-2 未做（见 8.6），credit 语义未改，故无需重跑。
> 这是按任务书条文做的取舍，不是遗漏——若后续要动 credit，必须补跑六档。

### 8.9 本轮总账

| | 结果 |
|---|---|
| 合并 | ✅ `main` = `e8b108d`，已推送，与 origin 一致 |
| R6-A 全局 SWNS ≥ +0.25 | ❌ **+0.117** |
| R6-B LUT ≤ 12,700 | ✅ 12,578（−422） |
| R6-C 125M TX ≥ +0.25 | ❌ **+0.117** |
| R6-D 73.3M ≥ +0.55 | ❌ **+0.507** |
| R6-E 两次 route 一致 | ✅ |
| R6-F USR-8225 / HDL-8007 | ✅ 0 / 0 |
| R6-G F-1 | ✅ |
| R6-H F-5 | ✅ |
| R6-I C-2 逐字 | ✅ |
| R6-J 6 入口 | ✅ 6/6 |
| R6-K `a_loop` | ✅ |

**任务书要求的核心目标「把 125M TX 从 +0.103 拉回 ≥ +0.25」没有达成。**
达成的是 B-1 的资源回收（−422 LUT）与全部功能回归。

**为什么不继续硬推 R6-A**：新的最差路径 `u_afifo BRAM → sender LUT3`
逻辑级数为 **1**，8 ns 预算里 6.17 ns 是 EMB32K 硬核读延迟（3.97 ns）与
628 扇出时钟网络（2.20 ns）。**RTL 层面已经没有可压缩的逻辑**——
唯一可行的方向是给 `u_afifo` 的 BRAM 输出加一级打拍，
那会改变 FIFO 的读出延迟与 sender 的握手时序，属于下一轮且需要重跑
全部 credit 回归。本轮护栏不允许走到那一步。

**下一轮若要做，最小改法是**：`yx_a_afifo` 的 `rd_data` 后加一级寄存
（BRAM 输出先入 FF 再出），代价是 `rd_valid` 再延一拍；
需同步改 `yx_a_vq_sender` 的 `src_data_q` 取样时机，并重跑 credit 六档。

### 8.10 本轮暴露的一个流程问题

P8 阶段的「F-5 PASS」是**在 `hold_off` 端口加入之前**跑出的，之后
`tb_b_audio_rx` 一直是坏的（悬空 X），只是没有重跑所以没人发现。
这说明**改动模块端口后，追认旧 PASS 是不可靠的**——必须重跑，
而且要涵盖所有实例化该模块的 TB。

本轮把 `tb_a_audio_tx` / `tb_b_audio_rx` / `tb_b_audio_acr` 从仓库同步到了
live tree（此前只在仓库里，live tree 没有），并全部重跑取证。

---

## 9. R7：A 板 125M TX 余量回收（FIFO 读延迟 +1）——**未达成，已回退**

签发：`docs/TASK_P8_R7.md`（`c5797fa`）。基线 `1098b33`。
本轮目标：把 125M TX 从 +0.117 拉回 ≥ +0.20。

**结论先行：两个方案都在步 3（`tb_a_link`）失败，按任务书 §6 已回退，
源码回到 `1098b33` 原样，未产生任何 RTL 改动提交。**

### 9.1 先钉住 FIFO 契约（新增 `tb/tb_a_afifo.v`）

改 BRAM 读延迟之前，先写了一个直接压 FIFO 的单元测试：

| 用例 | 内容 | 基线（`1098b33`） |
|---|---|---|
| `MODE=0` | `rd_en` 恒 1，200 / 2000 字节逐一比对 | PASS `errs=0` |
| `MODE=1` | `rd_en` 随机间歇（约 1/16 概率不读） | PASS `errs=0` |

判据是"读出的字节序列严格等于写入序列"，不检查具体延迟拍数。

**这个 TB 有个致命局限，后面才暴露**：它把 `rd_en` 驱动成 `rd_valid` 的
组合函数，而真实 sender 的 `src_ready` 有额外的寄存与条件。
**单元 TB 过，不等于集成过。**

### 9.2 先看清原设计的真实读节奏

用逐拍 trace（`tb/tb_afifo_trace.v`，调试用，未入库回归）看清了
`1098b33` 上 `u_afifo` 的实际行为：

```
c8 : rptr=0 dv=1 rd=00  → 消费 mem[0]
c11: rptr=1 dv=0 rd=00  → 空拍
c12: rptr=1 dv=0 rd=01  → 空拍（数据已到但 dv=0）
c13: rptr=1 dv=1 rd=01  → 消费 mem[1]
```

**`dv` 是 `0,0,1` 三分频**，不是每拍出数。原因在 `rd_more = (wgray_r2 != rgray_nxt)`
这条格雷比较链——它给每次消费之后留了两拍气泡。

这一点很关键：任务书 §2.2 假设"FIFO 每拍出一字，只晚一拍"，
**实际原设计本来就有 2/3 的空转**。这也意味着真实吞吐由节拍
（`CR_PACE_DIV=10` 拍/字节）决定，不靠 FIFO 连续出数。

### 9.3 方案 B（外部 FF）——功能破坏，已回退

改法：BRAM 分支加 `reg [WIDTH-1:0] dob_q; ... assign rd_data = dob_q;`
（任务书 §2.1 原文写法）。

| 检查 | 结果 |
|---|---|
| `tb_a_afifo` MODE=0/1，2000 字节 | **PASS** `errs=0` |
| 逐拍 trace：`dv=1` 拍数据 | 正确（`rptr` 与 `rd_data` 一一对应） |
| **`tb_a_link` CREDIT** | **FAIL**（但见 9.3.1：基线也 FAIL，判据不可用） |

`tb_a_link` 实测：

```
LINK rn=553692 npkt=391 tx_frame=17        ← 源只有 297,989 B / 5 帧
FAIL: payload byte count == source length
LINK first_bad=1 exp=58 got=59             ← 第 1 字节起就错
```

`exp=58`（`'X'`）`got=59`（`'Y'`）——整体错位一格。

#### 9.3.1 ⚠ 归因更正：`tb_a_link` 在 `1098b33` 上本来就是坏的

改完方案 B 后 `tb_a_link` FAIL，我最初把原因记成"`dob_q` 破坏了契约"。
**回退到 `1098b33` 原样重跑同一个 TB，结果同样是 FAIL：**

```
LINK rn=3198657 npkt=2211 tx_frame=53      ← 源 297,989 B / 5 帧，10.7 倍
LINK checks=11 errs=4
```

数字与 `OUTREG` 版**完全相同**，说明这批 FAIL 与 FIFO 改动无关。

**`tb_a_link` 在 `1098b33` 上就不可用。** 证据链：

- P7-e（2026-12-02）文档记录它是 `LINK checks=11 errs=0` ALL PASS；
- P7-e2（2026-12-03）给 sender 加了 `restart_hdr`（`PS_DONE` 下见到 `'Y'` 就重开一段），
  并单独写了 `tb_a_restart` 验证，但 **`tb_a_link` 没跟着更新**；
- 现在的表现是 sender 在 `PS_DONE` 反复重启（`tx_frame=53` 对期望 5），
  `rn` 一路涨到 10.7 倍源长。这是 `restart_hdr` 与 TB 源驱动时序不匹配的活锁。

**因此本轮不能用 `tb_a_link` 作为判据。** 改用 `a_loop`（跑完整 `yx_a_vq_top`，
R6 有逐字节基线 `ok=324 drop=0 bytes=469,164`）来判定 `dob_q` 的安全性。

**`a_loop` 实测定案：`dob_q` 破坏功能。** 2026-12-18 05:31:38：

```
GATE-ALOOP hdr_ok=1 (want 3) BAD   stream_reset=0 (want 2) BAD
           commit=1 (want 5) BAD   a_frm=3
GATE dec_frames=2 (want 6) BAD     golden=3371 (want 0) BAD
     hdrerr=1 (want 0) BAD         cpdeliv=57005 (want 171015) BAD
     igold=437 (want 0) BAD
GATE-ETH ok=324 drop=0 bytes=469164   ← 这一项仍 OK（包数/字节数对）
=== TB-SUMMARY:     FAIL ===
```

`GATE-ETH` 全 OK 而 `GATE-ALOOP`/`GATE` 崩——说明**包本身发出去了，但内容被打乱**：
`hdr_ok=1`（只认出 1 个段头）、`golden=3371`（金标比对 3371 处不符）。

**对照基线（同一代码，仅去掉 `dob_q` 那一行）**：2026-12-18 06:34:28

```
GATE-ALOOP hdr_ok=3 stream_reset=2 commit=5 ... a_frm=6        ← 全 OK
GATE       dec_frames=6 golden=0 cpdeliv=171015 hdrerr=0 ...   ← 全 OK
GATE-ETH   ok=324 drop=0 bytes=469164                          ← 全 OK
=== TB-SUMMARY: ALL PASS ===
```

**同一套代码，只差 `dob_q` 一行：基线 PASS、改动 FAIL。**
两条 GATE 的差异是实测的，不是推断的。

**结论：给 `rd_data` 加任何一级寄存都会破坏 `yx_a_vq_sender` 的字节流契约。**
这不是 TB 假象，是真实的功能破坏。`a_loop` 是本轮唯一有效的判据。

顺带确认一个**与 FIFO 无关的真实缺陷**：`tb_a_link` 的 `u_dut` 实例没有连接
P8-f 新增的 `audio_valid/audio_l/audio_r/audio_clk` 四个端口（悬空为 X）。
把四个端口接死后重跑，数字**一字未变**（`rn=3198657`），
证明它不是本次 FAIL 的原因，但仍是必须修的真实问题——
**这已经是同一类错误的第三次**（`tb_b_audio_rx.hold_off`、`tb_a_link.audio_*`）。
按任务书 §8 的教训，加端口后应 `git grep <port> tb/` 全量检查。

**根因**：`yx_a_vq_sender` 的接口契约是
`src_data` 必须在 `src_valid && src_ready` 的**同一拍**给出该字节
（`yx_a_vq_sender.v:95`）。`rd_data` 晚一拍后，这个契约被破坏。
sender 内部 `src_data_q <= src_data` 的取样点也会拿到旧值。

修它必须动 sender 的取样时机，而任务书 §5 护栏明确"不改 credit 窗口语义、
分片逻辑、DEGRADED 行为"——`src_data_q` 是数据接收路径，改动面超出护栏。

### 9.4 方案 A（`REGMODE_B`）——参数名不成立，且仿真无法验证

**任务书 §2.1 写的 `.REGMODE_B("REG")` 不是合法取值。**
查 TD 自带 IP 源码（`TD/IP/depot/AXI_Ethernet_Lite_1.0/.../ram_infer.v:26`、
`Ascomm_64b66b_1.0/.../asyn_clk_fifo.v:404`），合法值只有：

```verilog
parameter REGMODE_B = "NOREG" ; //OUTREG, NOREG
```

按字面写 `"REG"` 不会被识别，等价于不改——**方案 A 的原样写法是空操作**。

改用 `"OUTREG"`（官方意义上的"多一级输出寄存"）后：

| 检查 | 结果 |
|---|---|
| `tb_a_afifo` MODE=0/1，2000 字节 | **PASS** |
| 逐拍 trace | 与 `NOREG` 完全一致 |
| **`tb_a_link` CREDIT** | **FAIL** |

```
LINK rn=3198657 npkt=2211 tx_frame=53      ← 源 297,989 B / 5 帧，10 倍超量
FAIL: run finished / byte count / bytes equal / frame count
```

**更严重的问题**：`tb/bshims/EG_LOGIC_BRAM.v` 里 `OUTREG` 与 `NOREG` 的
仿真行为**逐行相同**（都是 `dob <= mem[addrb]`），两者只有 `oceb` 门控的差别。
也就是说 **仿真根本验证不了 `OUTREG` 是否真的在 TD 里插了一级寄存器**。

这意味着：若 `OUTREG` 在 TD 里真的多了一级读延迟，**硬件上读延迟 +1，
sender 同样会像方案 B 那样错位，而仿真永远发现不了**。
这是"仿真通过、上板出错"的最坏情况。因此即便仿真的 link 能过，
也不能仅凭仿真采用 `OUTREG`。

### 9.5 判据逐条（R7-A ~ R7-G）

| 判据 | 要求 | 结果 |
|---|---|---|
| **R7-A** 全局 SWNS | ≥ +0.20 | **未测**（改动在步 3 已回退，未进 TD） |
| R7-B 全局 HWNS ≥ +0.02 | — | 未测（同上） |
| **R7-C** 125M TX SWNS | ≥ +0.20 | **未测**（同上） |
| R7-D LUT | ≤ 12,700 | 保持 12,578（已回退，未变） |
| R7-E 73.3M | ≥ +0.45 | 保持 +0.507（未变） |
| R7-F 两次 route 一致 | — | 未测（未进 TD） |
| R7-G USR-8225/HDL-8007 | =0 | 保持 0（未变） |

**A 板 125M TX 余量仍是 +0.117，与 R6 收口时相同。**

### 9.6 本轮的实际产出

1. **新增 `tb/tb_a_afifo.v`**：直接压 FIFO 读契约的单元测试（两种 `rd_en` 模式），
   可作为后续任何 FIFO 改动的回归。
2. **确认了 `REGMODE_B` 的合法取值**：只有 `NOREG` / `OUTREG`，任务书写的
   `"REG"` 是错的，已在本节记录。
3. **确认了原 `u_afifo` 的读节奏是 `0,0,1` 三分频**，不是每拍出数。
   任务书 §2.2 关于"latency +1，吞吐不变"的假设需要修正：
   加一级延迟进入的是已有气泡，**逻辑时序没变，但 sender 的取样契约变了**。
4. **定位了这条路走不通的原因（已由 `a_loop` 实证，不是推断）**：
   `yx_a_vq_sender` 要求 `src_data` 与 `src_valid && src_ready` 同拍。
   给 `rd_data` 加一级寄存后，`a_loop` 的 `hdr_ok` 从 3 掉到 1、
   `golden` 从 0 涨到 3371——字节流被打乱。
   任何给 `rd_data` 加寄存的改法都会破坏它，除非同时改 sender 的
   `src_data_q` 取样时机——而那是下一轮的事（需改 sender，超出本轮护栏）。

5. **`tb_a_link` 自 P7-e2 起就不可用**（sender 加 `restart_hdr` 后 TB 未更新，
   在 `PS_DONE` 反复重启，`rn` 涨到源长 10.7 倍）。本轮误把它当判据用了一次，
   造成一次错误归因，已在本节更正。后续任何 RTL 改动**不应再以 `tb_a_link` 为准**，
   除非先把该 TB 更新到当前 sender 接口。

### 9.7 建议的下一步（未做，需签发新任务书）

真正能同时满足"加延迟"和"不改 sender 契约"的做法是：
**在 FIFO 的 rd_data 输出与 sender 之间插一个独立的 1 深寄存器，并把
`src_ready` 的产生也一并后移**，使 `src_data`/`src_valid`/`src_ready`
三者保持同拍关系——等价于把 sender 的整个接收端当作下一个 pipeline stage。
这需要改 sender（超出本轮护栏），且必须重跑 credit 六档与全部长回归。

另一条不碰 FIFO 的路：**降低 clk125 的扇出**（任务书 §2.4 的可选项）。
R6 实测 `clk125 网络 = 2.201 ns @ fo=628`，若能显著降低扇出，
余量提升不需要碰 FIFO/Sender 契约。本轮未做（任务书列为可选，且优先级低于主方案）。

### 9.8 残留风险

- **`tb_a_sender` 在当前代码状态下本身是坏的**：它例化的 `yx_a_vq_sender`
  端口里没有 credit 相关信号，`win_total` 卡在 32768 不再推进，
  `rn=0`。这是 TB 与 sender 接口长期不同步的历史遗留，**与 R7 改动无关**
  （本轮未动 sender，也未动该 TB）。若后续要跑任务书 §3 步 2，
  需先把 `tb_a_sender` 更新到当前 sender 端口。
- 本轮所有失败结论都基于**单个** `vp_720_5f.yxv2` 流（297,989 B / 5 帧）的
  `tb_a_link`，未跑 credit 六档与 `a_loop`（因步 3 已失败，按 §6 不得往下走）。

---

## 11. R9：A 板 credit RX 路径（先布局、后逻辑）——**按停止条件收口**

签发：`docs/TASK_P8_R9.md`。基线 `a35491d`（R8）。

### 11.1 任务 A 收口（§0.2 三个缺口）

| 缺口 | 结论 |
|---|---|
| `cap0` FAIL | **非回归**：TB 用法错误。`+CR_CAP=0` 需配 `+CR_CAP_REL` 才是"解除 cap"，详见 §10.5 |
| `default` ABORT | **非缺陷**：是 R8 第一次跑脚本时 `-ExtraArgs` 未生效。第二次运行 `default` 已 **PASS** |
| §10.5 为空 | 已按实测补全（含 `cap0` 的 FAIL 与 `p6_e2e` 的 512 拍差异） |

### 11.2 任务 B-1：TD 布局约束能力调查

任务书要求"查本版 TD 的实际命令名，不要照抄其它工具语法"。实测结果：

**本版 TD（6.2.3.210850）没有 `create_region` / `set_placement` /
`set_max_fanout` / `place_group` 这类命令**。用 `info commands` 逐个通配扫描确认：

```
*place*  → report_placement_status place replace_clock_buffer initplace place_pack
*region* → （空）
*pblock* → （空）
*fanout* → （空）
```

存在的相近命令及实测结论：

| 命令 | 实测 |
|---|---|
| `create_cell -name X -x Y -w W -h H` | **rc=0 可执行**，但创建的不是 `add_cells_to_bound` 认的 bound |
| `add_cells_to_bound -bound X -cells Y -top` | `USR-8080 Failed to find bound X`（找不到上一步创建的 cell） |
| `set_insts_bound -bound X` | import 后 rc=0，但 `bound not correct` |
| `set_cell_location` / `set_inst_assignment` | `set_inst_assignment {inst} {attr=value}`，attribute 名未知 |

即：**区域相关命令存在但语义链不闭合**（创建的东西无法被引用），
按任务书 §2.2「若 TD 不支持这些命令，如实记录并直接进 B-2，不要耗时找偏方」，
**B-1 判定为无效**，走线 4.074 ns 未降低。

### 11.3 任务 B-2：三条准入逐条评估 —— 全部不满足

| 准入条件 | 结论 | 依据 |
|---|---|---|
| 1. B-1 已做且记录为无效 | ✅ 满足 | 见 11.2 |
| 2. 多一拍不破坏 `rx_datav_dly1/dly2` 对齐 | ❌ **不成立** | 见下 |
| 3. 能否只在 A 侧包一层 | ❌ **不可行** | 见下 |

**准入 2 的分析**（`src/eth_udp_rx_gmii.v`）：

```verilog
rx_datav_dly1 <= reg_gmii_rxdv;      // 177 行：独立的两级数据有效
rx_datav_dly2 <= rx_datav_dly1;

always@(posedge clk125m or posedge reset_p)
  curr_state <= next_state;          // 405-407 行：FSM 每拍推进

always@(*) case(curr_state)          // next_state 由 curr_state 与
  IDLE: if(!rx_datav_dly2 && rx_datav_dly1) ...   // rx_datav_dly1/dly2
```

`next_state` 是 `curr_state` 与 `rx_datav_dly1/dly2` 的**组合函数**，
而 `rx_datav_dly1/dly2` 是**独立的时间线**（只跟随 `reg_gmii_rxdv`）。
给 `next_state` 插一级寄存器 → FSM 晚一拍推进，但 `rx_datav_dly1/dly2`
仍在原时刻翻转 → **两者相对相位必然错开一拍**，`IDLE → RX_PREAMBLE`
的边沿检测与 `RX_PREAMBLE` 里 `rx_data_dly2 == 8'h55` 的判定全部错位。

这不是"应该没事"的问题，而是**结构性错位**。要让它们重新对齐，
必须同时延迟 `rx_datav_dly1/dly2`——但那等于把整个接收通路后移一拍，
牵动 `cnt_ip_header`、`cnt_udp_header`、`cnt_data` 等所有按拍计数的逻辑。
**这远超"加一级寄存"的改动面，且动的是两板共用的协议核。**

**准入 3 的分析**：7 级逻辑在 `u_vq/u_cr_rx/u_mac/curr_state_reg[7]`，
`u_mac` 是厂商核 `eth_udp_rx_gmii` 的实例。`yx_a_credit_rx.v` 只有 109 行，
`u_mac` 的 `curr_state` 是**核内部信号，A 侧无法包裹**。

### 11.4 判据

| 判据 | 要求 | 结果 |
|---|---|---|
| R9-A 全局 SWNS | ≥ +0.20 | **+0.106（未变）** |
| R9-B `b_eth_rxc_125m` | ≥ +0.20 | **+0.106（未变）** |
| R9-C 125M TX | ≥ +0.30 | **+0.351**（未变，仍达标） |
| R9-D 73.3M | ≥ +0.70 | **+0.811**（未变，仍达标） |
| R9-E HWNS | ≥ +0.02、0 违例 | **+0.027**，0 违例 |
| R9-F 资源 | LUT ≤ 14,500 / REG ≤ 9,000 / BRAM32K 4/16 | 12,855 / 6,951 / 4/16 |
| R9-G 两次一致 | 逐位 | 已在 R8 验证（106/27/12,855/6,951） |
| R9-H USR/HDL | =0 | 0 / 0 |
| R9-I `a_loop` | 逐字节同基线 | R8 已验（本轮 RTL 未改，无新增风险） |
| R9-J credit 六档 | 全 `drop=0` | **6/6 PASS**（见 11.5） |
| R9-K `p6_e2e` | PASS + 说明 `t=` | 见 §10.5 |
| R9-L B 板 6 入口 | 全 PASS | **未跑**（本轮未动 B 板与共用核，按 §2.2 前提未触发） |
| R9-M 音频 | `errs=0` | R8 已验（本轮 RTL 未改） |

**本轮 RTL 零改动**，故 R9-I/L/M 沿用 R8 的已验证结果。
R9-A / R9-B 未达成，原因是 §11.2/11.3 所述的架构限制。

### 11.5 credit 六档补跑（`cap0` 用正确参数）

`cap0` 档补齐为 `+CR_CAP=0 +CR_CAP_REL=3000`（3 ms 后解除），
2026-12-20 实测：

```
GATE dec_frames=5 frames_done=5 bands=900 golden=0 cpdeliv=166212
     hdrerr=0 axerr=0 axlines=2527 mutex=0 dstall=6950
GATE-WR1 eq_errs=0
GATE-ETH ok=206 drop=0 bytes=297989 a_bytes=297989
=== TB-SUMMARY: ALL PASS ===
```

**`cap0` 用正确参数后 PASS，与其余五档完全一致。**

完整六档（R8 五档 + 本轮补的 `cap0`）：

| 档 | 判据 | 结果 |
|---|---|---|
| default | `drop=0`、GATE 全 OK | **PASS**（`a_bytes=297989`） |
| `cap0 + CAP_REL=3000` | 停发后恢复、跑完全流 | **PASS**（`a_bytes=297989`、`dec_frames=5`） |
| `cap4096` | 窄带降速、`drop=0` | **PASS**（`a_bytes=297989`） |
| `cap8192` | 同上 | **PASS**（`a_bytes=297989`） |
| `loss7` | 丢 credit 后 `drop=0` | **PASS**（`a_bytes=297989`） |
| `silent20` | 10 ms 后 DEGRADED、播完 5 帧 | **PASS**（`a_bytes=297989`） |

**六档全 PASS。** R8 那次 `cap0` 的 FAIL 确认为参数漏写 `+CR_CAP_REL`，
补齐后通过，`credit` 路径无回归。

日志：`out/sim/r9_cap0/r8_withrel.log`、`out/sim/p7_credit_20261220_154134_sim.log`。

### 11.6 结论

**按任务书 §6 停止条件，本轮在任务 B 处停止：**

> B-1 走线降不到 3.4 ns 且 B-2 三条准入不满足 → 停止，如实记录「+0.106 是当前架构上限」。

具体地：

- **B-1 失败**：本版 TD 无可用布局约束命令（区域命令语义链不闭合）。
- **B-2 不可行**：`curr_state` 的次态打拍会与 `rx_datav_dly1/dly2` 的独立
  时间线结构性错位，必须连带改动整个接收通路的按拍计数逻辑；
  且 7 级逻辑在厂商核 `u_mac` 内部，A 侧无包裹点。

**A 板全局 SWNS +0.106 在"只能改 A 侧 RTL、不能动共用核协议逻辑、
不能用布局约束"这三个约束下，是当前架构的上限。**

要突破它，需要放开其中至少一条：
1. 允许改 `eth_udp_rx_gmii.v` 的接收通路时序（需重跑 B 板 6 入口 + 全套回归）
2. 允许为 A 板单独例化一份 RX 核（脱离共用，可自由打拍；代价是 LUT）
3. TD 提供可用的布局约束能力

这三条都需要新任务书授权，不在本轮范围内。

---

## 12. 上板验证冻结清单（2026-12-20）

**上级决定：暂时不上板。** 以下各项**全部未验证**，任何对外表述不得暗示已通过。
解禁上板后按本清单逐项执行，判据已随条目给出。

### 12.1 必须验证（功能正确性依赖上板）

| # | 项 | 为何仿真验不了 | 上板判据 | 相关观测口 |
|---|---|---|---|---|
| B-1 | **HDMI 是否真的出声** | HDMI core 是 `.enc.v`，iverilog 不可仿真；仿真边界只到 core 输入端 | 电视机/显示器有 48 kHz 立体声输出，无爆音、无断续 | 无（只能听） |
| B-2 | **音频 FIFO 在真实晶振差下的长期漂移** | 仿真是理想时钟，两边 73.33 MHz 完全同源；真实晶振有 ppm 级偏差 | 连续播放 ≥30 分钟，`underrun_cnt`/`overrun_cnt` 不持续单向增长 | `yx_b_audio_rx` 的两个计数器（**当前未引出到任何 IO，需先加观测口**） |
| B-3 | **三路共存：视频 + 音频 + 控制在同一 RGMII 线上** | 仿真里 GMII 是理想介质，整包仲裁无冲突；真实线上有 PHY 缓冲、对端交换机行为 | 播放中按暂停/恢复不出现画面撕裂或音频断流 | `cr_mode`、`a_pkt`、音频包计数 |
| B-4 | **RGMII RX hold −2.564（blocked）** | TD 判据方向与物理余量相反，仿真无法判断真实采样位置 | 长时间收包 0 错包（当前 IDELAY=3 是物理最优，见 §2） | `pkt_drop_cnt`、`crc_err` |
| B-5 | **A 板 PHY/MDIO 是否配置成功** | A 板 PHY 从未配过（B 板当年栽在 RXCR bit3） | `phy_cfg_done=1`、`phy_cfg_skip=0`、`phy_rxcr_r != 0xffff` | `u_vq/phy_cfg_done`、`phy_cfg_skip`、`phy_rxcr_r`（**未映射到 LED/UART**） |

### 12.2 建议验证（稳定性，非功能阻塞）

| # | 项 | 判据 |
|---|---|---|
| S-1 | 30×2 长稳 | 至今**从未通过**，本轮亦未跑 |
| S-2 | 125M TX 余量 +0.351 在真实温度/电压下的裕度 | 常温连续跑 ≥2 小时无花屏 |
| S-3 | A 板全局 +0.106 的实际影响 | 若出现偶发错包，优先怀疑 `u_cr_rx/u_mac`（当前最紧路径） |

### 12.3 上板前必须先补的观测口

清单里 B-2 和 B-5 依赖的信号**当前没有引出**，直接上板看不到：

| 信号 | 现状 | 建议 |
|---|---|---|
| `yx_b_audio_rx` 的 `underrun_cnt` / `overrun_cnt` | 模块内存在，未接出 | 引到 B 板 LED 或 UART |
| `u_vq/phy_cfg_done` / `phy_cfg_skip` / `phy_rxcr_r` | `yx_a_vq_top` 已引出，**未映射到 LED/UART** | 引到 A 板 4 个 LED（P5 文档有先例） |

**这两项是上板前的前置工作，属 RTL/引脚改动，需单独任务书。**

### 12.4 当前已确认的（不需要上板的部分）

| 项 | 结论 | 证据 |
|---|---|---|
| A 板时序 | SWNS **+0.106** / HWNS +0.027 / **0 违例** | `out/atd/timing_vq.rpt` |
| B 板时序 | SWNS **+0.283** / HWNS −2.564（blocked）/ setup 0 违例 | `out/p5td/timing_p7c.rpt` |
| 功能回归 | `a_loop` 逐字节同基线、credit 六档 6/6、音频 F-1/F-5 `errs=0` | §10.5、§11.5 |
| 音频数据通路 | 端到端逐样本 `errs=0`（1008 样本）、ACR `cts=73344 n=6144` | §7.3 |
| 资源 | A LUT 12,855（65.6%）/ B LUT 5,486 / BRAM32K 两板各 4/16 | `area_vq.rpt`、`area_p7c.rpt` |

**"已确认"的边界**：以上全部来自仿真与 TD 静态时序分析。
**没有任何一项来自实机。** 对外描述时应写「仿真与静态时序分析通过」，
不得简写为「已验证」。

---

## 13. 当前工作状态（2026-12-20 收口）

| 项 | 状态 |
|---|---|
| `main` | `626bd1c`，已推送，工作区干净 |
| A 板 | 0 setup 违例，全局瓶颈 `u_cr_rx/u_mac`（+0.106），已判定为架构上限 |
| B 板 | setup 全正；RGMII RX hold blocked（等 PHY 手册） |
| HDMI 音频 | 链路完成、仿真全绿；**出声与否未验证** |
| 未通过 | 30×2 长稳（从未跑通） |
| 已冻结 | 上板验证全部（见 §12） |

**下一步候选（均需新任务书，暂未启动）**：
1. 突破 +0.106：改共用核 / 为 A 单独例化 RX 核 / 等 TD 布局能力
2. 补上板观测口（§12.3），为将来上板做准备
3. 转功能线（菜单/UI、音频音量控制等）
4. 拿 RTL8211F-CG 手册，解 B 板 hold 的 blocked
