# P7-f：A 板选片与播放控制（2026-12-03）

基线：HEAD `5116ee6`（P7-e2 已推）。本轮**不 bitgen、不烧录**，全部判据在仿真；
B 板 RTL / `IO_b.adc` / `timing_b*.sdc` 一行未动。

---

## 1. 交付范围

| 层 | 内容 | 状态 |
|---|---|---|
| f1 | 卡带目录格式 + `mk_vqdisk.py` + `yx_a_vqdir` + `yx_a_vq_player` + `SRC_DIR` | 完成 |
| f1 | L1 `tb_a_vqdir`、L2 `tb_a_player` | ALL PASS |
| f2 | 720p 菜单 + 按键短/长按 + 状态栏 | GATE-MENU ALL PASS |
| L3 | 播放器 → A 顶层 → B 全链路（3 段切段） | **ALL PASS** |
| P7-g1 | 目录改单块 9K BRAM + 按需同步读 + 菜单逐字节回写 | 完成；LUT 67.74%、SWNS +0.222 |
| 回归 | `SRC_DIR=0` 旧 a_loop / p7_credit 六档 / 7 入口 / A 板 TD | **全部 PASS**（§7.5/§7.6/§8） |

---

## 2. 目录格式（LBA 3,000,000，1 扇区，不做 FAT）

```
偏移  内容
+0    "YXVQ"
+4    ver = 1
+5    n_entries (0..15)
+6    ent = 32
+7..31  保留（0）
+32   15 × 32B 条目：
        +0  name[16]      ASCII，0 填充
        +16 start_sector  u32 LE（绝对 LBA）
        +20 sector_count  u16 LE = ceil(byte_len/512)
        +22 flags         u16 LE（bit0 预留 loop 默认，当前 0）
        +24 byte_len      u32 LE（预留区扩展：本流精确字节数）
        +28 保留（0）
```

- 段数据从 **LBA base+1** 起连续排布，每段 512 B 对齐，尾部补 `0x00`。
- `byte_len` 是本轮对规格的**唯一扩展字段**：播放器按它精确停发，随后把该请求
  剩余的对齐填充**内部丢弃**（SD reader 有状态，一个请求必须吃完才能 `start`
  下一次）。没有它在 PS_DONE 后填充会堵住下一段的 `'Y'`（sender 只在 PS_DONE
  消费 `'Y'`），段尾循环会死锁。字段在预留区，不改变 24B 的公开三字段布局。
- 297,989 B → **583** 扇区（`ceil` 口径，已被 L1 与 `mk_vqdisk` 自检同时钉住）。

### 2.1 `tools/mk_vqdisk.py`

- 多个 `.yxv2` → 一个镜像；输出镜像**相对 LBA base**（文件偏移 0 = LBA 3,000,000），
  避免 1.5 GB 稀疏文件。写卡命令由工具打印：
  `dd if=disk.img of=/dev/sdX bs=512 seek=3000000 conv=notrunc`
- 自检：输入 `YXV2` magic、非空、`sector_count == ceil(len/512)`、名字可打印；
  回读镜像后重新解析 start/count/byte_len 并逐项比对。
- 实测：`vp_720_5f` 583 扇区 / `vp_720_2f` 306 / `vp_320x180_2f` 80。

---

## 3. `yx_a_vqdir`（L1 被测单元，P7-g1 BRAM 化）

**P7-g1**：存储改成一块 **`EG_LOGIC_BRAM`（`IMPLEMENT="9K"`，512×8）**。
TD 在这套流程里把 RTL 推断的小 RAM 一律映射成分布式 RAM（AFIFO 文件头已有
实测结论），所以直接例化原语；512×8 只占 1 块 9K。A 口 50 MHz 写，B 口
50 MHz 同步读，`rd_data` 比 `rd_addr` **晚 1 拍**。读口在模块内二选一：
解析器扫描头 7 字节时用内部地址，其余时间用外部 `rd_en/rd_addr`。

第 512 个字节写入后（也支持显式 `parse` 脉冲），解析器从 BRAM 顺序读
`0..6` 头字节（每拍 1 字节），校验 magic/ver/ent/n_entries。新目录第一个
字节（`wr_addr==0`）立即清 `ready`，避免上一份目录的 ready 被误用。

- 错误码：0 正常，1 magic，2 ver/ent，3 n_entries>15。
- **任何错误 `ready` 仍然拉高**，调用方进 `S_ERR`，不会死等。
- L1 `tb_a_vqdir`：写真实镜像前 512 B，逐字段核对 3 个条目（start/count/byte_len），
  **新增 512 B 从 BRAM 逐字节回读比对**，再把 magic 改成 `'X'` 重写，
  验证 `err=1` 且 `ready=1`。
  结果：`GATE-AVQDIR checks=23 errs=0`（原有 22 条 + 回读 1 条）。

---

## 4. `yx_a_vq_player`（L2 被测单元）

50 MHz；状态：

```
S_LOAD -> S_DIR -> S_DIRCHK -> S_COPY -> S_MENU -> S_FETCH -> S_PLAY -> S_DRAIN -> S_GAP
                                                              ^                 |
                                                              +---- 循环/切段 --+
```

| 事件 | 行为 |
|---|---|
| 上电 | 读 1 扇区目录（DIR_LBA）→ 解析 → 512 B 从 BRAM 逐字节写入菜单 RAM → MENU |
| NEXT/PREV | `sel` 在 `0..n-1` 回绕；PLAY 中也只改选择 |
| KEY1 短按（MENU，逻辑 `key_enter`） | 取条目字段 → 起该段 |
| `key_enter`（PLAY，模块/L2 直接驱动；板上顶层在 PLAY 用 KEY1 短按驱动 `key_play_pause` 暂停） | 切段：丢弃当前请求剩余 → 取新条目 → 等 FIFO 空 + GAP → 起新段 |
| PLAY/PAUSE | 只拉低 `src_ready`（SD reader 原地停），不复位 sender；恢复后字节连续 |
| BACK（长按） | 丢弃当前剩余 → 等 FIFO 空 + GAP → 回 MENU |
| 段尾 | `sw_loop=1` 重播本段；`=0` 回 MENU；都要先等 FIFO 空 + GAP |
| 空目录 | 停在 MENU，`key_enter`（板上 KEY1 短按）无效 |

### 4.1 硬约束的实现

- **段间静默**：`S_DRAIN` 吃完请求剩余（含 512 对齐填充），再等 `fifo_empty`，
  然后才计 `GAP_CYC`。硬件默认 5,000,000@50M = **100 ms**（B 看门狗 50 ms 的 2 倍）。
- **L3 的仿真间隔必须放大到 2,000,000@50M = 40 ms**：B 入口 FIFO 16 KB + 720p
  解码积压要 ~2.6–33 ms 才能把上一段字节吃完；2 ms 的线间空闲在 B 的解析器看来
  仍是连续字节流，下一段 `YXV2` 会被当帧体（L3 首轮实测 `hdr_ok=1/rst=0`）。
  40 ms 是 B 实测排空时间（~33 ms）的 1.2 倍，与 P7-e2 a_loop 的选择一致。
- **暂停不丢字节**：`src_ready=0` 时 SD 的 valid 保持；AFIFO 只写握手成功的字节。
- **切段不丢字节**：key_enter/key_back 与最后一次握手同拍时先计入该字节再转
  `S_DRAIN`（L2 在切段边界核对过最后一个字节）。
- **不重帧**：暂停/恢复只停流，不产生新的 `'Y'`；sender 的 `restart_hdr` 只在
  下一段首字节触发。
- **目录读时序（P7-g1）**：`S_COPY` 和 `S_FETCH` 的第一拍只发 BRAM 读地址，
  第二拍才消费数据（各有一个 warm 拍）；之后地址比消费字节提前 1 拍，
  保证 512 B 拷贝和 12 B 条目字段都不重不漏。

### 4.2 L2 结果（`tb_a_player`，3 段小镜像）

判据：回绕选择、每段精确字节数与内容、暂停 2000 拍零输出且源被反压、恢复后
总字节数正确、切段后旧段不再输出、每次重启距上一个输出字节 ≥ `GAP_CYC`、
`sw_loop` 重播、`sw_loop=0` 回 MENU、空目录不进 PLAY。

```
GATE-APLAYER checks=24 errs=0 fwd=3405 seg_starts=5 gap_min=100058
=== TB-SUMMARY: ALL PASS ===
```

其中新增的第 24 条是“菜单 RAM 512 B 拷贝逐字节一致”（`S_COPY` 路径）。
空目录（`+EMPTY=1`）：`checks=7 errs=0`，`key_enter` 后 20k 拍仍 MENU、零字节。
坏 magic（`+BADMAGIC=1`）：`checks=6 errs=0`，进 `S_ERR`、`ready=1`、
`magic_ok=0`、零段字节、只有目录请求，20k 拍不离开 ERR。
15 项目录（`+N15=1`）：`checks=7 errs=0`，NEXT 到第 15 项后回 0，
PREV 从 0 回第 15 项。

---

## 5. `yx_a_vq_top` 的 `SRC_DIR`

- `SRC_DIR=0`：完全保留 P7-e 的固定 LBA 循环，`fifo_wr_en/src_ready` 表达式与
  原来逐字相同（mux 的 0 支路就是原式）。
- `SRC_DIR=1`：播放器驱动 reader 的 `start/sector/count`，并把精确字节流写 AFIFO；
  目录请求、段请求、丢弃填充都由播放器状态机管理。
- 新增（仅 SRC_DIR=1 使用）：`key_*`/`sw_loop`/`force_degraded` 输入，
  `pl_state/sel/nent/fed/...` 观测，`menu_we/waddr/wdata` 目录副本写口。
- `force_degraded=1` 时屏蔽 credit 更新（`snd_cr_update=0`），10 ms 后 sender
  进 DEGRADED，用于 `sw[1]` 调试档。

---

## 6. f2：720p 菜单与按键

### 6.1 显示

- `pll_hdmi1_4b`（第二个实例 `u_vqpix`）产生 73.3 MHz 像素时钟；
  `yx_a_menu` 自带 1650×750 光栅（1280×720 有效，HFP/HSA/HBP=110/40/220，
  VFP/VSA/VBP=5/5/20），输出 565。
- 标题 `YXV2` @ y=96；列表 y=176、行距 28、最多 10 行（n>10 时窗口跟随 sel）；
  状态栏 y=640：`#pppp <CREDIT|DEGRADED|WAIT> rrMB/S D-dd`。
- 选中行高亮条 x=200..1080（红 `F800`）；文字白色，标题浅黄。
- 名称从目录扇区的 `name[16]` 直接读；菜单侧是独立的双时钟 512×8 RAM
  （写 50 MHz，读 73.3 MHz），不跨域组合读。
- F4：底部 y=672..687 增加静态按键图例 `KEY0 SHORT=NEXT LONG=PREV  KEY1 SHORT=PLAY/PAUSE LONG=BACK`。
- 状态栏 MB/s 是**显示用近似值**：2^20 像素窗内字节差 `>>14`（约 14.3 ms 窗），
  不参与任何传输判据。数据取 `tx_pkt_cnt / cr_mode / tx_byte_cnt`；A 侧无丢包
  计数，`D-00` 为占位。

### 6.2 按键

- 两路都过 `key_remove_shakes`（2 ms 去抖，产出一拍脉冲），再按计数器判长短：
  释放早于 500 ms = 短按；仍按住 = 长按（`yx_a_key_ctrl`）。
- 板上只有 KEY0/KEY1 两个用户键（KEY2=复位），没有独立 Enter/Play 键：
  KEY0 短=下移 / 长=上移；KEY1 短=MENU 确认（逻辑 `key_enter`）、PLAY 暂停/继续
  （逻辑 `key_play_pause`）；KEY1 长=返回 MENU（逻辑 `key_back`）。
  `sw[0]` ON=循环；`sw[1]` ON=强制 DEGRADED（调试）。
- 切段在硬件上走“长按返回 → 选段 → 短按播放”，同样经过 100 ms 静默。

### 6.3 GATE-MENU

`tb_a_menu` 逐像素采样（菜单为 3 级流水，输出相对光栅晚 3 拍，TB 用 x-3/y-3 对齐）：

- 标题 `'Y'` 的 **8×16 点阵逐点**：256 点（2 帧×128）全部等于字体位图；
- 高亮条 4 点：`bar_ok=8/8`（2 帧），无错；
- 状态栏：`pkt=0x1234 → 0x1235` 后整行像素哈希变化；
- 光栅：每有效帧 `DE=921,600`（1280×720）、`HS=30,000`（40×750）、
  `VS=8,250`（5×1650）。

```
GATE-MENU checks=5 errs=0
=== TB-SUMMARY: ALL PASS ===
```

---

## 7. 仿真结果

### 7.1 L1/L2/GATE-MENU

| 用例 | 结果 |
|---|---|
| `a_vqdir` | ALL PASS（23 checks，含 512 B BRAM 回读） |
| `a_player` | ALL PASS（24 checks，含菜单 RAM 512 B 拷贝，gap_min=100,058） |
| `a_player +EMPTY=1` | ALL PASS（7 checks） |
| `a_player +BADMAGIC=1` | ALL PASS（6 checks，S_ERR 不起播） |
| `a_player +N15=1` | ALL PASS（7 checks，15→0→14 回绕） |
| `a_menu` | ALL PASS（GATE-MENU 5 checks） |

### 7.2 `SRC_DIR=0` 旧行为

见 §7.5（a_loop 3 圈复跑）。

### 7.3 L3（A_PLAYER）

见 §7.4。

### 7.4 L3 全链路

`a_player_l3`：A 顶层 `SRC_MEM=1, SRC_DIR=1`，播放器按 `+DISK` 镜像回答目录/段请求；
TB 在 B `init_done` 之后才按键起播（否则第一段会写进尚未初始化的 B 显示通路，
L3 首轮实测只有全局帧 0/1 的 golden 错、从第 7 带起）。

序列：MENU → 选第 2 段 → 播 → 段尾 MENU → 选第 3 段 → 播 → MENU → 选第 1 段 → 播。
每次段间由播放器保证 FIFO 空 + 40 ms 静默。判据复用 a_loop 的 GATE：
`hdr_ok=3 / stream_reset=2 / commit=5 (0-based) / frames_done=6 / bands=1080 /
golden=0 / scan=0 / igold=0 / drop=0 / bytes=469164`。**P7-g1 目录 BRAM 化后
复跑，上述数字逐项相同，`cpdeliv=171015` 也不变。**

```
GATE-ALOOP hdr_ok=3(want 3:OK) stream_reset=2(want 2:OK) commit=5(want 5:OK)
           nonmono=0 cr_mode_bad=0 cr_to=0 a_frm=6
GATE dec_frames=6 frames_done=6 bands=1080 golden=0 scan=0 xz=0 igold=0
     cperr=0 cpdeliv=171015(want 171015) hdrerr=0 axerr=0 mutex=0
GATE-ETH ok=324(want 324) drop=0 bytes=469164(want 469164) a_bytes=469164
=== TB-SUMMARY: ALL PASS ===
```

首次 L3（段间 2 ms）在段 2 已发 55 KB 时仍是 `hdr_ok=1/rst=0`；改成 40 ms 后
段 2 完成即 `hdr_ok=2/rst=1`。首轮还有 `golden=1620`（仅全局帧 0/1、从第 7 带起），
原因是 A 播放器在 B `init_done` 之前起播；L3 的按键序列加 `wait(init_done)` 后
`GERR-DIST` 全 0。

### 7.5 最终回归链（同一 vvp，串行）

`p7_credit` 六档 + `p6_e2e` + B 板 5 个入口；sender 本轮改了两处拆拍，所以
六档全部重跑（均带金标）：

| 用例 | 判别点/结果 |
|---|---|
| p7 default | `a_base=0`，`E2ETX=4,920,750`，**ALL PASS** |
| p7 cap0rel | 2.5 ms `a_base=8192/pkt=0`；5 ms `a_base=0/pkt=20`；`E2ETX=5,179,750`，**ALL PASS** |
| p7 cap4096 | `a_base=4096`，`E2ETX=4,920,750`，**ALL PASS** |
| p7 cap8192 | `a_base=0`、`a_launch=2944`，`E2ETX=4,920,750`，**ALL PASS** |
| p7 loss7 | `gaps=2010=tx_sent/7`，`E2ETX=4,920,750`，**ALL PASS** |
| p7 silent20 | 12.5 ms `mode=1/to=1`；22.5 ms `mode=0`；`E2ETX=6,707,374`，**ALL PASS** |
| p6_e2e | **ALL PASS** | 
| B bboard_key / bboard_sys / bboard_sys_eth / eth_stress / eth_rx | **5/5 ALL PASS** |

> 7 入口口径：`bboard_key / p6_e2e / p7_credit(=p7 default) / bboard_sys /
> bboard_sys_eth / eth_stress / eth_rx` = **7/7 ALL PASS**（2026-12-03 20:34–21:32）。
> 六档 p7 全部带金标，`drop=0`，E2ETX 与 P7-e2 基线逐位相同（除 cap0rel/silent20
> 的延迟量）。

### 7.6 P7-g1 最终回归（当前 RTL 重编，串行）

P7-g1 只改目录存储/读取路径与菜单回写；为排除 RTL 变化，`p7_credit` 用当前
RTL 重新编译后跑 default，再用同一 vvp 跑其余五档（均带金标）：

| 用例 | 判别点/结果 |
|---|---|
| p7 default | 206 包 / 297,989 B / `E2ETX=4,920,750` / drop=0，**ALL PASS** |
| p7 cap0rel | 206 包 / 297,989 B / `E2ETX=5,179,750` / drop=0，**ALL PASS** |
| p7 cap4096 | 206 包 / 297,989 B / `E2ETX=4,920,750` / drop=0，**ALL PASS** |
| p7 cap8192 | 206 包 / 297,989 B / `E2ETX=4,920,750` / drop=0，**ALL PASS** |
| p7 loss7 | 206 包 / 297,989 B / `E2ETX=4,920,750` / drop=0，**ALL PASS** |
| p7 silent20 | 206 包 / 297,989 B / `E2ETX=6,707,374` / drop=0，**ALL PASS** |
| p6_e2e | 206 包 / 297,989 B / `E2ETX=16,494,210` / drop=0，**ALL PASS** |
| B bboard_key / bboard_sys / bboard_sys_eth / eth_stress / eth_rx | **5/5 ALL PASS** |
| `SRC_DIR=0` a_loop 3 圈 | 324 pkt / 469,164 B / cpdeliv=171,015 / hdr_ok=3 / rst=2 / frames=6 / golden=0，**ALL PASS** |
| L3 三段（A_PLAYER） | hdr_ok=3 / stream_reset=2 / commit=5 / frames=6 / golden=0 / drop=0 / cpdeliv=171,015，**ALL PASS** |
| L2 坏 magic / 15 项 | 6 / 7 checks，**ALL PASS** |

> 7 入口口径 = **7/7 ALL PASS**（bboard_key / p6_e2e / p7 default / bboard_sys /
> bboard_sys_eth / eth_stress / eth_rx，2026-12-04 06:21–08:13）。六档 p7 均带
> 金标，`drop=0`，E2ETX 与 P7-e2 基线逐位相同（除 cap0rel/silent20 的延迟量）。

---

## 8. A 板 TD（route only）

新增逻辑：`yx_a_vqdir` / `yx_a_vq_player` / `yx_a_key_ctrl` / `yx_a_menu`
（+ 第二个 `pll_hdmi1_4b` 像素 PLL + 字模）。`timing_a_vq.sdc` 增加
`sys_clk_50m ↔ u_vqpix/plc[1]` 与 `125M TX ↔ u_vqpix/clkc[1]` 两组异步声明。

| 轮次 | 改动 | 全局 SWNS | 新 73.3M 域 | 125M TX | USR-8225 |
|---|---|---|---|---|---|
| pr19 | 菜单初版（`line_i*28` → 颜色 mux） | **−1.806** | −1.806（14 端点） | −0.198 | 0 |
| pr20 | 菜单 3 级流水 + 常量阈值几何 | **−0.040** | **+1.345** | −0.040 | 0 |
| pr21 | sender：`src_data_q` 拆 done_is_y、`nb32_r→mb` 拆一拍（播放器仍未进网表） | **+0.101** | +0.747 | +0.283 | 0 |
| pr22 | A 顶层 `u_vq.SRC_DIR=1`（**播放器/目录进网表**，最终构建） | **+0.126** | **+0.969** | **+0.126** | 0 |
| pr23 | P7-g1：目录 512×8 → 单块 9K BRAM（`u_dir` 1,401 LUT → 107） | **+0.222** | **+0.965** | **+0.222** | 0 |

pr22 逐域：clk0 50M +4.495 / clk1 73.3M(HDMI) +0.467 / clk2 **125M TX +0.126** /
clk3 125M RX +0.254 / clk4 100M +0.653 / clk5 **73.3M(u_vqpix) +0.969** /
clk6 366M +0.148；STNS 0.000。
资源：LUT **14,696**（P7-e2 11,269，**+3,427**）、bram32k 4/16、bram9k 26、
DSP 3、IO 124。未 bitgen、未烧录。

pr23 逐域（按网表时钟名）：50M +3.289 / 73.3M(HDMI) +0.458 / **125M TX +0.222** /
125M RX +0.425 / 100M +1.128 / **73.3M(u_vqpix) +0.965** / 366.65M +0.677；
STNS/HTNS 0.000。全局 **SWNS +0.222 / HWNS +0.086**，USR-8225=0，无新增时钟/
异步组，BRAM32K 仍 4/16。

P7-g1 资源对比：

| 项 | pr22 | pr23 | 变化 |
|---|---|---|---|
| LUT | 14,696（74.98%） | **13,277（67.74%）** | **−1,419（−9.65%）** |
| REG | 8,949 | **6,873** | −2,076 |
| LE | 16,762 | **14,356** | −2,406 |
| bram9k | 26 | **27** | **+1** |
| bram32k | 4 | 4 | 0 |
| `u_dir` LE / LUT / seq / BRAM | 2,203 / 1,401 / 2,017 / 0 | **110 / 107 / 71 / 1** | LUT −1,294 |
| `u_player`（含 u_dir）LE / LUT / seq / BRAM | 3,655 / 2,706 / 2,381 / 0 | **787 / 657 / 413 / 1** | LUT −2,049 |

LUT 已到 **67.74% ≤70%**，满足停止条件（本轮不启动菜单迁 B）。
默认构建（不定义 `VQ_SEND`）：当前 top 与 `ee79e70` 的 `iverilog -E` 输出
忽略空行后**逐字节相同**。

默认构建（不定义 `VQ_SEND`）：对 HEAD `5116ee6` 与当前 `hardware_test_P0_UART_V5_CRC32.v`
做 `iverilog -E` 预处理比对，忽略空行后**逐字节相同**（新增的 key/menu/player/TFT
逻辑全部在 `ifdef VQ_SEND` 内，无 VQ 时 A 默认构建不变）。

两处 sender 拆拍的语义：
1. `src_data_q` 只用于 PS_DONE 的 `'Y'` 检测；PS_DONE 下 AFIFO 输出保持，
   多一拍不影响重启。tbs `tb_a_sender` 9/9、`tb_a_restart` 312,776 B/4 帧
   均复跑 PASS。
2. `nb32_r` 在文件头末拍锁存，下一拍算 `mb`；`mb` 只在码本之后的帧头使用，
   流水拍数远小于码本窗口，语义不变。

---

## 9. 已知边界

1. `byte_len` 是预留区扩展；手工造目录必须写它，否则按 `sector_count*512` 播放，
   段尾的 0x00 填充会堵住 sender（见 §2）。
2. 菜单名称只支持 `yingxu_font8x16_lite` 的字符集；本轮补齐了
   `# / B F P K S W Q = . -` 等 UI 所需字形，未改任何既有字形。
3. `D-dd` 在 A 板没有真实来源（B 侧丢包不回头），固定 0。
4. 菜单 73.3 MHz 域与 50M/125M 的跨域只有目录 RAM（双时钟）和状态计数（2FF），
   SDC 里已加两组异步声明；跨域计数不做数值一致性判据。