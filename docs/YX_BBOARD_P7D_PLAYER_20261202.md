# P7-d — A 板播放控制 / SD 选片（本轮只交 §1：B 侧流重同步）

日期：2026-12-02 / 基线：`8f7d862`
状态：**§1（重同步）已实现并单测 ALL PASS。§2（SD 镜像）与 §3（UI）本轮未做** ——
按任务书 §8 的"时间紧就先交 §1"口径执行。

---

## 1. 为什么必须先做重同步

| 模块 | 原行为 | 后果 |
|---|---|---|
| `yx_b_hdr_parse` | 只在**流开头**解析 20B 头 + `cb×32B` 码本，之后 `S_PASS` 直通 | A 重新从头发（循环/切段）时，新的 20B 头被当成帧数据 |
| `yx_vp_ixdec` | `S_HDR0` 把收到的**第一个字节**当帧头 kind | 同上 → `kind`/`changed` 全错、整段乱解 |

所以"循环播放"和"切段"都必须让 B 能**重新同步**。本轮做完了这一层。

## 2. 实现（B 板只改一处 + ixdec 一个输入）

### 2.1 `yx_b_hdr_parse`：字节到达看门狗

```verilog
parameter integer IDLE_TMO_CYC = 100000   // 1 ms @100 MHz
output reg stream_reset                   // 1 拍
```

- 只有"已经离开 `S_MAGIC`"才计时（等头时本来就空闲）
- 连续 `1 ms` 无有效字节 → 回 `S_MAGIC`、清 `hdr_ok`、清段内解析状态
  （**`hdr_err` 保持 sticky** —— 看门狗绝不掩盖真实错误，否则坏流能漏过 GATE）
- 之后真正认到 `"YXV2"` 的 `Y` 时，打一拍 `stream_reset`

### 2.2 `yx_vp_ixdec`：`stream_reset` 输入

回到 `S_HDR0`，清帧内状态（`kind_r`/`changed_r`/`blk`/`bcnt`/`mcnt`/`ilo`）。
**`frame_no` 故意不清** —— 全局帧号保持单调（ixbuf/band 的 commit 连续性正是
验收要的"`commit_no` 单调递增"）。

### 2.3 ixbuf / band 为什么**不**复位（与任务书建议的偏离，附理由）

任务书建议 `stream_reset` 扇出到 ixbuf/band。本轮**故意只到 ixdec**，理由有二：

1. **它会打坏仿真收尾**：现有入口在流结束后还有 ~43 ms 的渲染尾段；
   若看门狗 1 ms 后就复位 ixbuf/band，`frames_done` 永远到不了 5 → 所有既有入口红。
2. **不需要**：新片段的第 0 帧是 KEY（`hdr_parse` 有"首帧必须 KEY"校验），
   ixbuf 走"KEY → 全窗重建 → SWAP"，band 按帧边界重新取带；`commit_no` 继续递增
   正好满足"单调不串帧"。复位反而会丢掉 B 正在显示的那一帧。

若要更严格（例如切段时清帧缓冲），正确做法是**在段首的那一拍**复位
（即 `stream_reset` 时刻），而不是在超时时刻 —— 本轮 `stream_reset` 正是段首脉冲，
后续要加也只需把它接到 ixbuf/band 的同步复位口。

## 3. 单元测试 `tb/tb_yx_resync.v`

只接 `hdr_parse + ixdec`（不接 ixbuf/band/SDRAM/scanout），两段完整
`vp_720_5f.yxv2` 之间插 **1.2 ms** 静默。

```
RESYNC ok=2 srst=1 start=10 done=10 err=0 key2=0
TB-SUMMARY: ALL PASS
```

| 判据 | 期望 | 实测 |
|---|---|---|
| `hdr_ok` 上升沿 | 2（两段各解析成功） | **2** |
| `stream_reset` 脉冲 | 1（第二段段首） | **1** |
| `frame_started` | 10 | **10** |
| `frame_done` | 10 | **10** |
| `hdr_err` 上升沿 | 0 | **0** |
| 第二段首帧 `kind` | 0（KEY） | **0** |

编译：`iverilog -g2005 -s tb_yx_resync tb/tb_yx_resync.v yx_b_hdr_parse.v yx_vp_ixdec.v EG_LOGIC_BRAM.v`
运行：`vvp out/sim/resync.vvp +STREAM=out/vp_720_5f.yxv2`（约 15 s）。

## 4. 未做（下一轮）

| 项 | 说明 |
|---|---|
| **§2 SD 镜像** | `tools/vq_pack_sd.py`（目录表 + 多段拼接）与 A 侧"SD 扇区读 → sender"衔接 |
| **§3 UI/控制** | OSD 列表、按键映射、暂停/循环/切段、TFT 状态栏 |
| **A 侧段间静默** | 本轮只在 TB 里用"1.2 ms 空档"验证；A 的播放控制要真正产生它 |
| **多段连播的系统级验证** | 需要 B 的完整管线 + 两段不同码流（本轮只验了 hdr_parse+ixdec 的重同步） |

## 4b. TD 结果（含两个真 bug 的修正）

首次跑 TD 暴露了两个问题，都已修：

| # | 现象 | 根因 | 修法 |
|---|---|---|---|
| 1 | `HDL-8007 net 'hdr_ok' is constantly driven from multiple places` | 看门狗写成了**第二个 always 块**，与原块同时驱动 `hdr_ok/st/bidx/lo_v/f0_chk/cb_cnt`。iverilog 允许多驱动（后写覆盖）所以仿真"过"了，TD 直接拒 | 全部并回**单 always 块** |
| 2 | SWNS **−0.344 ns**、STNS −1.032（5 端点） | 超时条件 `st != S_MAGIC && idle_cnt >= TMO` 直接进 `st` 的次态锥；最差路径 `u_ethrx/u_bfifo(BRAM) → u_hdr/st_reg[2]` | 条件先打一拍 `to_r`，次态锥只多一个寄存器输入 |

修正后：

| 指标 | P7-c（`8f7d862`） | P7-d（本轮） | 判定 |
|---|---|---|---|
| **SWNS** | +0.228 ns | **+0.107 ns** | ✓ 仍为正（薄了 121 ps） |
| STNS | 0.000 | **0.000** | ✓ |
| 违例 | RX hold 10 端点 | **同（−2.564 ns）** | ✓ 未新增 |
| `#lut` | 4,734 | **4,873** | +139（看门狗 + reset 选择） |
| `#bram32k` | 14/16 | **14/16** | ✓ 无变化 |
| `#IO` / `#pad` | 25 / 29 | **25 / 29** | ✓ |
| USR-8225 | 0 | **0** | ✓ |

★ 教训：**RTL 仿真通过 ≠ TD 能过**。多驱动这类错误 iverilog 静默容忍，
必须靠 TD 的 elaborate 兜住；时序也必须每次重跑 TD 才能发现（本轮 0.228 → −0.344 → +0.107）。

## 5. 与 P7-c 的关系

本轮**不动** credit 协议、不动 TX 通路、不动 `pll_hdmi1_4b`、不动 RX 约束。
`p6_e2e` / `p7_credit` 的 `E2ETX t` 必须与 `8f7d862` 逐位相同（见 §6）。

## 6. 回归

（待回填：p6_e2e / p7_credit / bboard_key + 其余四入口）
