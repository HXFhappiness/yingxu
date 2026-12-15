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
| `TB-SUMMARY: ALL PASS` | **修复后 15 个正向入口全 PASS**：`a_soak_10`×2、`a_soak_3x2`、p7 六档、`p6_e2e`、B 五入口（§3.6 链 4）。30×2 未用修复后 RTL 重跑 |
| `golden=0` / `igold=0` | 修复后 `a_soak_10`、`a_soak_3x2`、p7 六档均 `golden=0 igold=0`（f7/f8/f9 窗口正确，§3.3）；负对照 `a_soak_bad` 为 24/3（按预期） |
| `scan=0` / `axerr=0` / `xz=0` | 修复后全部正向入口 `scan=0 axerr=0 xz=0` |
| `drop=0` | 修复后全部正向入口 `drop=0`（含 30×2 入口的 3×2、六档 credit、`eth_stress`） |
| `hdrerr=0` / `cperr=0` | 修复后正向入口全 `hdrerr=0 cperr=0`、无 `IXBUF-CPERR`；3×2 早期超看门狗那两跑曾为 `hdrerr=1`（§3.6，参数问题已修） |
| commit 单调无回退 | 全部正向入口 `nonmono=0`（10 帧 0→9、3×2 0→5、B 入口 0→4） |
| A bytes = Σ 段 `byte_len` | 10 帧 213812、3×2 325694、B 入口 297989、负对照 312776 全部与期望一致 |
| B decoded frames = expected | 10 帧 10/10、3×2 6/6、B 入口 5/5（未修复时 f7 被 f8 覆盖跳过） |
| 暂停期间无新视频字节 | `a_soak_3x2` `SOAK-CHK pause-feed-stable bytes=147995` **通过**（§3.6）。只覆盖帧头内 400 us 暂停；板上秒级暂停 A/B 两侧均有缺陷（§5） |
| 切段前旧请求排空 | `a_soak_3x2` **通过**：`hdr_ok=2 rst=1 commit=5`、`cpdeliv=229956`（§3.6） |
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

日志：`out/sim/soak_720_dbg_same_v3.log`（当时暂停落在 f1 帧头内的 147996；现入口
`PAUSE_BYTE1=147992`，同样停在 f1 帧头内，见 §3.6）。该样本验证了事件注入、
暂停 feed 稳定、两段切换、金标/索引/计数门禁。

### 3.2 720p 30×2 长稳：f7 错位，**定性为 RTL 帧边界问题（已修复；10 帧干净复现已 ALL PASS，30×2 未用修复后 RTL 重跑）**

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

本 TB 的分帧错误数组原为 `[0:5]`，`igold_cmp` 用 `gfi_l` 写 `igerr_cnt_f[gfi_l]`，
30×2 的 gfi=6/7 已越界；已改为 `[0:GMAX-1]`、初始化循环改到 GMAX，并加
`SOAK_GMAX_16` 降 vvp 内存。**该越界是独立的 TB bug，已修；它不是 f7 内容错位的
解释**——数组修好后，干净 10 帧复现仍然在 f7 出错（见 §3.3）。

### 3.3 最小复现（10 帧，单段，无暂停/切段）：未修复 FAIL → 修复后 ALL PASS

`a_soak_10`：`out/soak_720_10.yxv2`（帧 0–9，与 30 帧流同源，含 f7 ch=0），
单目录条目、`CASE=0`、`FPP=10`、`SOAK_GMAX_16`，`+STOP_ON_ERR=1`，并加
`IXTR-STRT/IXTR-DONE/IXTR-SWAP/IXTR-REGION` 逐帧观测。

**未修复 RTL 的干净复现**（`out/sim/a_soak_10_20261205_160120_sim.log`，到 f7 首错后
保留到 9 帧再停）：

```
IXTR-STRT t=807130900000 fno=8 kind=1 commit=5 rno=5 ph=1 pend=0
IXTR-DONE t=819371900000 fno=8 commit=5 rno=5 ph=1 pend=1 cpi=0 cfd=1
IXTR-STRT t=819372000000 fno=9 kind=1 commit=5 rno=5 ph=1 pend=1
IXTR-SWAP t=975875900000 commit=6 rno=5 act=0 dst=57600
IXTR-DONE t=1100868000000 fno=9 commit=6 rno=6 ph=1 pend=0 cpi=7807 cfd=0
SOAK-STOP-REQ t=1144635400000 kind=IX f=7 w=1 i=1745 sdram=00000287 exp=018b
...
=== TB-SUMMARY: FAIL (stop-on-err f=7) ===
```

- f7（fno=8）在 f6 的 `PH_COPY` 期间宣布（`ph=1`）；它的 `frame_done` 到达时
  `ph=1 / pend=1 / cpi=0 / cfd=1`：**f7 的 done 被 f6 的 `cp_fd` 吃掉**。
- 紧接着 f8（fno=9）也在同一 COPY 期间宣布（`pend=1`），单槽 `pend_v` 被 f8
  覆盖；f6 SWAP 直接启动 f8（commit=6），**f7 整帧被跳过**。TB 的 gfi=7 窗口
  因此是 f8 的写入，`sdram=f8 / exp=f7`。
- 这是 **RTL 问题**：`yx_vp_ixbuf` 的单槽 `pend_v/pend_kind` + `frame_done`
  不缓存；`yx_vp_ixdec` 的 `S_HDR0` 不看 `ix_rdy`，ch=0 帧无补丁、skid 不背压，
  解码器可在上一帧 COPY 尾部连续宣布两帧。

**修复（B RTL，最小，不动合并流/补丁算法）**：

> 范围说明：原怀疑的“挂起帧的 `frame_done` 未缓存”属实，但它**单独修不了 f7**——
> f7 的直接丢失机制是单槽 `pend_v` 被第三帧 f8 覆盖（挂起项本身没了，缓存 done
> 也无处可挂）。所以修复 = done 缓存（ixbuf）+ 帧头背压（ixdec，1 个条件）。
> 后者略超出“仅 ixbuf frame_done 路径”的原定范围，故在此明示。

1. `yx_vp_ixbuf.v`：新增 `pend_fd`；`frame_done` 统一做归属判定——当前 COPY 尚未
   见 done（`cp_fd=0`）则归当前帧，否则归挂起帧记入 `pend_fd`；挂起帧 COPY 启动
   时 `cp_fd <= pend_fd | frame_done`（含 SWAP 当拍到达的 done）；`PH_READY` 的
   `frame_done` 仅在无挂起帧时启动 DRAIN。
2. `yx_vp_ixdec.v`：`S_HDR0`（新帧首字节）加 `ix_rdy` 门控——`stream_ready` 与
   FSM 的 `get` **必须同条件**（`get = want_byte & stream_valid` 本就不含
   `stream_ready`）。ixbuf 不能接帧时解码器不宣布下一帧，从源头消除 `pend_v`
   覆盖。带此门控后，正常流程里新帧只在 `PH_READY` 被宣布、不再进入挂起路径；
   `pend_fd` 作为挂起路径的正确性兜底由单测覆盖。
3. 合并流/补丁算法未改。

**一次失败的中间版本（已回退，留作记录）**：`a_soak_10_20261205_171739` 只把
`ix_rdy` 加进 `stream_ready`，FSM 仍按 `get` 吞帧头 → 上游不前移、码流自 f2 帧头起
整体错位 1 字节，f2 即 FAIL（`IGOLDEN-ERR f=2 i=3240 sdram=0000001e exp=0035`，
f3 `IXTR-STRT ... fno=4 kind=0`；`MACPKT room` 从 f2 起差 1、A 侧 `sent` 少
1 字节）。与未修复日志逐行对比，分叉点正是该门控那一拍，`pend_fd` 无关。
联合单测 `tb_ixdec_ixbuf` 对该版本同样 FAIL（见 §3.4），此类实现错误已被覆盖。

单测：`tb_ixbuf_ch0`、`tb_ixdec_ixbuf` 基线 RED → 修复后 GREEN（§3.4）。

**修复后的同一位置**（`out/sim/a_soak_10_20261205_185246_sim.log`）：

```
IXTR-STRT  t=807130500000 fno=7 kind=1 commit=5 rno=5 ph=0 pend=0
IXTR-DONE  t=819371800000 fno=7 commit=5 rno=5 ph=1 pend=0 cpi=0 cfd=0
IXTR-SWAP  t=975875900000 commit=6 rno=5 act=0 dst=57600
IXTR-STRT  t=975876000000 fno=8 kind=1 commit=6 rno=6 ph=0 pend=0
IXTR-REGION t=975889900000 w=0 gfi=6 gfil=6 commit=6 rno=6
IXTR-DONE  t=988117000000 fno=8 commit=6 rno=6 ph=1 pend=0 cpi=0 cfd=0
```

- 每帧都在上一帧 SWAP 后一拍、ixbuf 处于 `PH_READY`（`ph=0`）时才被宣布；f7
  （fno=8）的 done 落在 f7 自己的 COPY（`pend=0`），不再被 f6 的 `cp_fd` 吃掉，
  f8 也没有机会在同一 COPY 期间覆盖它。
- f0–f6 的 SWAP/REGION 时刻与未修复运行**逐拍相同**：门控没有改变本 TB 流水线
  的帧节奏（瓶颈是 band 渲染抢占 RD2 读口让 COPY 饥饿，而不是解码器的提前量）。

**修复后 `a_soak_10` 结果**（`out/sim/a_soak_10_20261205_185246_sim.log`，20:18:31）：

```
A-LOOP done t=1619965600000 frames=10 hdr_ok=1 stream_reset=0 commit=9 a_pkt=148 a_byte=213812
GATE dec_frames=10(want 10: OK) frames_done=10(want 10: OK) bands=1800(want 1800: OK) golden=0(want 0: OK) scan=0(want 0: OK) xz=0(want 0: OK) mem=115200/921600(want >0: OK) igold=0(want 0: OK) cperr=0(want 0: OK) cpdeliv=517913(want 517913: OK) cploads=9 hdrerr=0(want 0: OK) axerr=0(want 0: OK) axlines=6214(want >=720: OK) mutex=0(want 0: OK) dstall=6950(want 0: OK)
GATE-ETH ok=148(want 148=A.pkt: OK) drop=0(want 0: OK) bytes=213812(want 213812=1*len: OK) a_bytes=213812
=== TB-SUMMARY: ALL PASS ===
```

- 全程 `IGOLDEN-ERR / GOLDEN-ERR / SOAK-STOP / IXBUF-CPERR` 计数为 0；10 个索引窗
  gfi=0..9 逐一在 commit=0..9 之后校验通过，f7（gfi=7）在 commit=7。
- f8（fno=9）、f9（fno=10）相对未修复运行整体后移一个帧间隔（f8 的 DONE 由
  1100868000000 → 1269613500000，`cpi=7807` 相同）：未修复时少的那一帧回来了。
- **P7-g2a 的 PASS 条件全部满足**：a_soak_10 到 f9 ALL PASS、golden=0、igold=0、
  drop=0；f7/f8 的 IXTR 与金标帧号一致（§3.3 上方轨迹）；`tb_ixbuf_ch0` 有
  RED→GREEN 记录（§3.4）。

其余回归（§3.6）继续串行执行；30×2 待回归链通过后再决定是否重跑。

### 3.4 P7-g2a 定性进展（2026-12-05）

**金标侧已排除**：`tools/sim/check_soak_golden.py` 用独立 Python 解码
`soak_720_10.yxv2`（帧头 → bitmap → changed 索引），逐帧重建索引窗并与
`out/g7210one/idx.mem` 对比：f0–f9 全部 `mismatch=0`；f7 是 `DELTA ch=0`、
帧长 7,205 B；f7 与 f8 在 17 个索引上不同。日志里 8 条 `IGOLDEN` 的
`exp=0x18b/0x0002` 确实是 f7，`sdram=0x287/0x002e` 确实是 f8（i=1745/2064/
2066/2386/4297/4616/4618/4938 逐一对上）。**金标生成与 TB 帧号没有错位。**
日志：`out/sim/p7g2a_golden_check.log`。

**单元级 RED→GREEN**（以基线 `e629f6e` 的 RTL 为 RED，`git show` 取出后同 TB 编译）：

| 单测 | DUT | 基线 e629f6e | 修复后 |
|---|---|---|---|
| `tb/tb_ixbuf_ch0.v`（NB=128） | 仅 `yx_vp_ixbuf` | FAIL errors=3 | PASS |
| `tb/tb_ixdec_ixbuf.v`（NB=512，CP_LAT=20） | `yx_vp_ixdec`+`yx_vp_ixbuf` | FAIL（frame skipped） | PASS |

`tb_ixbuf_ch0` 直接驱动 `frame_started/frame_done`，覆盖 done 归属的两条路径：
- 场景 A：f0 DELTA COPY 尾部仍未排空；f1（ch=0）在 f0 COPY 期间宣布，f1 的
  `frame_done` 先于 f1 自己的 COPY 到达；随后 f2 的补丁不得进入 f1 的合并流。
- 场景 C：挂起帧的 `frame_done` 恰在 `PH_SWAP` 当拍到达，必须被该帧 COPY 继承。

基线：

```
IXBUF-CH0-ERR i=5 got=0222 want=0000
IXBUF-CH0-ERR i=10 got=0333 want=0000
IXBUF-CH0-ERR scenarioC: frame2 never committed (phase=1 cp_i=0 cp_fd=0)
=== TB-IXBUF-CH0: FAIL errors=3 ===
```

只加 `pend_fd`、SWAP 当拍不加 `| frame_done` 时场景 C 仍挂起
（`frame4 never committed`，FAIL errors=1）；当前修复 `=== TB-IXBUF-CH0: PASS ===`。

`tb_ixdec_ixbuf` 是 f7 的真实场景——解码器必须在环内，ixbuf 单测复现不了
“一次 COPY 尾部连宣布两帧”：f0 DELTA（1 个补丁）的 COPY 仍在跑，解码器接连
解完 f1、f2（均为 ch=0，skid 永不背压）并宣布，单槽 `pend_v` 被覆盖：

```
TRC-STRT t=11015000 fno=2 kind=1 commit=65535 ixph=1 pend=0 cfd=1 cpi=4
TRC-DONE  t=21945000 fno=2 commit=65535 ixph=1 pend=1 cfd=1 cpi=51
TRC-STRT t=21955000 fno=3 kind=1 commit=65535 ixph=1 pend=1 cfd=1 cpi=51
TRC-STRT t=32895000 fno=4 kind=1 commit=65535 ixph=1 pend=1 cfd=1 cpi=99
IXDEC-IXBUF-ERR frame=1 base=512 i=5 got=0222 want=0000
IXDEC-IXBUF-ERR frame=1 base=512 i=10 got=0333 want=0000
IXDEC-IXBUF-ERR timeout: want commit=2 but commits=1 dec_frames=4
=== TB-IXDEC-IXBUF: FAIL (frame skipped) ===
```

即 4 帧只提交 2 次、f1 窗口串入 f3 的补丁。修复后每帧都在上一帧 SWAP 之后、
ixbuf 处于 `PH_READY`（`ixph=0`）时才被宣布，4 次提交逐窗校验通过：
`=== TB-IXDEC-IXBUF: PASS ===`。对“只门控 `stream_ready`”的中间版本，该单测
同样 FAIL（`fno=3 kind=0`、`dec_frames=3`，即字节错位）。

记录日志（均为唯一命名，早期几版测试台自身有 bug 的中间日志不作为记录）：
`out/sim/tb_ixbuf_ch0_{red,pendfd_only,green}_20261205_1940.log`、
`out/sim/tb_ixdec_ixbuf_{red,badgate,green}_20261205_1905.log`。

**全链路**：未修复 `a_soak_10` 在 f7 首错并按 STOP_ON_ERR 停（§3.3）；修复后
`a_soak_10` ALL PASS（§3.3），回归链 `tools/sim/p7g2a_reg_chain.sh`（sdctrl_sanity →
a_soak_10 → a_soak_3x2 → p7 六档 → B 六入口 → 负对照两项）串行执行中，逐项结果见 §3.6。

### 3.5 负对照（本轮新入口）

- **段间静默不足**：`a_loop_gapneg`（`a_loop` 2 圈 `+GAP_CYC=20000`，0.4 ms <
  B 0.5 ms 看门狗）必须 `hdr_ok=1/rst=0` 并 FAIL。
- **坏码流字节**：把 `soak_720_dbg0` 偏移 50,001 的 1 bit 翻转，用原 3 帧金标跑
  `a_soak_bad`（`CASE=0`），必须 `golden>0/igold>0` 并 FAIL。
- 两条负对照在链 4 末尾执行，**都按预期 FAIL**（`NEG-OK`）：
  - `a_soak_bad`：`GATE ... golden=24(want 0:BAD) igold=3(want 0:BAD)`，其余门禁
    （`hdr_ok/commit/cpdeliv/drop/bytes`）全 OK —— 坏字节只让金标失败，没有连带
    其它判据，说明门禁能定位内容错误。
  - `a_loop_gapneg`：`hdr_ok=1(want 2:BAD) stream_reset=0(want 1:BAD)
    commit=2(want 3:BAD) dec_frames=3(want 4:BAD) golden=303500`，而 `drop=0`、
    `bytes=312776(want 312776: OK)`——字节全到但 B 没有重同步，第二段的帧头被当
    帧体，与“段间静默必须 > 看门狗”的设计一致。
  - 结论：两条负对照证明判据没有被放松，正对照的 PASS 有判别力。

### 3.6 修复后回归（`tools/sim/p7g2a_reg_chain.sh`：串行、首个非 PASS 即中止）

链日志每次运行写独立目录，不覆盖。同一份 B RTL（`yx_vp_ixdec.v`/`yx_vp_ixbuf.v`，
即分支 `p7g2a-f7-frame-boundary` 的 `c302495`）共跑四条链：

- **链 1** `out/sim/p7g2a_chain_20261205_185238/chain.log`：sdctrl_sanity PASS →
  a_soak_10 **ALL PASS** → a_soak_3x2 在 resume 后 A 侧停发，人工终止，链中止
  （原因见本节末“第一跑”，A 侧既有问题，与 B 修复无关）。
- **链 2** `out/sim/p7g2a_chain_20261205_204511/chain.log`：a_soak_10 第二次独立
  **ALL PASS**（GATE 各项与链 1 完全相同，到 f7 DONE 的 30 行 IXTR 逐行相同）→
  a_soak_3x2 金标错位，人工终止（见本节末“第二跑”，暂停长度超过 B 看门狗）。
- **链 3** `out/sim/p7g2a_chain_20261205_224903/chain.log`：`P7G2A_SKIP` 跳过
  sdctrl_sanity / a_soak_10，a_soak_3x2 仍失败（暂停 0.8 ms，见下）。
- **链 4** `out/sim/p7g2a_chain_20261206_124748/chain.log`：`PAUSE_CYC=20000`
  （400 us）修正后，a_soak_3x2 **ALL PASS**，链继续跑 p7 六档 / B 六入口 /
  负对照。逐项：

| # | 入口 | 覆盖 | 结果 | 日志（`out/sim/`） |
|---|---|---|---|---|
| 1 | `sdctrl_sanity` | B 板 SDRAM 控制器回环（不含 vp RTL） | PASS（链 1、链 2） | `sdctrl_sanity_20261205_185238` |
| 2 | `a_soak_10` | 720p 10 帧单段，含 f7 ch=0 | **ALL PASS ×2**（链 1、链 2） | `a_soak_10_20261205_185246`、`_204520` |
| 3 | `a_soak_3x2` | 720p 3 帧×2 条目，暂停（f1 帧头，400 us）+切段 | 链 1 卡死（A 侧）；链 2/3 金标错位（暂停超看门狗）；**链 4 ALL PASS** | `a_soak_3x2_201833`、`_221654`、`_224906`、`_20261206_124751` |
| 4 | `p7_credit default` | credit 回传闭环（默认） | ALL PASS（14:18:09） | `chain_..._124748/p7_default.log` |
| 5 | `p7_credit cap0rel` (`CR_CAP=0 CR_CAP_REL=3000`) | credit 上限/释放 | ALL PASS（14:59:48） | `p7_cap0rel.log` |
| 6 | `p7_credit cap4096` | credit 上限 4096 | ALL PASS（15:37:08） | `p7_cap4096.log` |
| 7 | `p7_credit cap8192` | credit 上限 8192 | ALL PASS（16:12:39） | `p7_cap8192.log` |
| 8 | `p7_credit loss7` (`CR_LOSS=7`) | credit 丢包 | ALL PASS（16:48:37） | `p7_loss7.log` |
| 9 | `p7_credit silent20` (`CR_SILENT=20000`) | credit 静默 | ALL PASS（17:31:06） | `p7_silent20.log` |
| 10 | `p6_e2e` | 板 A 发送器 → GMII → 板 B 全链路 | ALL PASS（18:19:41） | `p6_e2e_20261206_173109` |
| 11 | `bboard_key` | KEY-only 合成流金标 | ALL PASS（18:31:51） | `bboard_key_20261206_181941` |
| 12 | `bboard_sys` | B 板 SYS 集成（真实 720p 5 帧） | ALL PASS（18:44:00） | `bboard_sys_20261206_183153` |
| 13 | `bboard_sys_eth` | UDP 码流 → 解码/渲染/扫描 → HDMI AXIS | ALL PASS（19:03:12） | `bboard_sys_eth_20261206_184403` |
| 14 | `eth_stress` | 线速灌包吞吐压力 | ALL PASS（19:11:02） | `eth_stress_20261206_190313` |
| 15 | `eth_rx` | 以太网入口独立验收 | ALL PASS（19:11:50） | `eth_rx_20261206_191102` |
| 16 | 负对照 `a_soak_bad` | KEY 索引区坏 1 bit，必须 FAIL | **FAIL 如预期**：`golden=24 igold=3`，其余门禁全 OK | `a_soak_bad_20261206_191150` |
| 17 | 负对照 `a_loop_gapneg` | 段间静默 0.4 ms < 0.5 ms 看门狗，B 不得重同步 | **FAIL 如预期**：`hdr_ok=1(want 2) rst=0(want 1) commit=2(want 3) dec_frames=3(want 4) golden=303500` | `a_loop_gapneg_20261206_193021` |

链 4 结论：`=== P7G2A CHAIN DONE Sun Dec 6 20:50:31 2026 ===`，15 项正向全 PASS、
2 项负对照按预期 FAIL，链脚本按设计走完全程（未触发 ABORT）。

更早的 `out/sim/p7g2a_reg_chain_171739_prefix.log` 是只门控 `stream_ready` 的坏版本，
a_soak_10 在 f2 FAIL 后链即中止，留作 §3.3 的记录。

**a_soak_3x2 第一跑卡死：A 侧既有问题，与 B 修复无关（已用基线 B RTL 对照）**

- 现象（`a_soak_3x2_20261205_201833`）：暂停落在 147,999 字节，`SOAK-CHK
  pause-feed-stable` 通过；t=0.72M `op=resume` 后 A 侧再无任何 `MACPKT`，
  `a: byte=147999` 到 t=2.5M 不变，B 侧 `room=16384`（FIFO 空，不是 B 在背压）。
- 对照：把 `e629f6e` 的 `yx_vp_ixdec.v`/`yx_vp_ixbuf.v` 换回去重新编译同一入口
  （`p7g2a_3x2_baselineB_20261205_2042`，仅把 WD 降到 2.5M 的诊断跑）：**完全相同**，
  resume 后至 t=1.0M `MACPKT` 数为 0。
- 根因：`yx_a_vq_sender.v` 的“兜底：流被截断时不要在窗口里死等”（P6 `319bb00`）：
  `if (paced && src_idle_flush && !src_valid) ps <= PS_DONE;`。`paced` = 正在
  发码本/帧体，`src_idle_flush` = 源空闲 ≥4096 拍（32.8 µs）。用户暂停让源空闲
  几十毫秒，被当成段尾 → `PS_DONE` 只认新段首字节 `'Y'`，恢复后到来的帧体字节
  永远不被接收 → A 永久停发。
- 为什么以前没暴露：`soak_pp` 比触发点晚 3 拍（实测 +3 字节）。30×2 的
  `PAUSE_BYTE1=357977` 停在 357980，仍在 f15 帧头（357977..357981）内——帧头是
  直通态，`paced=0`，不触发兜底；旧的 3×2 通过样本（`soak_720_dbg_same_v3`）
  暂停在 147996，也在 f1 帧头内。`a_player_l3` 没有暂停用例。**帧体暂停从未被
  任何通过的用例覆盖过**，而帧体占码流 ~100%，板上按暂停几乎必然落在帧体。
- 处置：`a_soak_3x2` 的 `PAUSE_BYTE1` 147996 → 147992（实际停在 ~147995，f1 帧头
  内，左右各留 2 字节余量），与本入口“停在 f1 帧头”的原意及 30×2 的暂停位置一致；
  金标/计数/`pause-feed-stable` 判据均未改。**A 侧问题本身未修**（超出 P7-g2a
  范围，涉及 A 板 RTL），记入 §5 待决。

**a_soak_3x2 第二/三跑（链 2 `_221654`、链 3 `_224906`）：金标错位——暂停超过 B 的
字节到达看门狗**

- 现象：暂停落在 147,995（f1 帧头内），`pause-feed-stable` 通过，resume 后 A 侧
  立刻把本段发完（t=0.75M 已 `byte=162847`）；但 B 侧 f1（fno=2）始终没有
  `IXTR-DONE`，索引写计数 `ivc` 不再增长，到 A 播完第 0 段时 `commit=0 cpdeliv=0`。
  第 1 段的 `YXV2` 到来后 `stream_reset`，解码器把第 1 段的 KEY 的补丁并进了 f1
  那个卡住的 COPY（`IXTR-DONE fno=3 ... cpi=57593 cfd=0`），此后整条帧序列错位：
  `IGOLDEN-ERR f=1 w=1 i=788 sdram=00000287 exp=018b`。签名与 f7 相同，机制不同。
- 根因：TB 为缩短仿真把 `yx_b_hdr_parse` 的看门狗 `defparam` 成 50,000 拍 @clk100
  （500 us；板上默认 5,000,000 拍 = 50 ms，`tb_yxvp_bboard.v`），而入口的暂停超过了它。
  **注意 `PAUSE_CYC` 的单位是 `ref_clk`（50 MHz，20 ns）周期，不是 clk100**：
  链 2 的 200000 = 4 ms、链 3 的 40000 = 0.8 ms，都 > 500 us；旧 v3 通过样本用的是
  20000 = 400 us。链 3 的 `GATE ... hdrerr=1` 正是看门狗触发后 `S_MAGIC` 校验失败的
  证据。暂停期间 hdr_parse 就按“段尾”回到
  `S_MAGIC`，恢复后的本段余下字节被当成垃圾吞掉——所以 B 的 FIFO 一直空、A 能
  把整段发完，而解码器停在 f1 的帧头里等字节。
- 旁证：第 0 段内 `hdr_ok=1 rst=0` 不再变化，第 1 段开始后 `rst=1`；旧 v3 样本的
  暂停只有 40,000 拍（`op=720-pause` → `op=resume` 间隔 4.0M 时基单位），当时没
  触发。
- 处置：`a_soak_3x2` 与 `a_soak`（30×2）的 `PAUSE_CYC` 统一改为 **20000**（400 us），
  TB 默认值同改，`PAUSE_CYC ≥ 25000` 时打印 `SOAK-WARN`（含换算后的 us）。判据未
  放松：金标、计数、`pause-feed-stable` 照旧。
- 这同时是**板上真实缺陷的仿真证据**：板上看门狗 50 ms，用户暂停是秒级，必然
  走同一条路（§5）。30×2 原入口的 4 ms 暂停同样会触发，若不改参数 30×2 必挂。
- **链 4 的 `a_soak_3x2` 通过**（`a_soak_3x2_20261206_124751`，13:31:57）：
  `SOAK-CHK pause-feed-stable bytes=147995`、resume 后 A 侧发完两段；GATE 全项 OK——
  `hdr_ok=2 rst=1 commit=5 nonmono=0`、`dec_frames=6 frames_done=6 bands=1080`、
  `golden=0 igold=0 cperr=0 hdrerr=0 scan=0 xz=0`、`cpdeliv=229956`、
  `ok=227 drop=0 bytes=325694`。IXTR 显示第二段 KEY（fno=4）整帧直拷
  （`cpi=57600 cfd=1`）、两个 DELTA（fno=5/6）各自 `cpi=56592`/0 且 done 在本帧 COPY 内。
- **短诊断确认参数**（`p7g2a_3x2_diag_wd32_20261206_1240`，WD 降到 3.2M 只为快速
  判点）：暂停 4,000,600,000 单位 = 20,003 ref 周期 = 400 us；resume 后 A 侧立刻发完
  整段（`POLLAL t=500000 ok=114 bytes=155245 | byte=162847 frm=3`，与 v3 通过日志
  逐字段相同）；`IXTR-DONE fno=2 ... cpi=56592` → `SWAP commit=1` →
  `IXTR-REGION w=1 gfi=1 commit=1`，**0 条金标错误**。f1 的完成时刻
  170813500000 与 10 帧流 f1 完全相同（同源前缀）。

---

## 4. 运行纪律

- 长仿真串行、后台；同一时刻最多一个；60 s 监视脚本（`out/sim/a_soak_10_monitor2.log`，
  回归链另有 `out/sim/p7g2a_chain_monitor_20261205_185238.log` 每 60 s 追加一行）加
  会话内逐分钟检查；所有等待都有 WD 上界，无无上限等待。回归链首个非 PASS 即中止，
  不让错误被后续长跑埋掉。
- 所有日志唯一命名（`out/sim/soak_*`），回归链每次运行写独立目录
  `out/sim/p7g2a_chain_<时间戳>/`，不覆盖旧日志；不修改 PASS 判据。
- 未 bitgen、未烧录。**B 板 RTL 本轮有改动**：仅 `yx_vp_ixbuf.v` / `yx_vp_ixdec.v`
  的帧边界路径（§3.3），合并流/补丁算法、约束、IO、ADC 均未动；新增的
  `ix_rdy → ixdec` 使能组合路径需在下一次 TD 综合时复核时序。

---

## 5. P7-g2b：暂停/恢复协议（A、B 两侧）

### 5.1 协议

| 项 | 值 |
|---|---|
| 端口 | 视频 5000 / credit 5001 / **控制 5002**（A→B） |
| 载荷 | 24 B：`"YXPC"(4) | ver(1) | type(1) | seq(1) | rsvd(1) | 16B 0` |
| type | 1=PAUSE，2=RESUME，3=HEARTBEAT |
| 重发 | 暂停期间每 10 ms 重发一次 PAUSE；恢复发一次 RESUME |
| seq | 每包 +1，8 位回绕（A 侧 `ctrl_seq` 与 B 侧 `last_seq` 对齐） |
| 方向 | 仅 A→B；B→A 仍只有 credit（5001） |

24 B 是下限而非随意：厂商 RX 对 UDP 载荷 <18 B 的包会在 `RX_DATA→RX_DRP_DATA`
分支空转 64K 拍（既有缺陷，`yx_b_eth_rx.v` 头注释有记载）。

### 5.2 时序

```
用户按暂停
   │  pl_paused=1（50M）──2FF──┐
   ▼                          ▼
A: 停 SD 取数             A_sender.src_paused=1
   · 不再触发"流截断兜底"（不跳 PS_DONE）
   · frag_mem/Bresenham/解析状态全部保持
   · 正在发的 1472B 分片发完后停
   · 残余分片**不发**（等恢复）
                              │ 线上静默 + FIFO 排空/已暂停，持续 512 拍，
                              │ 且数据核空闲 → 插入 PAUSE 包（24B，约 0.6 us）
                              ▼
                          B: yx_b_ctrl_rx 解出 PAUSE → pause_lvl=1
                              → yx_b_pause_hold: hold=1
                              → yx_b_hdr_parse: 冻结 idle_cnt/看门狗
                              → 解析器状态不变，显示冻结

（暂停期间每 10 ms 重发 PAUSE；B 每次重发都重新武装 hold）

用户按恢复
   │  pl_paused=0 → RESUME 包（线上静默 64 拍即可发）
   │  A 从原字节继续（残余分片、后续帧体）
   ▼
B: 收到 RESUME → hold=0；即使 RESUME 丢失，"暂停后累计流出 >20,480 B"
   也会解除 hold（B 字节 FIFO 16KB 里的旧数据不计入暂停）
```

**为什么 hold 不能"按任一数据字节清"**：B 的字节 FIFO 有 16 KB，PAUSE 到达时
里面还压着暂停前发出的数据；按字节清会让 hold 在暂停期间重新变 0、看门狗照旧
触发（实测 `a_soak_3x2` 首版即如此）。改为"PAUSE 之后累计流出 > 16KB+1 片"
才认定暂停结束，既压住 FIFO 残留、又保留 RESUME 丢失的自动恢复。

### 5.3 实现落点

| 侧 | 文件 | 改动 |
|---|---|---|
| A | `yx_a_ctrl_tx.v`（新） | 独立厂商 TX 核 + 24B 包 + 10 ms 重发 + seq；整包仲裁握手 |
| A | `yx_a_vq_sender.v` | `src_paused`（不跳 PS_DONE/不清 frag/Bresenham 冻结/idle 归零）、`ctrl_busy` 让路、`tx_busy`/`buf_empty` 输出 |
| A | `yx_a_vq_top.v` | `pl_paused` 2FF→125M；控制/数据两核 GMII 整包 mux；`ctrl_en` 端口 |
| B | `yx_b_ctrl_rx.v`（新） | 第二个 `eth_udp_rx_gmii`（端口 5002），校验 magic/ver/type/len/CRC，输出电平 + 8 拍脉冲 |
| B | `yx_b_pause_hold.v`（新） | PAUSE 脉冲置位；RESUME 或 >20,480 B 数据解除 |
| B | `yx_b_hdr_parse.v` | `pause_hold` 冻结 `idle_cnt` 与看门狗，不进 `S_MAGIC` |
| B | `yx_b_eth_rx.v` | 内部接入 ctrl_rx，输出 `pause_hold`（视频/credit 通路未动） |
| B | `yingxu_vq_board_top.v` | `pause_hold` 路由：USE_ETH 取内部，仿真取端口 |

**护栏核对**：视频/credit 通路未改（`yx_b_eth_rx` 只在旁路加了一个 RX 实例 +
hold 寄存器）；控制 RX 不进视频字节 FIFO；未改厂商 IP；A 默认构建（无 `VQ_SEND`）
不例化本通路；负对照用 `+NO_CTRL` 关掉 `ctrl_en`，不是改判据。

### 5.4 单元测试（已跑）

| 用例 | 结果 | 日志 |
|---|---|---|
| `tb_pause_proto`：编码/解码/10 ms 重发/丢 PAUSE/丢 RESUME/seq 回绕 | **PASS**（a_pause=430 b_pause=420，10 包在闸门关闭期丢弃；a_pkt=433；seq 回绕后 A/B 一致） | `tb_pause_proto_20261206.vvp` |
| `tb_a_sender_pause` 帧体暂停 2 ms | **PASS**：162,847 B 逐字节一致、`ps_done_during_pause=0` | 同上 |
| `tb_a_sender_pause` 帧体暂停 20 ms | **PASS**：同上 | |
| 同上 `+NOPROTO`（模拟修复前：src_paused 恒 0） | **FAIL**（RED）：`PAUSE-DONE ps=4` 跳 PS_DONE，停在 150,000/162,847 | |

### 5.5 全链路用例

`tools/sim/p7g2b_pause_chain.sh`，链日志 `out/sim/p7g2b_20261207_002323/chain.log`
（`=== P7G2B PAUSE CHAIN DONE Mon Dec 7 10:17:48 2026 ===`，走完全程）：

| 用例 | 暂停位置/长度 | 结果 |
|---|---|---|
| `a_soak_3x2` | f1 帧体第 2 字节 / 2 ms | **ALL PASS**（01:35） |
| `a_soak_p1ms` | 同上 / 1 ms | **ALL PASS**（02:37） |
| `a_soak_p20ms` | 同上 / 20 ms | **ALL PASS**（03:50） |
| `a_soak_p100ms` | 同上 / **100 ms** | **ALL PASS**（06:06） |
| `a_soak_hdr` | f1 帧头内 / 2 ms | **ALL PASS**（07:08） |
| `a_soak_key` | f0 KEY 帧体内（字节 100,000）/ 2 ms | **ALL PASS**（08:10） |
| `a_soak_noc` | f1 帧体 / 2 ms，**不发 PAUSE**（+NO_CTRL） | **FAIL 如预期**（NEG-OK，10:17） |

**10 ms 重发实测**（`SOAK-CHK pause-tx-frozen` 行）：20 ms 暂停 →
`a_ctrl_pause_tx=2 / b_ctrl_pause_rx=2`（首发 + 1 次重发）；100 ms 暂停 →
`10 / 10`（首发 + 9 次）；两者 `hold=1` 全程保持。B 收到的 PAUSE 数与 A 发出的
完全相等（无丢包）。

五个正向用例的 GATE 完全一致：`hdr_ok=2 rst=1 commit=5 nonmono=0`、`dec_frames=6
frames_done=6 bands=1080`、`golden=0 igold=0 cperr=0 hdrerr=0 scan=0 xz=0`、
`cpdeliv=229956`、`drop=0 bytes=325694`。

**负对照（不发 PAUSE）**：`GATE-ALOOP ... commit=3(want 5:BAD)`、
`GATE dec_frames=4(want 6:BAD) frames_done=4 bands=720 golden=432(want 0:BAD)
igold=442 cpdeliv=114978(want 229956:BAD)` —— 与 P7-g2a 修复前的失败签名完全一致
（B 看门狗 500 us 触发、丢弃本段余下字节）。这条对照证明：**是控制包在保护暂停，
不是判据变松**。

**帧体暂停 2 ms（主验收）**：`a_soak_3x2`（`PAUSE_BYTE1=147996` 停在 f1 帧体
第 2 字节，`PAUSE_CYC=100000` = 2 ms）**ALL PASS**（`a_soak_3x2_20261207_002326`）：

```
SOAK-CTRL paused: ... paused_125=1
SOAK-CHK  pause-tx-frozen dpkt=2 hold=1 b_pause_rx=1 dq=512 pkt=1
GATE-ALOOP hdr_ok=2 rst=1 commit=5 nonmono=0 cr_to=0
GATE dec_frames=6 frames_done=6 bands=1080 golden=0 igold=0 cperr=0
     hdrerr=0 cpdeliv=229956(want 229956) drop=0
GATE-ETH ok=226 drop=0 bytes=325694(want 325694)
=== TB-SUMMARY: ALL PASS ===
```

- 暂停 2 ms 远超 B 的 500 us 看门狗，仍然 `hdrerr=0`、`golden=0`：**看门狗冻结
  生效**（修复前同一用例 FAIL：f1 永不完成、`IGOLDEN-ERR f=1`）。
- `dpkt=2`：暂停键按下时在途的整片 + 残余片（残余在暂停期间被有意留住，恢复后
  才发），A 之后不再发新数据。
- 短诊断（`p7g2b_3x2_diag8`，WD 3.8M 仅到 f1）也显示 f1 在 170.8M 完成
  （`cpi=56592`，与无暂停时一致）、`gfi=1` 窗口 0 错误。

### 5.6 TD 重新 route（不 bitgen/不烧录）

脚本：A `out/atd/a_g2b_pr.tcl`（`-top hardware_test`，`VQ_SEND`，含新增
`yx_a_ctrl_tx.v`）；B `out/p5td/p7b_pr.tcl`（`-top yingxu_vq_board_b`，`EMIT_HDMI
USE_ETH CREDIT_TX`，含新增 `yx_b_ctrl_rx.v`/`yx_b_pause_hold.v`）。日志
`out/atd_g2b/td_a.log`、`out/p5td_g2b/td_b.log`，报告 `area_g2b.rpt`/`timing_g2b.rpt`。

| 项 | A 板 | A 基线（P7-f pr23） | B 板 | B 基线（P7-c） |
|---|---|---|---|---|
| LUT | **13,803 / 19,600 = 70.42%** | 13,277 / 67.74% | 5,463 / 27.87% | 4,868 / 24.84% |
| REG | 7,115 | 6,873 | 4,094 | — |
| bram32k | 4 / 16 | 4 / 16 | **14 / 16** | 14 / 16 |
| IO | 124 | 124 | 25 | 25 |
| SWNS | **+0.170 ns** | +0.222 | **+0.194 ns** | +0.227 |
| HWNS | **+0.022 ns** | +0.086 | **-2.564 ns** | **-2.564**（逐位相同） |
| USR-8225 | **0** | 0 | **0** | 0 |

**A 板 LUT 70.42% 未达 ≤70% 目标（超 0.42 点，约 83 个 LUT）。** 增量来源已定位
（`area_g2b.rpt` 层次报告）：`u_vq` 从 3,674 → 4,077 LUT，其中
`u_ctrl_tx` = 404 LUT，而它内部 **第二个 `eth_udp_tx_gmii` 就占 287 LUT**
（`u_ctrl_tx/u_tx`）。原因是控制包复用了厂商 TX 核（含 IP 校验和与 CRC32），
而数据通路已经有一个同样的核。

可选修法（下一轮，不在本轮实施）：把 `eth_udp_tx_gmii` 提到 `yx_a_vq_top` 共用，
数据/控制两路只 mux 参数与 payload，省掉整套重复 MAC，预计回到 68~69%。
本轮不做的理由：改的是数据通路的起包握手，会让已通过的 15 项回归与 7 项暂停
用例全部失效、需重跑约 15 小时；记录为待办而不是假装达标。

B 板 HWNS 的 -2.564 ns 与 P7-c 基线**逐位相同**（P5 已知的 RX hold 10 端点），
不是本轮引入；本轮新增逻辑（第二个 RX 核 + hold）只让 SWNS 从 +0.227 变为
+0.194，仍为正。

### 5.7 P7-g2b 回归（`p7g2a_reg_chain.sh`，同一份 P7-g2b RTL）

链 `out/sim/p7g2a_chain_20261207_142237/chain.log`（前两项在同一 RTL 的
`_101924` 链里已 PASS，用 `P7G2A_SKIP` 跳过）：

| # | 入口 | 结果 |
|---|---|---|
| 1 | `sdctrl_sanity` | PASS |
| 2 | `a_soak_10`（f7 用例） | **ALL PASS** |
| 3 | `a_soak_3x2`（帧体 2 ms） | **ALL PASS** |
| 4–9 | `p7_credit`：default / cap0rel / cap4096 / cap8192 / loss7 / silent20 | **6/6 ALL PASS** |
| 10 | `p6_e2e` | **ALL PASS** |
| 11 | `bboard_key` | **ALL PASS** |
| 12 | `bboard_sys` | **ALL PASS** |
| 13 | `bboard_sys_eth` | **ALL PASS** |
| 14 | `eth_stress` | **ALL PASS** |
| 15 | `eth_rx` | **ALL PASS** |
| 16 | 负对照 `a_soak_bad`（KEY 索引区坏 1 bit） | **FAIL 如预期**（22:56）：`golden=24 igold=3` BAD，其余门禁全 OK |
| 17 | 负对照 `a_loop_gapneg`（GAP 0.4 ms < 0.5 ms 看门狗） | **FAIL 如预期**（01:02）：`hdr_ok=1(want 2) rst=0(want 1) commit=2(want 3) dec_frames=3(want 4) golden=303500`；`drop=0 bytes=312776` 全到 |

两条负对照在 `out/sim/p7g2b_neg_20261207_222754/chain.log` 单独补跑（回归链
142237 在编译问题上中止后，修完源单重跑）：`=== P7G2B NEG CHAIN DONE Tue Dec 8
01:02:19 ===`，两项均 `NEG-OK`。

**回归中修掉的三处 TB/源单问题**（都不是 RTL 缺陷，但会让链误报）：
1. `p7_credit`/`p6_e2e`/B 入口/`eth_rx` 的源单缺 `yx_b_ctrl_rx`/`yx_b_pause_hold`
   （只加到了 `a_loop` 家族）→ 编译失败。改为加在 B 基表、下游去重。
2. TB 里非 A_LOOP 路径直连的 `yx_a_vq_sender` 没接新增的
   `src_paused`/`ctrl_busy` → `src_paused` 悬空、一帧都发不出去
   （`p7_default` 首次 `dec_frames=0`）。接 `1'b0` 后 ALL PASS。
3. `a_loop` extras 与 B 基表重复列出 ctrl 两件 → `already declared`，
   两条负对照编译失败。去重后正常。

### 5.8 P7-g2b 验收对照

| 验收项 | 结果 |
|---|---|
| 帧体暂停 2 ms / 20 ms / 100 ms 后恢复：`golden=0 igold=0 drop=0 hdrerr=0`、commit 单调 | **达到**（三种时长 + 1 ms 全 PASS，六项门禁全 0） |
| 暂停期间 A 不发新视频字节 | `SOAK-CHK pause-feed-stable` 通过；`pause-tx-frozen dpkt=2`（在途整片 + 留着不发的残余片） |
| B 不重同步、显示冻结 | `hdrerr=0`、`hdr_ok` 不增、`commit` 停在暂停点前 |
| 丢 PAUSE（不发控制包） | **FAIL 如预期**（`a_soak_noc`） |
| 丢 RESUME | `tb_pause_proto` 覆盖：>DATA_GUARD 字节自动解除 hold；少量残留字节不解除 |
| A/B TD 重新 route | 已做（不 bitgen）：B 全达标；**A LUT 70.42% 未达 ≤70%** |
| B BRAM32K 保持 14/16 | **达到**（14/16） |
| USR-8225 = 0 | **达到**（A/B 均为 0） |
| 不 bitgen、不烧录 | 已遵守（TD 脚本带 `bitguard`，日志 `### BIT-GUARD: no bit (OK)`） |

**结论**：P7-g2b 的**功能验收全部达到**——帧体暂停（2/20/100 ms）、帧头暂停、
KEY 帧中暂停均 `ALL PASS`；面板上的两个既有缺陷（A 侧帧体暂停后停发、B 侧长暂停
丢本段余下数据）都已通过协议解决，且负对照证明是控制包在起作用。唯一未达的是
**A 板 LUT 70.42%（目标 ≤70%）**，原因与修法已定位（重复的厂商 TX 核 287 LUT），
留待下一轮；本轮没有把它写成达标。

### 5.9 待补

- 全链路 1/20/100 ms、帧头、KEY 帧、负对照结果（链进行中，未跑完不写 PASS）。
- 回归：p7_credit 六档、a_soak_10、B 六入口、两条原负对照。
- TD 已完成（§5.6）：B 全部达标；**A LUT 70.42% 未达 ≤70%**，增量就是
  `u_ctrl_tx` 里重复的厂商 TX 核（287 LUT），修法（共用 MAC）留待下一轮。
- 回归链（p7 六档 / a_soak_10 / a_soak_3x2 / B 六入口 / 两原负对照）进行中。
- 板上未验证（不 bitgen/不烧录）。

---

## 6. 待补与边界

- **本轮结论（P7-g2a）**：f7 错位 = B 侧 `yx_vp_ixbuf`/`yx_vp_ixdec` 的帧边界
  RTL 缺陷，已修（§3.3）；金标/TB 侧排除（§3.4）。修复后：
  - `a_soak_10` 到 f9 **ALL PASS ×2**（`golden=0 igold=0 drop=0 cperr=0 hdrerr=0`）；
  - 回归链 4 **15 项正向全 PASS + 2 项负对照按预期 FAIL**（§3.6）。
- 720p 30×2 长稳：**仍未用修复后 RTL 跑完整 60 帧**。原 30×2 在 f7 失败（§3.2），
  修复后只跑了同源的 10 帧与 3×2 子集；30×2 全量需要约 120–150M 拍（按实测
  ~3.2k 拍/秒约 11–13 小时）且 GMAX64 的 vvp 常驻内存 ~2.8 GB（此前在 t=4.5M/15M
  两次因内存终止）。在跑它之前，30×2 **不算通过**。
- 负对照：GAP 不足与坏字节两条已排进回归链末尾（§3.5/§3.6）；若负对照 PASS
  （即未按预期失败），本轮判据无效，按用户要求不计入。
- 三段 2→3→1、三圈循环、DEGRADED 切段等 soak 用例（CASE=1–5/7）：它们的
  10/30 帧流都含 ch=0，走的是同一条已修复的帧边界路径，但本轮未跑，不写 PASS。
  暂停/切段由 `a_soak_3x2`、credit 低限/丢包/静默由 `p7_credit` 六档复验（§3.6）。
- 暂停位置与长度：30×2 的暂停是 `PAUSE_BYTE1=357977`（停在 357980，f15 帧头内，
  DELTA），3×2 调试样本 `PAUSE_BYTE1=147992`（停在 ~147995，f1 帧头内），两者
  `PAUSE_CYC=20000`（400 us，短于 TB 给 B 的 500 us 看门狗）。即只覆盖“帧头内、
  短暂停”；**帧体暂停**被 A 侧问题挡住、**长暂停**被 B 侧看门狗挡住，均未覆盖
  （见下两条）；**KEY 帧中点暂停未执行**。空目录/15 项/回绕/非 512 尾由既有
  `a_player` 覆盖，本轮未重跑（A RTL 未改）。
- **新发现（A 侧，未修，待决）——帧体暂停后恢复，A 永久停发**：
  `yx_a_vq_sender.v` 的流截断兜底把“用户暂停”当成段尾（§3.6）。复现：
  `a_soak_3x2` 用旧 `PAUSE_BYTE1=147996`（停在 f1 帧体第 2 字节），基线 B RTL 与
  修复后 B RTL 都在 resume 后停发。影响面：帧头只有 5 字节，板上按暂停几乎必然
  落在帧体 → 暂停后恢复，画面冻结；切段也救不回来（卡住的字节不是 `'Y'`，
  AFIFO 推不过去），只能复位。候选修法（未实施）：给 sender 增加“源已暂停”
  条件（player 的 `paused` 跨到 125M 域），兜底改为
  `paced && src_idle_flush && !src_valid && !src_paused`；需配一个“帧体暂停→
  恢复”的单测/入口（现有入口都停在帧头），并重跑 A 侧回归与 TD 时序。
- **新发现（B 侧，未修，待决）——暂停超过看门狗，B 丢弃本段余下数据**：
  `yx_b_hdr_parse` 的字节到达看门狗（板上 50 ms）无法区分“段尾”和“用户暂停”：
  暂停期间回到 `S_MAGIC`，恢复后的帧体字节被当垃圾吞到下一个 `YXV2`；解码器/
  ixbuf 停在半帧里，下一段的 KEY 被并进卡住的 COPY，整条帧序列错位。
  **已仿真证实**：`a_soak_3x2_20261205_221654`（TB 看门狗 0.5 ms、暂停 2 ms，
  §3.6 第二跑）；板上暂停是秒级，必然触发。A、B 两侧的暂停问题要一起做协议级
  方案（例如暂停/恢复带内信令 + B 侧暂停感知，或暂停期间保活），不是各自打补丁
  能收口的。在那之前，soak 类入口的暂停只能测“帧头内、短于看门狗”的暂停
  （`PAUSE_BYTE1` 落在帧头、`PAUSE_CYC=20000`），**这不代表板上暂停可用**。
- 切段内容：长稳两个目录条目是同一条 `soak_720_0`。不同内容的 `soak_720_1` 在 B
  段间 `render_no` 复位处无法与单一全局金标对齐（§1.2），因此“切到不同内容并完整
  播放”未覆盖；切段机制/字节路径仍走完整 MENU→PLAY→暂停→GAP→PLAY。
- 段间静默：代码默认 `GAP_CYC=5,000,000`（100 ms@50M）未改；`A_PLAYER` 的 TB 实例
  为 720p 排空覆写为 2,000,000（40 ms，测试参数），**100 ms 默认值未在仿真中实测**。
  40 ms 仍大于 B 实测 33 ms 排空 + 0.5 ms 看门狗。
- 修复的范围与代价：帧头背压让下一帧的“帧头+bitmap”（约 7.2 KB）不再与上一帧
  COPY 尾部重叠，解码器在这段时间空闲。本 TB 流水线里帧节奏逐拍不变（§3.3）；
  板上代价估计为每帧 7.2 KB 的链路时间（100 Mbps 约 0.6 ms、6 MB/s 约 1.2 ms），
  相对 33 ms 帧预算很小，但**未在板上实测**。`yx_b_hdr_parse` 的 50 ms 看门狗按
  “字节到达”计时而不是按 skid 消费计时，不受该反压影响。
- B 侧修复已实施（仅 `frame_done`/帧头路径，未动合并流）：`yx_vp_ixbuf.v`
  `pend_fd` 缓存 + `yx_vp_ixdec.v` `S_HDR0` 的 `ix_rdy` 门控（`stream_ready` 与
  FSM `get` 同条件）。按 P7-g2a 要求回归：a_soak_10（PASS×2）、720p 3×2（PASS）、
  p7_credit 六档（全 PASS）、B 六入口（全 PASS）、负对照两项（按预期 FAIL）
  ——`p7g2a_reg_chain.sh` 链 4 走完全程（§3.6）。
- 未做（按用户约束）：bitgen、烧录、B 板约束/IO/ADC 改动；30×2 在回归通过后
  由用户决定是否重跑。**
- B 侧新组合路径时序未复核：`ix_rdy`（ixbuf → ixdec `S_HDR0`/`stream_ready`）是
  新增的组合使能路径，需在下次 TD 综合时看 clk100 域是否仍满足。

### 5.10 P7-g2b 收口记录（2026-12-15）

**提交号**：`a8ddfa2` `fix(build): 补齐 P7-g2b 控制源单并修复 USE_ETH 端口逗号`
（5 个文件：`yingxu_vq_board_top.v` 的 `pause_hold` 前置逗号写法；`a_vq_route.tcl`
补 `yx_a_ctrl_tx.v`；`p7c_analyze.tcl` / `p7c_route.tcl` 补 `yx_b_ctrl_rx.v` +
`yx_b_pause_hold.v`；`a_base_route.tcl` / `a_vq_route.tcl` / `p7c_route.tcl` 加
`ANALYZE_ONLY` 早退）。工程源列表 `AC601_B_VQ_p5_Runs/{syn_1,phy_1}` 同步补入两个
B 控制模块（该目录被 `.gitignore` 的 `*_Runs/` 忽略，不入库）。

**A/B ANALYZE_ONLY（本轮实跑；仓库内脚本，不 route、不出 bit）**

| 构建 | 脚本 | 日志 | 结果 |
|---|---|---|---|
| A 默认（无 `VQ_SEND`） | `tools/td/a_base_route.tcl` | `out/atd_close_20261215/01_a_default_analyze.log` | `### ANALYZE-ONLY DONE`；`elaborate -top hardware_test` OK；源单内**无任何 `media/vp/` 模块**（VQ 段整体在 `ifdef VQ_SEND` 内，默认构建行为不变） |
| A VQ | `tools/td/a_vq_route.tcl` | `out/atd_close_20261215/02_a_vq_analyze.log` | `### ANALYZE-ONLY DONE`；`elaborate -top hardware_test` OK；`yx_a_ctrl_tx.v` 参与 analyze |
| B（route 脚本 + ANALYZE_ONLY） | `tools/td/p7c_route.tcl` | `out/p5td_close_20261215/03_b_route_analyze.log` | `### ANALYZE-ONLY DONE`；`elaborate -top yingxu_vq_board_b` OK；`yx_b_ctrl_rx.v`、`yx_b_pause_hold.v` 参与 analyze+elaborate |
| B（纯 analyze 脚本） | `tools/td/p7c_analyze.tcl` | `out/p5td_close_20261215/04_b_analyze_tcl.log` | `### ANALYSIS DONE`（该脚本本身无 route 步骤，故沿用其原始终止行）；`elaborate -top yingxu_vq_board_b` OK；两模块参与 |

四份日志均无 `HDL-8007`、无 `PRJ-8806`、无 `ERROR`。warning 全为既有类别
（`sd_write_addr` 位宽不符、HDMI 核端口位宽、`psg` 悬空网、`$display` 综合忽略、
`yx_vp_band` 隐式声明等），与暂停控制通路无关。

**4 个关键单测（本轮实跑；日志 `out/sim_close_20261215/`）**

| 用例 | 结果 |
|---|---|
| `tb_pause_proto`（PAUSE/RESUME、重发、丢 PAUSE、丢 RESUME、seq 回绕） | **PASS** `a_pause=430 b_pause=420 a_pkt=433 b_resume=2 seq=176` |
| `tb_a_sender_pause` 帧体暂停 2 ms | **PASS** `rx_idx=162847/162847 errs=0 badpkt=0 ps_done_during_pause=0` |
| `tb_a_sender_pause` 帧体暂停 20 ms | **PASS** 同上（暂停 2,500,000 拍） |
| 同上 `+NOPROTO`（模拟修复前 `src_paused` 恒 0） | **FAIL 如预期**：`PAUSE-DONE ps=4`、`RX STALLED at 150000/162847`、`ps_done_during_pause=245904` |
| `tb_ixbuf_ch0`（f7 帧边界） | **PASS** |
| `tb_ixdec_ixbuf`（帧头背压 + 挂起帧 done 归属） | **PASS** |

**未重跑的部分（引用既有证据，不是本轮结果）**：功能长链仍引用 `c7013f3`
（P7-g2b）的既有日志——15 项正向 PASS（`out/sim/p7g2a_chain_20261207_142237/chain.log`
12 项 + `out/sim/p7g2a_chain_20261207_101924/chain.log` 3 项）、2 项负对照按预期
FAIL（`out/sim/p7g2b_neg_20261207_222754/chain.log`，`a_soak_bad`/`a_loop_gapneg`
两项 `NEG-OK`）、暂停 1/2/20/100 ms 与帧头/KEY 帧用例 PASS
（`out/sim/p7g2b_20261207_002323/chain.log`，含 `a_soak_noc` 负对照 FAIL）。
**本轮未重跑长链；30×2 60 帧长稳仍未跑、未通过；未 bitgen、未烧录。**

**main 合并状态**：`p7g2b-pause-proto` 已推送（`c7013f3..a8ddfa2`）；
`git merge --ff-only p7g2b-pause-proto` 已把 `main` 从 `e629f6e` 快进到 `a8ddfa2`；
`p7g2a-f7-frame-boundary`（`4abe6d3`）仍是 main 的祖先。合并后未重跑长链。