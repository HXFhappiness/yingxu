# P7-g2：真实长码流与异常操作压力验证（2026-12-04）

基线：`D:\yingxu-repo` HEAD `87453e4`（P7-g1 已推）。本轮只验证：**不 bitgen、不烧录、不上板**。
A 板 P7-g1 后 LUT 67.74% / SWNS +0.222 / HWNS +0.086。B 板 RTL 未做净改动（见 §2.2）。

---

## 1. 测试资产

所有码流由 `tools/vq_encode_delta.py` 从真实 mp4 编码（1280×720 / 256×192，cbsize=1024，
24 fps），`tools/sim/soak_prep.py` 解析帧头、生成并拼接金标、调用 `mk_vqdisk.py` 建镜像。

### 1.1 小分辨率 60 帧流（快速状态覆盖资产）

| 段 | 源 | 帧 | KEY/DELTA | 字节 | 扇区 | SHA-256 |
|---|---|---|---|---|---|---|
| soak_small_0 | screen_d20 0s | 60 | 4 / 56 | 79,398 | 156 | `fdb48dcc72223eb5…` |
| soak_small_1 | screen_d20 20s | 60 | 4 / 56 | 80,400 | 158 | `58106f8c37e9249b…` |
| soak_small_2 | cmp_720p_seg | 60 | 5 / 55 | 185,520 | 363 | `69fcde611a616f73…` |

镜像 `out/soak_small.img`，播放顺序 2→3→1；金标 180 帧拼接（`out/goldens/soak_small`）。
**注**：该 60 帧资产用于播放器级/未来 B 小分辨率支持的覆盖；本轮全链路见 §2.2 的 B 约束。

### 1.2 真实 720p 30 帧流（长稳主资产）

| 段 | 源 | 帧 | KEY/DELTA | KEY 帧号 | 字节 | 扇区 | SHA-256 |
|---|---|---|---|---|---|---|---|
| soak_720_0 | screen_d20 0s | 30 | 3 / 27 | 0,10,20 | 574,268 | 1122 | `d3b24465fb83ba4b…` |
| soak_720_1 | cmp_720p_seg | 30 | 4 / 26 | 0,10,20,25 | 2,013,024 | 3932 | `abcc876208089ce1…` |

长稳镜像 `out/soak_720_same.img` 使用 **同一条真实 30 帧流 `soak_720_0` 的两个目录条目**：
这样 B 的 `render_no` 每段复位时金标仍可精确 `frm % 30`（§2.2）；两个条目仍走完整的
“MENU→选段→PLAY→暂停→恢复→切段”路径。`soak_720_1` 作为不同内容资产保留，不用于本轮
全局金标长稳。

### 1.3 10 帧 720p 辅助流

`out/soak_720_10.yxv2`：10 帧 / KEY 1 + DELTA 9 / 213,812 B / 418 扇区 /
SHA `d5135cd3fa16b5bc…`。它包含 30 帧流的 f0–f9（含 f7 ch=0），本轮用作
**最小复现样本**（单段、无暂停/切段，见 §3.3）。

### 1.4 3 帧调试/坏字节资产

| 段 | 帧 | KEY/DELTA | 字节 | 扇区 | SHA-256 |
|---|---|---|---|---|---|
| soak_720_dbg0 | 3 | 1 / 2 | 162,847 | 319 | `ffe437a04cf0e791…` |
| soak_720_bad | 3 | 1 / 2 | 162,847 | 319 | `e1130051812636de…` |

`soak_720_bad` 由 `soak_720_dbg0` 偏移 50,001（0 基 50,000，KEY 索引区）翻转
1 bit 得到；金标用原始 `soak_720_dbg0` 生成（`out/g720d2`），用于负对照。

---

## 2. a_soak 入口与 B 约束

### 2.1 TB 事件

新增 `a_soak`（`SOAK_GMAX_64`，720p）与 `a_soak_720` 兼容名；`tb_yxvp_bboard.v` 在
`A_SOAK` 下增加事件驱动：

- 事件按 **段号**（`pl_sel_idx`）、**帧号**（已提交帧差）和 **字节偏移**
  （`pl_fed_bytes`）触发；打印
  `SOAK-EVENT t=... op=... seg=... frame=... bytes=... state=... commit=...`。
- `SOAK-STAT` 在每段/每圈结束打印 `hdr_ok / stream_reset / commit / golden / igold /
  drop / cpdeliv / bytes`。
- `SOAK-CHK pause-feed-stable` 验证暂停期间 A 播放器不再前送字节。
- `CR_LOSS_PAUSE/CR_LOSS_GAP` 在暂停/`S_GAP` 窗口强制丢 credit 包，并计数。
- 支持 `CASE=1`（三段 2→3→1 + KEY/DELTA 暂停）、`2`（三圈循环）、`3`（低 credit 切段）、
  `4`（S_DRAIN 期间二次切段）、`5`（BACK→GAP→MENU→换段确认）、`6`（720p 长稳暂停+切段）、
  `7`（DEGRADED 后切段/恢复）、`0`（单段无事件，用于最小复现/负对照）。
- `a_soak_10` 用 `SOAK_GMAX_16` 降 vvp 内存；TB 分帧错误数组
  `igerr_cnt_f/igerr_first_i/gerr_cnt_f/gerr_first_b` 已由 `[0:5]` 改为
  `[0:GMAX-1]`（原实现 gfi≥6 越界，30×2 的 gfi=6/7 必触发）。
- `IXTR-STRT/DONE/SWAP/REGION` 逐帧打印 `ixdec` 帧边界与 `ixbuf` 的
  commit/render/phase/pend/cp_i，用于 f7 疑点定位。

### 2.2 B 侧硬约束（本轮发现，未改 B RTL）

小分辨率全链路不可直接使用：

1. `yx_b_ix_seq_wr` 的 `GPN = NB/128` 是整数除，要求每帧块数 `NB % 128 == 0`；
   320×180 的 NB=3600 会把末 16 个索引永远留在窗尾（实测 `IGOLDEN` X、commit 卡死）。
2. B 顶 `FB_WB = 2W` 字，必须能被 256 字 SDRAM 突发整除；320 的 640 不满足。
3. `yx_b_scanout` 的 `HACTIVE/VACTIVE` 写死 1280×720；小分辨率需要改 B RTL 才能扫出。

因此本轮 **未改 B RTL**，小分辨率 60 帧资产不做全链路门禁；全链路长稳统一用 720p
（30 帧/段）。小分辨率状态组合的播放器级覆盖由现有 `a_player`（3 段、暂停/切段/
循环/空目录/15 项/回绕）承担。

---

## 3. 结果

### 3.0 统一判据对照（截至本次窗口）

| 判据 | 结果 |
|---|---|
| `TB-SUMMARY: ALL PASS` | **未达到**：30×2 无 summary（进程终止）；10 帧复现未到 GATE（收尾中止） |
| `golden=0` / `igold=0` | 30×2 在 f7 出现错位；TB 分帧数组越界已修复，干净复现未到 f7，**未定性** |
| `scan=0` / `axerr=0` / `xz=0` | 未到 GATE；已跑部分 `FRAME #` 的 `errs=0`，不算通过 |
| `drop=0` | 30×2 至 t=15M 为 0；未完成全段 |
| `hdrerr=0` / `cperr=0` | 未到 GATE；日志中未见 |
| commit 单调无回退 | 30×2 的 0→9 单调；未完成 |
| A bytes = Σ 段 `byte_len` | 未到 GATE；`sent` 与流偏移一致 |
| B decoded frames = expected | 未到 GATE；30×2 日志呈 f7 起超前，未定性 |
| 暂停期间无新视频字节 | 30×2 `SOAK-CHK pause-feed-stable bytes=357980` **通过** |
| 切段前旧请求排空 | 未跑到切段 |
| 默认段间静默 100 ms | 代码默认 `GAP_CYC=5,000,000`（100 ms@50M）未改；`A_PLAYER` 的 TB 实例覆写为 2,000,000（40 ms，测试参数，> B 实测 33 ms 排空 + 0.5 ms 看门狗），默认构建不变 |

### 3.1 720p 3×2 调试样本（先跑最小可判别）

`CASE=6`，同一条 `soak_720_dbg0` 3 帧流两个条目，暂停一次：

```
SOAK-EVENT ... op=720-pause seg=0 frame=0 bytes=147996 state=5
SOAK-CHK pause-feed-stable bytes=147996
SOAK-EVENT ... op=resume seg=0 frame=1 bytes=147996 state=5
GATE-ALOOP hdr_ok=2 stream_reset=1 commit=5 nonmono=0
GATE dec_frames=6 frames_done=6 bands=1080 golden=0 igold=0 cperr=0
     cpdeliv=229956(want 229956) drop=0
GATE-ETH ok=227(want 227) drop=0 bytes=325694(want 325694)
=== TB-SUMMARY: ALL PASS ===
```

日志：`out/sim/soak_720_dbg_same_v3.log`。该样本验证了事件注入、暂停 feed 稳定、
两段切换、金标/索引/计数门禁。

### 3.2 720p 30×2 长稳：出现 f7 金标错位，**尚未定性**（TB 越界已修复，复现未到 f7）

`CASE=6`，同一条 `soak_720_0` 两个目录条目，30 帧/段，暂停一次（`PAUSE_BYTE1=357977`，
即第 15 帧帧头）。日志 `out/sim/a_soak_20261204_135159_sim.log` /
`out/sim/p7g2_720_final_console.log`。

实际结果（帧号均为 TB 的全局金标帧号）：

```
IGOLDEN-ERR f=7 w=1 i=1745 sdram=00000287 exp=018b
IGOLDEN-ERR f=7 w=1 i=2064 sdram=00000287 exp=0002
...
GOLDEN-ERR b=5  w=290 sdram=00c700a6 exp=00c70086
GOLDEN-ERR b=6  w=288 sdram=00c700a6 exp=00c700c7
...
GOLDEN-ERR b=142 w=16 sdram=00c700a6 exp=00c700c7
```

- `f=7` 是 `soak_720_0` 中**第一个 changed=0 的 DELTA 帧**（帧头 `01 000000 00`，
  bitmap 全 0，帧长 7,205 B）。
- 把 `idx.mem` 逐帧对比可确认：`sdram=0x287/0x2e` 正是**金标第 8 帧**在
  i=1745/2064/2066/2386/4297/4616/4618/4938 的值；`exp=0x18b/0x0002` 是第 7 帧
  （= 第 6 帧，ch=0）的值。8 条打印全部命中第 8 帧的 17 个变更索引中的前 8 个。
- FB 侧 7 条打印 `sdram=00c700a6` 是金标第 8 帧的像素值，
  `exp=00c70086/c7` 是第 7 帧；后续还有一条反过来的
  `sdram=00c70086 exp=00c700a6`（第 9 帧的像素对第 8 帧金标），
  即日志呈现“渲染从 f7 起稳定超前流一帧”。

**但这条错位不能直接归因于 B。** 本 TB 的分帧错误数组
`igerr_cnt_f / igerr_first_i / gerr_cnt_f / gerr_first_b` 原为 `[0:5]`；
`igold_cmp` 每次都用 `gfi_l` 写 `igerr_cnt_f[gfi_l]`，30×2 的 gfi=6/7 已越界
（10/30 帧流必然触发）。已改为 `[0:GMAX-1]`、初始化循环改到 GMAX；同时给 10 帧
复现加 `SOAK_GMAX_16` 降 vvp 内存（30×2 的 `SOAK_GMAX_64` 约 2.8 GB，10 帧的
GMAX16 约 1.8 GB）。该越界是否污染了 f7 的比对、或导致 30×2 在 t=15M 终止，
尚不能排除。

干净复现（`a_soak_10`：10 帧、单段、`CASE=0`、`SOAK_GMAX_16`、无暂停/切段）已
重跑，日志 `out/sim/a_soak_10_20261204_160023_sim.log`；到 t=3.5M（f2 已提交、
f3/f4 挂起）被本轮收尾中止，**未到 f7**。因此 f7 错位尚未在干净 TB 上复现，
**既不能写成 PASS，也不能写成已确认的 B bug**。

**嫌疑机制（非结论，B RTL 本轮未改）**：`yx_vp_ixbuf` 只缓存 `frame_started`
（`pend_v/pend_kind`），`frame_done` 不缓存。ch=0 的 DELTA 帧解码极快，
其 `frame_done` 若落在上一帧 `PH_COPY` 的剩余拷贝期间，该脉冲可能被上一帧的
`cp_fd` 吃掉；等挂起帧真正开始 COPY 时已无 `frame_done`，合并引擎可能把
**下一帧的补丁**并进当前挂起帧。该机制可解释“3 帧调试样本（不含 ch=0）PASS、
f7 起错位”，但需要干净复现的 `IXTR-STRT/DONE/SWAP` 轨迹确认。

运行在 t=15,000,000（clk100 拍）处被外部终止（包装超时/进程退出，`EXIT=1`，
无 `TB-SUMMARY`/`VERDICT`；不是 TB 正常收尾），不是测试自身判据的结论；
但金标错位发生在 t≈11.25M，早于终止，且与暂停/切段无关
（暂停在 `bytes=357980`，即第 15 帧帧头；首次错位在帧 7）。

### 3.3 最小复现（10 帧，单段，无暂停/切段）：**未完成**

为排除暂停/切段因素，新增 `a_soak_10`：`out/soak_720_10.yxv2`（帧 0–9，
与 30 帧流同源，含 f7 ch=0），单目录条目、`CASE=0`、`FPP=10`、`SOAK_GMAX_16`，
并加 `IXTR-STRT/IXTR-DONE/IXTR-SWAP/IXTR-REGION` 逐帧观测。

已重跑两次：
- `a_soak_10_20261204_152723_sim.log`（GMAX64，未修数组越界）：到 t≈4.5M 进程
  消失，未到 f7；该次运行本身不计结果。
- `a_soak_10_20261204_160023_sim.log`（GMAX16，数组已改 `[0:GMAX-1]`）：到
  t=3.5M（f2 提交、f3/f4 挂起、无金标错）被本轮收尾中止，**未到 f7**。

因此“暂停/切段无关、属于 B 帧边界”的结论**尚未成立**；需要把 10 帧运行跑到
f7/f8 再定性。

### 3.4 负对照（本轮新入口）

- **段间静默不足**：`a_loop_gapneg`（`a_loop` 2 圈 `+GAP_CYC=20000`，0.4 ms <
  B 0.5 ms 看门狗）必须 `hdr_ok=1/rst=0` 并 FAIL。
- **坏码流字节**：把 `soak_720_dbg0` 偏移 50,001 的 1 bit 翻转，用原 3 帧金标跑
  `a_soak_bad`（`CASE=0`），必须 `golden>0/igold>0` 并 FAIL。
- 两条负对照结果待补（见 §5）。

---

## 4. 运行纪律

- 长仿真串行、后台；同一时刻最多一个；60 s 监视脚本（`out/sim/a_soak_10_monitor2.log`）
  加会话内人工检查；所有等待都有 WD 上界，无无上限等待。
- 所有日志唯一命名（`out/sim/soak_*`），不覆盖旧日志；不修改 PASS 判据。
- 未 bitgen、未烧录；B 板 RTL/约束未进入提交。

---

## 5. 待补与边界

- 720p 30×2 长稳：**出现 f7 金标错位，尚未定性**（见 §3.2）。TB 的分帧数组
  `[0:5]` 越界已改为 `[0:GMAX-1]`；干净 10 帧复现到 t=3.5M 收尾中止，未到 f7。
  在复现/定性前，本文件不把它写成 PASS，也不把它写成已确认的 B bug。
- 负对照：GAP 不足与坏字节两条已建入口但**未跑**；若负对照 PASS（即未按预期失败），
  本轮判据无效，按用户要求不计入。
- 三段 2→3→1、三圈循环、低 credit/暂停/GAP credit 丢失、DEGRADED 切段：
  这些用例的 10/30 帧流都含 ch=0，可能触发同一 f7 疑点；本轮未跑，不写 PASS。
  已执行的只有 3 帧调试样本（无 ch=0，ALL PASS）与最小复现的启动段。
- 暂停位置：30×2 的暂停是 `PAUSE_BYTE1=357977`（f15 帧头，DELTA），3×2 调试样本
  停在 f1（DELTA）；**KEY 帧中点暂停未执行**（需要 f10 内偏移，如 250,000），
  留待复现/修复后补跑。空目录/15 项/回绕/非 512 尾由既有 `a_player` 覆盖，
  本轮未重跑（A RTL 未改）。
- 切段内容：长稳两个目录条目是同一条 `soak_720_0`。不同内容的 `soak_720_1` 在 B
  段间 `render_no` 复位处无法与单一全局金标对齐（§1.2），因此“切到不同内容并完整
  播放”未覆盖；切段机制/字节路径仍走完整 MENU→PLAY→暂停→GAP→PLAY。
- 段间静默：代码默认 `GAP_CYC=5,000,000`（100 ms@50M）未改；`A_PLAYER` 的 TB 实例
  为 720p 排空覆写为 2,000,000（40 ms，测试参数），**100 ms 默认值未在仿真中实测**。
  40 ms 仍大于 B 实测 33 ms 排空 + 0.5 ms 看门狗。
- B 侧修复方向（**未实施、未确认**，供复现后使用）：`yx_vp_ixbuf` 需要把
  `frame_done` 与挂起帧一起缓存（`pend_fd`），或在挂起帧未启动期间禁止下一帧
  `frame_started` 覆盖 `pend_v`；修复后需重跑 B 五入口、a_loop/a_player_l3 与 30×2。