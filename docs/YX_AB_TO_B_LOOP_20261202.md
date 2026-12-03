# P7-e2 — A→B 全链路 + 3 循环重同步验证（2026-12-02）

基线：`D:\yingxu-repo` HEAD `6620b7a`（P7-d 封板）。本轮 A 侧新增内容见
`docs/YX_ABOARD_P7E_LINK_20261202.md` §8；B 侧 RTL（`y_b_*` / `IO_b.adc` /
`timing_b*.sdc`）一行未改。

---

## 1. 目标

把"板 A 发送器 → 板 B 解码播放"从**单段流**推进到**循环重播**：

- A 顶层（真实 `yx_a_vq_top`，不是 TB 里的裸 sender）反复播同一段 2 帧流；
- B 在段间静默后必须靠 `yx_b_hdr_parse` 的看门狗回 `S_MAGIC`，再靠完整
  `"YXV2"` 魔数触发 `stream_reset`，让 `yx_vp_ixdec` 回到 `S_HDR0`；
- 3 轮共 6 帧必须逐帧解码/提交/扫描正确，且 credit 全程不掉链。

这是 P7-f（播放控制/UI）之前唯一还没被仿真覆盖的"长时间运行 + 段边界"路径。

---

## 2. 链路结构（`tb_yxvp_bboard.v` 的 `A_LOOP` 分支）

```
TB 50M 源（2 帧流 × 3 轮，轮间 GAP）
        │ mem_valid/mem_data/mem_ready
        ▼
yx_a_vq_top (SRC_MEM=1)
  ├─ yx_a_afifo 50M→125M
  ├─ yx_a_vq_sender（credit 驱动）
  └─ dbg_gmii_txd/txen + dbg_clk125
        │
        ▼
B 的 yx_b_eth_rx（gmii_rx_clk = A 的 dbg_clk125）
        │ stream 字节
        ▼
yingxu_vq_board_top（hdr_parse → ixdec → ixbuf → band → SDRAM → scanout）
```

- **不再使用 TB 自己的 `u_asender`**（`A_LOOP` 下 `u_asender` 整体不例化），
  `a_tx_*` / `a_cr_*` 观测改由 A 顶层输出提供。
- **B 的 GMII RX 时钟**取 A 的 `dbg_clk125`，不是 TB 的 `gmii_clk`——
  验证的是"两块板各自 PLL"的真实时钟关系。
- **credit**：TB 把 B 的实时 room（`min(字节 FIFO 空余, 描述符空余×1472)`）
  每 64 个 A clk125 注入一次（`inj_cr_en=1`）。板上这条链是
  `yx_b_credit_tx → PHY → A RX`；仿真里短路成注入，A 顶层的
  `yx_a_credit_rx/CDC` 仍在（只是不接 RGMII 输入）。

---

## 3. 2 帧截断流

`tools/sim/trunc_yxv2.py`（新增，纯字节截取，不动 `gen_golden.py`）：

```
python -I tools/sim/trunc_yxv2.py out/vp_720_5f.yxv2 out/vp_720_2f.yxv2 2
TRUNC ...: 5 -> 2 frames, 156388 bytes (hdr+cb=32788)
gen_golden.py: GOLDEN-OK frames=2 NB=57600
  f0 KEY  ch=57600 off=32788  len=115205
  f1 DELTA ch=595  off=147993 len=8395
```

- 文件头 + 码本 32,788 B；f0 KEY 115,205 B；f1 DELTA 8,395 B。
- `nframe` 回填为 2；B 的 `hdr_parse` 只校验 W/H/CB，不按 nframe 收帧，
  段尾靠看门狗，这正是本用例要测的路径。

---

## 4. 看门狗配对

| 侧 | 参数 | 值 | 时间 |
|---|---|---|---|
| B `yx_b_hdr_parse` | `IDLE_TMO_CYC` | **50,000 @100 MHz** | 0.50 ms |
| A 源轮间 | `+GAP_CYC` | **2,000,000 @50 MHz** | 40.0 ms |
| 负控 | `+GAP_CYC` | **20,000 @50 MHz** | 0.40 ms |

- **为什么不是 100,000（2 ms）**：B 的 720p 段解码/排空实测 ~33 ms。源侧 2 ms
  GAP 在 B 排空之前就结束了；pass 1 在 B 腾出 room 的瞬间立刻灌入，B 的
  `hdr_parse` 输入没有 0.5 ms 空闲 → 看门狗不触发（2×2 实测 `rst=0`，
  第二段被当帧体）。GAP 必须大于 **B 的实际段排空时间**，不只是看门狗阈值。
- 40 ms 仍小于硬件默认 `GAP_CYC=5,000,000`（100 ms）；正值 40 ms > 0.5 ms 且
  > B 排空 ~33 ms：B 看门狗回 `S_MAGIC`，下一轮 `"YXV2"` 四字节校验通过
  → `stream_reset` 打一拍；3 轮共 **2 次**（第 1 轮是上电初态，不计）。
- 负控 0.40 ms < 0.50 ms：B 不回 `S_MAGIC`，下一轮头被当帧体直通 → 判据必须 FAIL。
- 段尾放行（`tail_ok`，见 §6.5）：源空闲 33 µs 内把最后残余片发出，B 才能
  完成当前帧并进入真正空闲；否则尾部被 credit 窗口卡住，B 的输入一直有零星
  字节，看门狗同样不计时。
- B 侧参数用 `defparam u_top.REAL_IX.u_hdr.IDLE_TMO_CYC = 50000;` 覆盖（实例在 `REAL_IX` generate 块内），不改 B 源文件。

### 4.1 小分辨率尝试（320×180）——不可用

先按"调试用小流"生成了 `out/vp_320x180_2f.yxv2`（40,548 B，NB=3600，ch=50），
`+LOOPS=1 +WD=4000000` 实测到 4M 拍时：

```
GATE-ALOOP hdr_ok=1 stream_reset=0 commit=0 ...
GATE dec_frames=1(want 2) frames_done=0 bands=0 mem=3584/0 igold=3600 ...
```

`band st=1 b=0`、`cp_deliv=0` 卡在第 2 帧。根因**不是判据**：B 的
`yx_b_scanout.v` 把显示时序写死为 720p（`video_source_test` 的
`HACTIVE=1280 / VACTIVE=720 / HTOTAL=1650 / VTOTAL=750`，且 vblank 判据是
`py_w == 10'd720`），band/scan 握手按 180 带设计；H=180 时 band 只有 45 带，
扫描端仍等 180 带 → 第 2 帧死锁。**结论：A_LOOP 不能用 `YXVP_W/H` 缩小，
必须用 720p 流。**

替代的最小判别样本：`out/vp_720_1f.yxv2`（`trunc_yxv2.py` 截 1 帧 KEY-only，
147,993 B，nframe=1），`+LOOPS=1`。它能在 ~1.2M 拍验证 `commit_no` 基数、
`frames_done=1`、`cp_deliv=0`、`hdr_ok=1`，再上 2 帧 × 3 圈全量。

---

## 5. 判据

在既有 5 帧判据（golden=0 / scan=0 / ax_errs=0 / xz=0 / drop=0 / hdr_err=0）
之上追加：

| 判据 | 期望 | 说明 |
|---|---|---|
| `hdr_ok` 上升沿 | **3** | 每轮 1 次（段首码本装载完成） |
| `stream_reset` 脉冲 | **2** | 第 2/3 轮完整魔数 |
| `commit_no` | **1→6 单调** | 每帧一次 commit，不允许回退 |
| `frames_done` / `dec_frames` | **6** | 2 帧 × 3 轮 |
| `bands_scanned` | **6×180 = 1080** | 每帧 180 带 |
| `eth_drop_cnt` | **0** | credit 注入正确、B 不丢包 |
| `eth_byte_cnt` | **3×156,388 = 469,164** | A 每轮发完整流 |
| `cr_mode` | **全程 0（CREDIT）** | 注入间隔 64 拍，远小于 10 ms 超时 |
| `cr_timeout_seen` | **0** | 同上 |
| `cp_deliv` | **3×(57,600−595) = 171,015** | 每轮 f1 DELTA 拷贝 NB−ch1 |
| `hdr_err` | **0** | 段边界没有把垃圾头当帧数据 |

> `cp_deliv` 的 ch1 由 TB 从流帧头解析（不是硬编码 595）：
> `f1_off = 20 + cb*32 + 5 + 2*NB`，取 `ch1 = d[f1_off+1..+3]`。

---

## 6. 结果

### 6.0 最小判别样本（720p 1 帧 KEY-only，`+LOOPS=1`）

`out/vp_720_1f.yxv2`（147,993 B，nframe=1，KEY ch=57600），`+WD=5000000`：

```
GATE-ALOOP hdr_ok=1 stream_reset=0 commit=0(0-based) nonmono=0 cr_mode_bad=0 cr_to=0
GATE dec_frames=1 frames_done=1 bands=180 golden=0 scan=0 xz=0 mem=57600/460800
     igold=0 cperr=0 cpdeliv=0 cploads=0 hdrerr=0 axerr=0 axlines=720 mutex=0
=== TB-SUMMARY: ALL PASS ===
```

作用：在 ~1.2M 拍就确认 `commit_no` 的基数（首帧提交=0，任务口径的 1）、
`cp_deliv=0`（无 DELTA 时精确为 0）和单帧收口，避免把"基数错"带进 3 圈长跑。
首帧显示是 `armed` 前黑屏，AXIS 从第二帧才出，所以 `axlines=720` 在 ~5M 才满足；
这是 1 帧样本的 WD 边缘，3 圈样本的 6 帧有足够时间。

### 6.1 2 帧 ×2 圈最小循环样本（`+GAP_CYC=2000000`，4 帧）

在 1 帧样本之后、3 圈之前的关键样本：验证第一次段边界重同步 + golden 回绕。

```
GATE-ALOOP hdr_ok=2 stream_reset=1 commit=3(0-based) nonmono=0 cr_mode_bad=0 cr_to=0
GATE dec_frames=4 frames_done=4 bands=720 golden=0 scan=0 xz=0
     mem=115200/921600 igold=0 cperr=0 cpdeliv=114010 cploads=2
     hdrerr=0 axerr=0 axlines=2614 mutex=0
=== TB-SUMMARY: ALL PASS ===
```

- `hdr_ok=2`（两段各一次）；`stream_reset=1`（第二段完整魔数）；
- `commit=3`（4 帧的 0-based 末值）；`cp_deliv=114010 = 2×(57600−595)`；
- `golden=0 / igold=0`：全局帧 2/3 正确回绕到 golden 帧 0/1；
- `drop=0`、`hdrerr=0`、`axerr=0`。

过程上这个样本抓出了 §6.4/§6.5/§6.6 的三个真问题（golden 回绕、发送器不能重入、
看门狗 defparam 路径错），是"先最小样本"最直接的收益。

### 6.2 正向 3 圈（`+GAP_CYC=2000000`，6 帧）

```
FRAME #6 t=11213149 bands=1078 errs=0 ... commit=5
GATE-ALOOP hdr_ok=3 stream_reset=2 commit=5(0-based) nonmono=0
           cr_mode_bad=0 cr_to=0 a_frm=6
GATE dec_frames=6 frames_done=6 bands=1080 golden=0 scan=0 xz=0
     mem=115200/921600 igold=0 cperr=0 cpdeliv=171015 cploads=3
     hdrerr=0 axerr=0 axlines=4188 mutex=0
=== TB-SUMMARY: ALL PASS ===
```

- 11.45M 拍（114.5 ms）收口，WD=20M 有 ~43% 余量；
- 3 段各一次 `hdr_ok`，第 2/3 段 `stream_reset` 各一次（共 2）；
- `commit=5`（6 帧 0-based 末值），`cp_deliv=171015 = 3×(57600−595)`；
- 全程 `drop=0 / cr_mode=0 / cr_to=0 / hdrerr=0`。

### 6.3 负控（`+GAP_CYC=20000`，必须 FAIL）

```
GATE-ALOOP hdr_ok=1(want 3:BAD) stream_reset=0(want 2:BAD) commit=3(want 5:BAD)
           nonmono=0 cr_mode_bad=0 cr_to=0 a_frm=6
GATE dec_frames=4(want 6:BAD) frames_done=3(want 6:BAD) bands=549(want 1080:BAD)
     golden=326314(BAD) scan=0 xz=0 igold=96263(BAD) cperr=0
     cpdeliv=75966(want 171015:BAD) hdrerr=0 axerr=0 mutex=0
GATE-ETH ok=322(want 322:OK) drop=0(OK) bytes=469164(want 469164=3*len:OK) a_bytes=469164
=== TB-SUMMARY: FAIL ===
```

要点：A 仍把 3 轮共 469,164 B 全部发出、B 也**一包不丢全收**（`ok=322, drop=0`），
但 `hdr_ok=1 / stream_reset=0` —— 0.40 ms 的段间隔小于 B 看门狗 0.50 ms，
B 从未回到 `S_MAGIC`，后续两轮头被当帧体消耗，golden/igold/cpdeliv 全错。
这正是负控要区分的因果：**链路传输正常，失败只来自 B 的重同步条件不满足**。

### 6.4 判据修正记录（都是"先最小样本"抓出来的）

1. **`commit_no` 基数**：B 的计数器从 `16'hFFFF` 递增，首帧提交后是 **0**，
   6 次提交是 0..5。初版判据写 `commit==6`，1 帧样本（`+LOOPS=1`）在
   ~1.2M 就暴露 → 改为 `want_frames-1`。任务口径的"1→6"是提交序号，不是显示值。
2. **golden 回绕**：`gfb_mem/gidx_mem` 只装 fpp 帧（本流 2 帧），循环第 2 轮起
   全局帧号 2..5 会读到未初始化区 → 假 `golden/igold` 错。2 帧 ×2 圈样本在
   全局帧 2 就能抓到；修法是 `frm % fpp`、`gfi % fpp`（普通入口不变）。
3. **GATE-ETH 格式串**：A_LOOP 分支多传了一个 `slen` 给 `%s`，导致
   `a_bytes` 打印成垃圾。纯显示 bug，已删多余实参。
4. **320×180 不可用**：见 §4.1（B 扫描出图固定 720p）。
5. **`defparam` 层级路径错**：实例在 `u_top.REAL_IX.u_hdr`（`REAL_IX` generate 块内），
   初版写 `u_top.u_hdr.IDLE_TMO_CYC`，iverilog 未报错但**没有覆盖**，B 看门狗
   一直是默认 **50 ms**。所有 `GAP=2 ms/40 ms` 下 `rst=0` 的假象都由此而来：
   40 ms 仍 < 50 ms。改成 `u_top.REAL_IX.u_hdr.IDLE_TMO_CYC = 50000` 后，
   0.5 ms 看门狗才真正生效。

### 6.5 真 RTL bug：A 发送器不能重入（2×2 样本抓到）

2 帧 ×2 圈样本跑到 4.5M 时 `a_pkt` 冻结在 108（第一段 108 包），`bytes` 停在
156,388，但 B 的 room=16384、credit mode=0。根因：`yx_a_vq_sender` 解析完一段后
`ps=PS_DONE`，`src_ready = frag_room && (pass_thru || win_go)` 恒 0 → 第二段第一个
字节 `'Y'` 进不来；A 板 SD 循环重读在硬件上同样会卡死（P7-e 的"GAP 后重读"从未
被单段仿真覆盖）。

修法（`yx_a_vq_sender.v`）：

```verilog
wire restart_hdr = (ps == PS_DONE) && !flush_req && src_valid &&
                   (src_data == 8'h59);          // 新段首字节 'Y'
// src_ready_r <= frag_room && (pass_thru || win_go || restart_hdr);
PS_DONE: if (push_byte) begin
    ps <= PS_FH0; hcnt <= 5'd1; fcnt <= 0; win_sent <= 0;
end
```

只认 `'Y'` 是为了不把上一段残余当新段；完整 `"YXV2"` 仍由 B 的 `hdr_parse` 校验。

新增 `tb/tb_a_restart.v`（最小重入测试，不跑 B 板/显示）：同一 2 帧流喂两遍，
`tx_byte=312,776`、`tx_frame=4`、`cr_mode=0`、`cr_to=0` → **ALL PASS**。
修复后 2×2 全量继续跑。

### 6.6 看门狗真正生效的实锤（B-DBG）

修正 defparam 路径后，短跑在 1.825M 拍转储：

```
B-DBG1 t=182520000000 in_v=0 in_rdy=1 idle=50000 to_c=1 to_r=0
        st=0(S_MAGIC) rs=1 hdr_ok=0 skid_v=0 out_v=0 out_rdy=1 eth_sv=0 eth_rdy=1
```

即 B 在段尾排空后 0.5 ms 内回 `S_MAGIC`、`hdr_ok` 清零、`rs_armed=1`，
等下一段 `"YXV2"` 触发 `stream_reset`。此前所有 `rst=0` 都是因为
`defparam u_top.u_hdr...` 路径写错、看门狗仍是 50 ms（40 ms GAP 不够）。

---

## 7. 文件

| 文件 | 说明 |
|---|---|
| `src/.../vp/yx_a_vq_top.v` | 新增 `dbg_clk125` 输出 |
| `tb/tb_yxvp_bboard.v` | `A_LOOP` 分支：A 顶层、源喂入、credit 注入、判据 |
| `tools/sim/trunc_yxv2.py` | 2 帧截断流生成器 |
| `tools/sim/run_sim.ps1` | 新入口 `a_loop` |
| `out/vp_720_2f.yxv2` | 156,388 B / 2 帧测试流 |

---

## 8. 未做 / 下一轮

1. 上板 PHY/MDIO 实测（先看 `cfg_done/cfg_skip/rxcr`，再看 credit 回传）。
2. RGMII TX 输出延时约束（PHY tsetup/thold）仍缺。
3. UI/选片/暂停（P7-f）。