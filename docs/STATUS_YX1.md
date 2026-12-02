# 映序 YX1 — 会话交接（2026-12-02）

> 用途：原会话已达 902 条消息 / 每轮约 50 万 token，模型开始反复自述"上下文快耗尽"。
> 新会话从这里开始，上下文回到万级，速度与稳定性都会恢复。

## 0. 2026-12-02 下午：时序收敛 + 回归封口（本轮结果）

- **skid buffer 已落地**（`src/user_source/hdl_source/media/vp/yx_b_hdr_parse.v`）：
  入口 1 字节弹性寄存，`in_ready / out_valid / out_data / f0_chk` 四处同改；
  原文件备份 `out/skid_bak/yx_b_hdr_parse.pre_skid.v`。
- **TD**：SWNS **+0.227 ns** / STNS 0.000 / clk100 **0 端点**。仅剩原有
  `b_eth_virtual_125m → b_eth_rxc_125m` 跨域 hold（HWNS −2.564，10 条，改前相同）。
- **资源**：LUT 4,868 / reg 3,584 / bram32k 14/16 / IO 25。
- **§4.2 验证顺序**：坏魔数 `ok=0 err=1` ✅ → 3 ms / 12 ms / 两段 60 ms 三正向全 PASS ✅ → TD ✅。
- **7 入口回归（重编译）**：`bboard_key → p6_e2e → p7_credit → bboard_sys →
  bboard_sys_eth → eth_stress → eth_rx` **全部 PASS**（15:12 完成，见 `out/sim/reg_chain.log`）。
- **p6_e2e 判据**：`E2ETX t=16494722` 逐位命中，GATE 全 OK。
- **仓库**：权威仓库 `D:\yingxu-repo`（Git，HEAD `08e3a32`，`main`）；live tree
  `C:\Users\HXF\Desktop\YX` 不是 git 工作树（根目录无 `.git`），本轮改动由 live tree
  同步入库。

---

## 1. 当前位置

- **仓库**：权威仓库 `D:\yingxu-repo`（Git，HEAD `08e3a32`）；live tree
  `C:\Users\HXF\Desktop\YX` 无 `.git`（见 §0）。
- **工作区状态**：与 HEAD 逐字节一致，无半成品（`diff -q` 已验证）——这是**本轮修改前**的状态记录
- **本阶段主题**：P7-c 板级集成 + `hdr_parse` 魔数校验/时序收敛
- **仿真入口**：`tools\sim\run_sim.ps1`（唯一，编译失败即中止）

---

## 2. 已完成并提交（`08e3a32`）

### 2.1 看门狗参数
- `IDLE_TMO_CYC`：100000 → **5_000_000（50 ms）**
- `idle_cnt`：20 位 → **23 位**
- `stream_reset` 触发点：从"见到 `Y`"改为 **`"YXV2"` 四字节全部校验通过那一拍**（`bidx==3 && in_data=='2'`），顺带修掉"数据里偶然的 'Y' 误复位"
- 依据（已写入注释）：`CR_TMO_MS=10ms`，P7-a 实测死窗 ~15 ms @ 4.11MB/s，原 1 ms 阈值每个死窗都会误判

### 2.2 测试用例（`tb_yx_resync.v` 新增 `+PAUSE=<cyc>`）
| 用例 | 结果 |
|---|---|
| 段内停 3 ms | `ok=1 fall=0 start=5 done=5 err=0` ✅ |
| 段内停 12 ms | `ok=1 fall=0 start=5 done=5 err=0` ✅ |
| 两段连播（间隔 60 ms） | `ok=2 fall=1(预期) srst=1 start=10 done=10 err=0` ✅ |

> ⚠️ **段间静默必须 > 50 ms**（原文档 §1 写的 ≥2 ms 已作废）。1.2 ms 间隔实测 FAIL（`ok=1 srst=0 start=8`），因为低于看门狗阈值不触发。

---

## 3. 时序（2026-12-02 已收敛；以下为历史记录）

> ✅ 已由 skid buffer 解决：SWNS +0.227 / clk100 0 端点（见 §0）。以下保留问题描述与失败方向。

```
SWNS −0.167 / STNS −0.303 / 3 violating endpoints（clk100 域）
资源: LUT 4,892 / bram32k 14/16 / IO 25 / USR-8225=0
```

### 已确认的事实
- **TD 无 run-to-run 漂移**：同网表连跑两次，SWNS/STNS/LUT 逐位相同（−0.167 / −0.303 / 4,892）
- **早期 +0.115 的记录作废**：那版网表的魔数校验被误删（见 §4.1），不是有效设计

### 已试过但失败的方向
1. **"输入字节打一拍 + 内部全用寄存字节"** → 实测**少一整帧**（`start=8 done=6`，期望 10/10）。
   原因：码本末字节在 `S_CB` 被消费的同一拍 `st` 才跳 `S_PASS`，改吃寄存字节后 `st` 晚一拍，`out_valid/out_data` 仍用当拍组合输入 → 吞掉一个字节，整段错位。
   **结论**：必须同时改 `out_valid / out_data / in_ready / f0_chk` 四处（skid buffer），不能只加一拍。
2. **方案 A：去掉 4 行内联魔数比较，改用 `magic_bad_r` 覆盖** → 两次失败（见 §4.1）。

---

## 4. 踩过的坑（务必先读）

### 4.1 Python 字符串/行号替换未校验 → 静默删掉校验逻辑
第一次应用方案 A 时，两处 `replace` 静默失败：
- `magic_bad_r` 只落了声明
- `S_MAGIC` 里 4 行内联魔数比较**被删掉**
- 替代的 `if (magic_bad_r)` 覆盖**没插入**

结果那版设计**完全没有魔数校验**，据此跑出的 `SWNS +0.115 / 0 端点` 是废数据。靠"坏魔数流"反向用例（`ok=2 err=0`，本该 `err=1`）才发现。

**正确锚点**（`08e3a32`）：
```verilog
            if (stream_reset) begin
                // 新片段：把"帧内"状态清干净，下一字节重新当帧头
```
改成 `if (magic_bad_r) begin ...`。

**正确删除范围**：内联比较是 **7 行**（`if(` 跨 4 行 + 赋值 + `end`），行号 122–128（1 基）：
```python
del L[121:128]   # 删完 L[121] 应正好是 "bidx <= bidx + 5'd1;"
```

### 4.2 固定的验证顺序（下轮必须遵守）
```
改完 → ① 坏魔数反向用例（必须 err=1） → ② 三个正向用例 → ③ TD
```
顺序颠倒会再次把"坏设计"当成"好结果"。

---

## 5. 回归状态（7 入口串行）

> ✅ **2026-12-02 15:12 复跑结果：7/7 PASS**，p6_e2e `E2ETX t=16494722`。
> 逐项见 `out/sim/reg_chain.log`；下列顺序/判据保留。

**顺序**（用户指定，不得修改）：
```
bboard_key → p6_e2e → p7_credit → bboard_sys → bboard_sys_eth → eth_stress → eth_rx
```

- 串行执行、每 60 秒轮询日志、不设无上限等待
- 全部用 `tools\sim\run_sim.ps1` 重新编译（HEAD `08e3a32`）
- **判据**：`p6_e2e` 必须回到 `t≈16,494,722` 且 GATE 全 OK
- 注意：之前那批 vvp 是 1 ms 看门狗版本，中途 >1ms 空档会触发 `S_MAGIC` 回卷 → `dec=1 hdrerr=1`，必须重编译
- `p6_e2e` 单跑约 2 小时；并发上限 ≤3

---

## 6. 新会话开场建议（上一轮建议，已完成）

```
读 docs/STATUS_YX1.md §0。时序已收敛（SWNS +0.227 / 0 端点），7 入口回归 7/7 PASS。
权威仓库 D:\yingxu-repo（HEAD 08e3a32）；本轮改动已同步入库。
```

---

## 7. 工作纪律

1. 每轮回复先给数据（GATE 行 / 用例结果 / TD 数字），再给结论；
2. 改完必须先跑**坏魔数反向用例**，确认校验还在；
3. 任何"字符串替换/行号删除"都必须带断言，改完先用 `diff` 确认；
4. 不要在坏设计上跑 TD —— 数字作废，浪费两小时；
5. 长时间仿真后台跑 + 轮询日志，不要前台阻塞；
6. 不要复述身份/日期/系统提醒；
7. 上下文紧张时先报告状态，不要硬撑。
