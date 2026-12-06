// yx_a_vq_sender.v — 板 A：YXV2 码流 → 分片 UDP 发送（**帧锁存**开环节流）
//
// ============================ 为什么是开环 ============================
// 板 B 只收不发：IO_b.adc 只约束了 RGMII RX 侧（eth_rxc/rxd/rxdv/mdc/mdio），
// 没有 TX 引脚，板 B 也没有 125MHz TX 时钟源。所以：
//   · 没有回传/信用通道，A 侧拿不到 B 的真实反压；
//   · 流控只能**开环**——A 必须自己保证不超发。
//
// 而 B 侧的安全边界很窄：
//   · 字节 FIFO 只有 8192 B（yx_b_eth_rx 的 FIFO_AW=13）；
//   · 厂商 RX 核的 payload_valid 无 ready，FIFO 满时只能丢字节，该包在描述符里
//     标 err=1 后**整包丢弃**；UDP 无重传 → 丢一个包就是码流断裂。
//
// ==================== 为什么必须是"帧锁存"而不是"全局限速" ====================
// ★ 2026-11-27 实测（p6_e2e）否定了全局限速方案，这是本模块改成帧锁存的原因。
//
// 最初版本用常数速率（1 字节 / BYTE_DIV 个 clk125），依据是 P5 §5F 的
// "B 实测 6.81 MB/s"。但那个数**不是 B 的能力常数**，而是 VQ-1024 那一条流
// 自己的源码率（114,917 B ÷ 16.87 ms）。B 的消费是**帧锁存**的：每个帧周期
// 只消费一帧的负载字节，消费完就等下一帧。
//
// 后果（vp_720_5f.yxv2，帧长分布 KEY 115,205 / DELTA 8,395 / 7,915 /
// KEY 115,205 / DELTA 18,481）：
//   · 常数 6.25 MB/s（BYTE_DIV=20）→ t≈2.5M 起 drop 0→85，room 8192→39；
//   · 常数 2.98 MB/s（BYTE_DIV=42，已降到源码率以下）→ t≈5.5M 起仍然 drop，
//     因为 **DELTA 帧期间 B 只要 8 KB，而 A 还在按 2.98 MB/s 灌 41 KB**。
//   两轮共同结论：**8 KB FIFO 吸收不了帧内的供需失配**，任何常数速率都会溢出。
//   （两轮的解码质量本身都是好的：FRAME errs=0，所以不是解码问题。）
//
// ⇒ 正确做法：A 也按帧发——把**每一帧自己的字节数**均匀摊到**一个帧周期**里。
//   KEY 帧期间 A 供 5.24 MB/s（B 需 8.3，B 是瓶颈，FIFO 排空）；
//   DELTA 帧期间 A 供 0.38 MB/s（B 秒吃，FIFO 排空）。
//   两侧供需**逐帧对齐**，FIFO 只承受帧内抖动。
//
// ==================== 帧长怎么算（YXV2 格式，权威定义见 tools/sim/gen_golden.py）===
//   文件头 20 B：[0:3]="YXV2" [7:8]=W(LE) [9:10]=H(LE) [12:13]=帧数(LE)
//                [14:15]=码本项数 cbn(LE)
//   码本：cbn × 32 B
//   每帧 5 B 头：kind(0=KEY 1=DELTA) + changed[23:0](LE) + 1B
//     KEY  ：帧长 = 5 + NB×2                     （NB=(W/4)×(H/4)）
//     DELTA：帧长 = 5 + MB + changed×2           （MB=ceil(NB/8)）
//   本模块在收到 5B 帧头后立刻算出帧体字节数（帧长−5），按 T_FRAME_CYC 摊开发。
//
// ==================== 节流常数与依据（不是魔法数字）====================
// ★ P7-a（2026-11-28）：B 入口 FIFO 8KB → 16KB（AW 13→14，4 块 bram32k），
//   KEY 死窗约束放宽，速率提到 ≥ 源码率（3.532 MB/s = 60fps 需求）。
//
//   —— 以下是 P6 的取值史（保留作依据）——
//   P6 取值（KEY 96ms / 1.2 MB/s）的依据是 8KB FIFO 的丢包阈值：
//     · 帧锁存方案（KEY/DELTA 统一 22ms，5.24 MB/s）实测 KEY3 起步丢 8 包：
//       KEY3 起点（7.5→8.25M clk100）**前 2.5ms B 只消费 347 字节**，之后以
//       0.027→0.069 追喝；A 按 5.24 MB/s 推 → 缺口 2.5ms 内涨 10.7k > 余量。
//     · 死窗成因：KEY 帧要写 57,600 个索引字，ixwr 的 SDRAM 写带宽被渲染/扫描
//       读占用 → 写 FIFO 满 → ixdec 的 skid 满 → stream_ready=0。KEY0 没有死窗
//       是因为当时还没有渲染争用（第一帧），不代表稳态。
//     · 死窗之后 B 能以 6.9 MB/s 追喝 —— **能力够，起步死窗才是约束**。
//     · 8KB FIFO 的丢包阈值：deficit ≈11,000 B（= 8,192 FIFO + A 侧在途 ~2,800）
//       ⇒ 死窗 2.5ms（取 2 倍安全系数 = 5ms）内 A 最多压 6.1KB/5ms ≈ 1.22 MB/s
//       ⇒ KEY 取 96ms（1.2 MB/s）。
//
//   —— P7-a 新取值（按帧类型分周期）——
//     FIFO 16KB 后丢包阈值 ≈ 14,896(room 判定) + 在途 2,800 ≈ **17,700 B**，
//     同一 2.5ms 死窗允许 KEY 速率 ≤ (17,700 − 基线 1,500)/2.5ms ≈ 6.5 MB/s；
//     取 KEY 28 ms（**4.11 MB/s**）留 **1.5× 死窗余量**：
//       死窗 2.5ms 压 10.3 KB + 基线 1.5K = 11.8K < 17.7K ✓
//     T_KEY_CYC   = 3.5M clk125 = 28 ms（KEY 体 115,200 B）
//     T_DELTA_CYC = 825k clk125 = 6.6 ms（DELTA 体 1.27~2.80 MB/s；
//                   DELTA 边界实测无死窗，窗口 < B 帧周期 13.95ms，B 追喝）
//     PRO_CYC     = 1.0M clk125 = 8 ms（码本 4.10 MB/s；序幕边界实测无死窗，
//                   B 无争用时 ≥6.26 MB/s，4.1 有余量；**不随整体提速**——
//                   码本 32,788 B 若按 13 MB/s 灌，B 追不上会直接溢出 16KB FIFO）
//   ⇒ 整流平均 = 297,989 B / 84.0 ms = **3.55 MB/s ≥ 源码率 3.532**
//     （等效均匀口径 ≈ 28.2 clk100/字节 = BYTE_DIV 35 clk125 —— P6 的 42 → 35）
//   ⇒ 每帧交付窗 28/6.6 ms ≤ B 帧周期 13.95 ms，**A 不再是限速方**，
//     B 回到自身解码节奏，stall2 应回升到文件馈送基线水平。
//
//   ★ 约束：每个 period 必须 ≥ 该窗的 win_total（KEY 115,200 / DELTA 18,476 /
//     PRO 32,768），否则 Bresenham 的 acc 每拍净增 (win_total − period) 会无界
//     溢出（实测教训：unit test 曾把 period 缩到 27,500 触发此路）。
//
// ============================ 分片 ============================
// UDP payload 上限 1472 B（1500 MTU − 20 IP − 8 UDP）。B 侧厂商核按大包处理
// （其已知缺陷是 payload < 18 B 时在 RX_DATA→RX_DRP_DATA 分支空转 64K 拍），
// 故本模块只发大包：分片填满 FRAG_LEN，每帧末尾的残余分片在帧边界强制发出
// （不跨帧粘连）。本测试流各帧末残余 389/1035/555/389/817 B，均 ≥ 18。
//
// 目的地址必须与板 B 的默认过滤条件完全一致（否则厂商核整包丢弃）：
//   dst_mac = 00:0a:35:02:00:01 / dst_ip = 192.168.0.100 / dst_port = 5000
//
// ============================ 时钟域 ============================
// 单 125M 域（GMII TX 时钟）。码流源（板上 SD 扇区读 / 仿真文件）经
// src_valid/src_data/src_ready 握手跨入本域——板上需自带异步 FIFO 或
// 源本身在 125M 域（仿真 TB 直接产生）。
//
// ★ 接口语义：src_data 必须在 src_valid && src_ready 的**同一拍**给出该字节
//   （FWFT / 组合读出）。这与 eth_udp_tx_gmii 的 payload 接口一致，也避免了
//   "寄存一拍导致整体错位"的经典陷阱（tb_a_sender 初版就踩过：59 59 58 56…）。
module yx_a_vq_sender #(
    parameter [47:0] DST_MAC  = 48'h00_0a_35_02_00_01,
    parameter [31:0] DST_IP   = 32'hc0_a8_00_64,
    parameter [15:0] DST_PORT = 16'd5000,
    parameter [47:0] SRC_MAC  = 48'h00_0a_35_02_00_02,
    parameter [31:0] SRC_IP   = 32'hc0_a8_00_65,
    parameter [15:0] SRC_PORT = 16'd5001,
    // ---- 帧锁存节流（依据见文件头）----
    parameter integer T_KEY_CYC   =  7200000,  // KEY 帧体摊在这么多 clk125 内（57.6ms）
    parameter integer T_DELTA_CYC =  1640000,  // DELTA 帧体摊在这么多 clk125 内（13.1ms）
    parameter integer PRO_CYC     =  1000000,  // 码本摊在这么多 clk125 内（8ms）
    // ---- P7-b：credit 驱动模式 ----
    //   1 = 发送决策由 B 回传的 room 驱动（credit ≥ 下一片 + 2,960 余量才发；
    //       无 credit 超 5ms → 停发 + sticky 标志），Bresenham 窗口停用；
    //   0 = P6/P7-a 的开环帧锁存节流（p6_e2e 沿用，行为不变）。
    //   credit 模式下仍保留：YXV2 帧解析、1472B 分片、帧边界冲残余片
    //   （帧锁存语义）；"按帧类型分周期"被 credit 取代——credit 自动逼近
    //   B 的真实节奏（死窗期间 B 不消费 → credit 不回来 → A 自动停发）。
    parameter          USE_CREDIT = 0,
    // ---- P7-b 降级兜底（credit 永久消失时不能冻结画面）----
    //   无 credit 超过 CR_TMO_MS → DEGRADED：切回**开环安全速率**继续播（只是慢）。
    //   10 ms 的依据：credit 常规上报周期 32 µs（+低水位 2 µs），10 ms = 312 个
    //   周期；正常链路上不可能连丢 312 包。而 10 ms 的冻结在上板观感上已明显，
    //   再长就没有意义（用户会先怀疑整机挂了）。
    //   DEGRADED_KBPS = 2000（2.0 MB/s）的依据：P7-a 在 **16 KB FIFO** 下实测
    //   `drop=0` 的交付档（KEY 7.2M clk125 窗、平均 1.81 MB/s，见
    //   docs/YX_BBOARD_P7_PACING_20261128.md §5）。它是"B 入口 FIFO 不变、
    //   只靠开环节流"时唯一有实测背书的速率。
    parameter integer CR_TMO_MS      = 10,
    parameter integer DEGRADED_KBPS  = 2000,
    // credit 窗口 = B FIFO 深度 − 安全余量。余量必须覆盖三项，实测 2048 / 4096 都不够：
    //   ① 往返延迟：RX 快照(64拍) + TX 上报(32µs) + 解析 ≈ 4000 clk125，
    //      12.5 MB/s 下 ≈ 4000 B；
    //   ② 分片量化：A 以 1472 B 为单位发射，最坏多算 1 个分片 = 1472 B；
    //   ③ **cr_update 清零 launched_cnt 时，A 已发出但尚未到达 B 的分片被
    //      "忘记"** → credit 虚高 1~2 个分片（实测 drop=1 的真因）。
    //   合计 ≈ 7000 B，取 8192（半 FIFO）留足冗余；可用窗口仍有 8 KB。
    parameter [15:0]  CREDIT_WIN   = 16'd8192,   // = 16384 − 8192 安全余量
    // credit 模式下的字节节拍（不是耗流控，只是防止线速灌爆——两次 credit 上报
    // 之间 A 的发射量必须 ≪ 窗口余量）。12.5 MB/s = 1 字节/10 clk125。
    parameter integer CR_PACE_DIV  = 10,
    // ---- 分片 payload 上限 ----
    parameter [15:0]  FRAG_LEN = 16'd1472,
    // ---- 源空闲多少拍后把残余分片发出（流被截断时的兜底）----
    parameter integer FLUSH_IDLE = 4096
)(
    input  wire        clk125,
    input  wire        rst_p,           // 高有效（与 eth_udp_tx_gmii 一致）

    input  wire        src_valid,
    input  wire [7:0]  src_data,
    output wire        src_ready,

    // ---- P7-g2b：暂停/恢复协议 ----
    //   src_paused = 用户暂停（已同步到 125M）。暂停期间：
    //     · 不触发"流截断兜底"（否则恢复后只认新段 'Y'，永久停发）；
    //     · 不清 frag_mem、不跳 PS_DONE、Bresenham 累加器冻结；
    //     · idle_cnt 归零（恢复后重新给满 FLUSH_IDLE 的宽限）。
    input  wire        src_paused,
    //   ctrl_busy = 控制包正在占用 GMII（整包仲裁，控制优先）
    input  wire        ctrl_busy,
    //   tx_busy   = 数据发送器非空（含包间隔），给 ctrl_tx 让路判定用
    output wire        tx_busy,
    //   buf_empty = 分片 FIFO 已排空（PAUSE 必须等它，否则控制包会插在
    //               "整片 + 残余片" 之间，随后到达的数据把 B 的 hold 清掉）
    output wire        buf_empty,

    output wire        gmii_tx_clk,
    output wire [7:0]  gmii_txd,
    output wire        gmii_txen,

    output reg  [31:0] tx_byte_cnt,
    output reg  [15:0] tx_pkt_cnt,
    output reg  [15:0] tx_short_cnt,
    output reg  [15:0] tx_frame_cnt,

    // ---- P7-b credit 回传接口（USE_CREDIT=1 时使用）----
    //   仿真内环回时 credit RX 与发送器同为 gmii_clk（脉冲直连即可）；
    //   板上 credit RX 在 A 的 RX 域、发送器在 TX 域，跨域 CDC 在
    //   yx_a_credit_rx 的输出口加两级同步 + 拍对齐（P7-c 收尾项）。
    input  wire        cr_update,           // 单拍脉冲：新 credit 到
    input  wire [15:0] cr_room,             // B 侧 room（绝对余量）
    output reg         cr_timeout_seen,     // sticky：进过 DEGRADED（观测/告警）
    // ---- P7-b 对外模式（2 bit，接 B 板状态灯或 TB 观测）----
    //   2'd0 = CREDIT    跟随 B 的余量（正常）
    //   2'd1 = DEGRADED  credit 超时，已切回开环 2.0 MB/s（不冻结、不丢包）
    //   2'd2 = WAIT_FIRST 上电后尚未收到第一个 credit（还没开始发）
    output wire [1:0]  cr_mode
);

    // =========================================================================
    // 0) 声明
    // =========================================================================
    localparam [2:0] PS_FH0  = 3'd0,   // 收 20B 文件头（直通发出，不收节流）
                     PS_PRO  = 3'd1,   // 码本：摊在 PRO_CYC 内
                     PS_FRH  = 3'd2,   // 收 5B 帧头（直通发出）
                     PS_BODY = 3'd3,   // 帧体：摊在 T_FRAME_CYC 内
                     PS_DONE = 3'd4;

    reg  [2:0]  ps;
    reg  [4:0]  hcnt;            // 文件头已收字节数
    reg  [2:0]  fcnt;            // 帧头已收字节数

    // 文件头字段
    reg  [7:0]  w_lo, w_hi, h_lo, h_hi, nf_lo, nf_hi, cb_lo, cb_hi;
    // 帧头字段
    reg  [7:0]  k_b, ch0, ch1, ch2b;

    reg  [31:0] win_sent;        // 本窗口已发（帧体/码本）字节
    reg  [31:0] win_total;
    reg  [31:0] period;
    reg  [15:0] nf_left;
    reg         flush_req;

    reg  [16:0] nb2;             // NB×2
    reg  [13:0] mb;              // ceil(NB/8)
    // ★ P7-f：mb = (NB+7)>>3 从 MULT18 后拆一拍（pr20 该路径 −0.012）
    reg  [31:0] nb32_r;
    reg         mb_pend;
    // P7-e：period 计算两级流水（125M 域 TD 收敛）
    reg  [16:0] body_len_r;
    reg  [31:0] frh_prod_r;
    reg  [1:0]  period_pend;
    // P7-e2：PRO（码本）周期也两级流水：cb→total_r→prod_r→compare/mux→period
    reg  [31:0] pro_total_r;
    reg  [31:0] pro_prod_r;
    reg  [1:0]  pro_pend;

    wire [31:0] nb32 = ({16'd0, w_hi, w_lo} >> 2) * ({16'd0, h_hi, h_lo} >> 2);

    // =========================================================================
    // 1) Bresenham 速率发生器
    // =========================================================================
    reg  [31:0] acc;
    reg         pace_tick;
    wire        paced = (ps == PS_PRO) || (ps == PS_BODY);
    // =========================================================================
    // 2) 分片 FIFO（先声明，供 push 条件使用）
    // =========================================================================
    reg  [7:0]  frag_mem [0:2047];
    reg  [10:0] frag_wp;
    reg  [10:0] frag_rp;
    reg  [11:0] frag_cnt;
    wire        frag_empty = (frag_cnt == 12'd0);
    wire        frag_full  = (frag_cnt >= FRAG_LEN);
    wire        frag_room  = (frag_cnt < 12'd2048);
    wire        frag_pop;

    reg  [15:0] idle_cnt;
    wire        src_idle_flush = (idle_cnt >= FLUSH_IDLE);

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p)                     idle_cnt <= 16'd0;
        else if (src_valid)            idle_cnt <= 16'd0;
        else if (src_paused)           idle_cnt <= 16'd0;   // P7-g2b：暂停即清零
        else if (idle_cnt != 16'hffff) idle_cnt <= idle_cnt + 16'd1;
    end

    // =========================================================================
    // 3) 字节通过：直通（表头 20B/5B）或 节流（码本/帧体）
    //    ★ 全部 push 都被 flush_req 门控：窗口末的残余分片正在等 S_IDLE 锁存，
    //      若放后续字节（下一窗口的表头/帧体）进 FIFO，残余包会混入他人字节
    //      （最坏 R+5 > 1472 超 MTU）。门控期间节流器同步冻结（见下），字节数
    //      不会丢，只是整窗顺延——"宁慢勿超"。
    // =========================================================================
    wire pass_thru = !flush_req && ((ps == PS_FH0) || (ps == PS_FRH));
    // ★ P7-b：credit 模式下用**独立的快速节拍**（CR_PACE_DIV）代替 Bresenham：
    //   流控由 credit 门控负责，节拍只保证"两次 credit 上报之间的发射量远小于
    //   窗口余量"（12.5 MB/s × 32 µs = 400 B ≪ 2 KB）。若直接放行到线速，
    //   32 µs 内可灌 4 KB → 实测 drop。
    reg  [15:0] cr_pace_cnt;
    reg         cr_pace_tick;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            cr_pace_cnt  <= 16'd0;
            cr_pace_tick <= 1'b0;
        end else if (cr_pace_cnt >= CR_PACE_DIV-1) begin
            cr_pace_cnt  <= 16'd0;
            cr_pace_tick <= 1'b1;
        end else begin
            cr_pace_cnt  <= cr_pace_cnt + 16'd1;
            cr_pace_tick <= 1'b0;
        end
    end
    // =========================================================================
    // 3b) P7-b 模式状态机：CREDIT / DEGRADED / WAIT_FIRST
    //   · WAIT_FIRST：上电后尚未收到第一个 credit —— 不发（避免启动即超发）
    //   · CREDIT    ：跟 B 上报的 room 发
    //   · DEGRADED  ：超过 CR_TMO_MS 没有任何合法 credit → 切回**开环安全速率**
    //                 继续播（慢但不丢包、不冻结）。credit 通道是全新硬件（新 PLL、
    //                 新 TX 引脚、新 CDC），"整条不工作"是板上最可能的故障模式；
    //                 没有兜底，视频功能会直接归零而不是降级。
    //   · DEGRADED 的速率 = P7-a 的"按帧类型 Bresenham"，外加 DEGRADED_KBPS 峰值上限。
    //     P7-a 在 16 KB FIFO 下用该配置实测 drop=0（avg 1.81 MB/s），是本项目唯一
    //     有实测背书、且不依赖 credit 的速率。
    // =========================================================================
    localparam [1:0] MODE_CREDIT   = 2'd0;
    localparam [1:0] MODE_DEGRADED = 2'd1;
    localparam [1:0] MODE_WAIT     = 2'd2;
    localparam [23:0] CR_TMO_CYC   = CR_TMO_MS * 125000;   // ms → clk125 拍数
    // 降级峰值限速：period ≥ win_total × DEG_DIV → ≤ DEGRADED_KBPS KB/s
    //   向上取整保证"宁可比目标慢，不可超发"（2000 → 63 拍/字节 = 1.984 MB/s）
    localparam integer DEG_DIV = (125000 + DEGRADED_KBPS - 1) / DEGRADED_KBPS;

    reg  [1:0]  mode;
    wire        degr_mode   = (mode == MODE_DEGRADED);
    wire        credit_mode = (mode == MODE_CREDIT);
    // credit/WAIT 用快速常数节拍；只有 DEGRADED 回到 Bresenham（USE_CREDIT=0 不变）
    wire        use_cr_pace = USE_CREDIT && !degr_mode;
    assign      cr_mode     = mode;

    wire win_go    = paced && (use_cr_pace ? cr_pace_tick : pace_tick) && (win_sent < win_total);
    // ★ P7-e2：流循环重入。A 板 SD 读完一段 → GAP → 重读同一段，sender 的
    //   解析器此时已在 PS_DONE；原实现 src_ready 恒 0，第二段第一个字节就进不来
    //   （A_LOOP 2×2 实测 a_pkt 停在 108、B 侧无 stream_reset）。
    //   在 PS_DONE 看到新段首字节 'Y'（0x59）→ 放行这一字节并回 PS_FH0；
    //   hcnt 置 1（'Y' 已作为第 0 字节），后续 19 字节照常走 H0 的表头路径。
    //   只认 'Y' 是为了不把上一段的残余/垃圾当新段；完整 "YXV2" 由 B 的
    //   hdr_parse 校验，sender 这里只负责重新开始解析。
    //   ★ 'Y' 检测单独打一拍（done_is_y），不要把 src_data 的 8 位比较塞进
    //     src_ready_r 的组合锥（pr14 实测该比较让 125M TX 从 +0.146 掉到 −0.151）。
    //     PS_DONE 下 src_data 由 AFIFO 保持稳定，打一拍不影响功能。
    // ★ P7-f：AFIFO BRAM clk2q + 比较 LUT 的最差路径 7.9 ns（pr20 clk2 −0.040）。
    //   先把 src_data 打一拍，再用寄存副本判 'Y' —— 路径拆成
    //   BRAM→src_data_q（短）与 src_data_q→done_is_y（寄存器→LUT→寄存器）。
    //   PS_DONE 下 src_data 由 AFIFO 保持，多一拍不影响重启语义。
    reg [7:0] src_data_q;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) src_data_q <= 8'h00;
        else       src_data_q <= src_data;
    end
    reg done_is_y;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) done_is_y <= 1'b0;
        else       done_is_y <= (src_data_q == 8'h59);
    end
    wire restart_hdr = (ps == PS_DONE) && !flush_req && src_valid && done_is_y;
    // ★ P7-e2：src_ready 打一拍，切断 `win_sent → 32 位比较 → AFIFO csb`
    //   （pr10 最差 −0.412，端点就是 u_afifo 的 BRAM csb）。
    //   push_byte 与 AFIFO 的 rd_en 必须用**同一根**寄存后的 ready，
    //   否则解析器与 FIFO 差一拍（会读错字节）。头/码本/帧体统一多一拍，
    //   吞吐由节拍（CR_PACE_DIV=10 拍/字节）决定，不受影响。
    reg src_ready_r;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) src_ready_r <= 1'b0;
        else       src_ready_r <= frag_room && (pass_thru || win_go || restart_hdr);
    end
    assign src_ready = src_ready_r;
    wire push_byte = src_valid && src_ready_r;

    wire win_last = push_byte && paced && ((win_sent + 32'd1) >= win_total);

    // ★ 窗口边界清 Bresenham 累加器（单驱动重构，2026-12-02 P7-e）：
    //   原实现由解析状态机在 4 处直接写 acc，与本 always 块构成多驱动
    //   （iverilog 后者覆盖所以仿真过，TD 报 HDL-8007）。这里把 4 个条件
    //   合成一根 wire，acc 只在本节一个 always 块里赋值；pace_tick 的时序
    //   保持原样（边界拍仍按原 Bresenham 结果产生）。
    wire        acc_clr =
        (ps == PS_FH0  && push_byte && (hcnt == 5'd19)) ||
        (ps == PS_PRO  && win_last) ||
        (ps == PS_FRH  && push_byte && (fcnt == 3'd4)) ||
        (ps == PS_BODY && win_last);

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            acc       <= 32'd0;
            pace_tick <= 1'b0;
        end else if (paced && !flush_req && !src_paused) begin
            if (acc >= period) begin
                acc       <= acc_clr ? 32'd0 : (acc - period);
                pace_tick <= 1'b1;
            end else begin
                acc       <= acc_clr ? 32'd0 : (acc + win_total);
                pace_tick <= 1'b0;
            end
        end else begin
            // ★ flush 等待期必须**冻结**（不丢拍）：窗口把 win_total 字节摊在
            //   period 拍里，是按拍数定的预算。若冻结期继续走 acc，每拍都会
            //   消费一个 tick 而没有对应的 push，窗口收尾时 win_last 永远凑不齐
            //   → 死锁（p6_e2e 实测过同类问题：tx_en_pulse 丢在包间隔里）。
            //   acc 保持不动，flush 结束后从断点续跑，字节数一个不少。
            //   窗口边界（acc_clr）例外：清零由本节统一执行。
            acc       <= acc_clr ? 32'd0 : acc;
            pace_tick <= 1'b0;
        end
    end


    // flush 置位条件（窗口收尾 / 流截断兜底），供单驱动点使用
    wire flush_set = win_last ||
                     (paced && src_idle_flush && !src_valid && !src_paused);

    // =========================================================================
    // 4) 解析状态机
    // =========================================================================
    // 帧体字节数 = 帧长 − 5
    wire [16:0] body_key = nb2;                                    // KEY: NB×2
    wire [16:0] body_del = {3'b000, mb} + {ch2b, ch1, ch0, 1'b0};  // DELTA: MB + ch×2
    wire [16:0] body_len = (k_b == 8'd0) ? body_key : body_del;

    // ---- DEGRADED 峰值限速（只作用于 USE_CREDIT=1；开环路径逐位不变）----
    wire [31:0] pro_total  = {16'd0, cb_hi, cb_lo} << 5;         // = 新 win_total
    // ★ P7-e2：pro_period 不再组合计算（cb_lo → MULT18 → cmp → period 是
    //   pr11 的 −0.330 路径），改为 pro_total_r → pro_prod_r → compare/mux
    //   两级流水（见状态机末尾）。pro_total 仍保留给 win_total 与流水首级。
    wire [31:0] frh_period = (USE_CREDIT &&
                              ({15'd0, body_len} * DEG_DIV >
                               ((k_b == 8'd0) ? T_KEY_CYC : T_DELTA_CYC)))
                             ? ({15'd0, body_len} * DEG_DIV)
                             : ((k_b == 8'd0) ? T_KEY_CYC : T_DELTA_CYC);

    // 流水终值：product 已寄存，这里只剩比较 + mux（125M 域）
    wire [31:0] frh_period_p = (USE_CREDIT &&
                                (frh_prod_r > ((k_b == 8'd0) ? T_KEY_CYC : T_DELTA_CYC)))
                               ? frh_prod_r
                               : ((k_b == 8'd0) ? T_KEY_CYC : T_DELTA_CYC);

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            ps        <= PS_FH0;
            hcnt      <= 5'd0;
            fcnt      <= 3'd0;
            win_sent  <= 32'd0;
            win_total <= 32'd0;
            period    <= PRO_CYC;
            nf_left   <= 16'd0;
            flush_req <= 1'b0;
            nb2       <= 17'd0;
            mb        <= 14'd0;
            w_lo<=0; w_hi<=0; h_lo<=0; h_hi<=0;
            nf_lo<=0; nf_hi<=0; cb_lo<=0; cb_hi<=0;
            k_b<=0; ch0<=0; ch1<=0; ch2b<=0;
            body_len_r<=17'd0; frh_prod_r<=32'd0; period_pend<=2'd0;
            pro_total_r<=32'd0; pro_prod_r<=32'd0; pro_pend<=2'd0;
            nb32_r<=32'd0; mb_pend<=1'b0;
            period<=PRO_CYC;
        end else begin
            // ★ period_pend 的移位必须放在本 always 块**最前面**：
            //   它在 PS_FRH 分支（case 内）之后写会覆盖 2'b01，导致 period 永不加载。
            period_pend <= {period_pend[0], 1'b0};
            pro_pend    <= {pro_pend[0], 1'b0};

            // ---- 收表头字节（同时直通发出）----
            if (push_byte && (ps == PS_FH0)) begin
                case (hcnt)
                5'd7 : w_lo  <= src_data;
                5'd8 : w_hi  <= src_data;
                5'd9 : h_lo  <= src_data;
                5'd10: h_hi  <= src_data;
                5'd12: nf_lo <= src_data;
                5'd13: nf_hi <= src_data;
                5'd14: cb_lo <= src_data;
                5'd15: cb_hi <= src_data;
                default: ;
                endcase
                hcnt <= hcnt + 5'd1;
            end
            if (push_byte && (ps == PS_FRH)) begin
                case (fcnt)
                3'd0: k_b  <= src_data;
                3'd1: ch0  <= src_data;
                3'd2: ch1  <= src_data;
                3'd3: ch2b <= src_data;
                default: ;
                endcase
                fcnt <= fcnt + 3'd1;
            end

            // ---- 窗口计数 ----
            if (push_byte && paced) win_sent <= win_sent + 32'd1;

            // ---- 状态迁移 ----
            case (ps)
            PS_FH0: if (push_byte && (hcnt == 5'd19)) begin
                nb2       <= {nb32[15:0], 1'b0};
                nb32_r    <= nb32;
                mb_pend   <= 1'b1;
                nf_left   <= {nf_hi, nf_lo};
                win_total <= {16'd0, cb_hi, cb_lo} << 5;   // cbn×32
                pro_total_r <= pro_total;
                pro_pend    <= 2'b01;
                win_sent  <= 32'd0;
                hcnt      <= 5'd0;
                ps        <= PS_PRO;
            end

            PS_PRO: if (win_last) begin
                win_sent  <= 32'd0;
                fcnt      <= 3'd0;
                ps        <= PS_FRH;
            end

            PS_FRH: if (push_byte && (fcnt == 3'd4)) begin
                win_total <= {15'd0, body_len};
                // ★ 按帧类型选周期：KEY（重载 + 起步死窗）用长周期，DELTA 用短周期
                //   frh_period = 上式 + DEGRADED_KBPS 峰值上限（仅 USE_CREDIT=1）
                //   P7-e：period 改为两级流水（body_len_r 本拍锁存，product/比较
                //   在后续两拍完成），不再在本拍组合加载。
                body_len_r  <= body_len;
                period_pend <= 2'b01;
                win_sent  <= 32'd0;
                fcnt      <= 3'd0;
                ps        <= PS_BODY;
            end

            PS_BODY: if (win_last) begin
                win_sent  <= 32'd0;
                nf_left   <= nf_left - 16'd1;
                fcnt      <= 3'd0;
                if (nf_left == 16'd1) ps <= PS_DONE;
                else                  ps <= PS_FRH;
            end

            PS_DONE: if (push_byte) begin
                // restart_hdr 已保证本拍只可能是新段首字节 'Y'；把它当作
                // 表头第 0 字节（hcnt=1），下一拍起走正常 PS_FH0 路径。
                ps       <= PS_FH0;
                hcnt     <= 5'd1;
                fcnt     <= 3'd0;
                win_sent <= 32'd0;
            end
            default: ;
            endcase

            // ---- mb 流水：头末拍锁 nb32，次拍再算 ceil(NB/8) ----
            if (mb_pend) begin
                mb      <= (nb32_r[15:0] + 16'd7) >> 3;
                mb_pend <= 1'b0;
            end

            // ---- period 两级流水（P7-e 125M 收敛）----
            //   边界（fcnt==4）只锁 body_len；下一拍乘 DEG_DIV；再下一拍比较/mux。
            //   前两拍 PS_BODY 仍用旧 period（CREDIT 模式不走 Bresenham，无影响；
            //   DEGRADED 只影响前两个字节的节拍，字节数/顺序不变）。
            if (period_pend[0]) frh_prod_r <= body_len_r * DEG_DIV;
            if (period_pend[1]) period      <= frh_period_p;
            //   码本周期同构：header 末拍锁 total，次拍乘，再次拍比较/mux。
            //   period 复位为 PRO_CYC，流水两拍内不会误发字节。
            if (pro_pend[0]) pro_prod_r <= pro_total_r * DEG_DIV;
            if (pro_pend[1]) period <= (USE_CREDIT && (pro_prod_r > PRO_CYC))
                                        ? pro_prod_r : PRO_CYC;

            // 兜底：流被截断时不要在窗口里死等
            // ★ P7-g2b：用户暂停不算"流被截断"——暂停只停 SD 取数，
            //   frag_mem/解析状态全部保持，恢复后从原字节继续。
            if (paced && src_idle_flush && !src_valid && !src_paused) begin
                ps <= PS_DONE;
            end

            // flush_req：**置优先于清**（单驱动点，见下方 flush_set）。
            // ★ 清除不能等到 PS_DONE：若某窗口字节数恰为 1472 整倍数（残余 0），
            //   flush_req 会一路挂进下一帧，S_IDLE 一见 FIFO 非空就把刚到的几个
            //   字节当"残余"打成小包，破坏分片节奏。规则：S_IDLE 见到即消费——
            //   非空时 FSM 同拍已按旧 frag_cnt 锁存残余发出（旧值，不混入新字节）；
            //   空则无事可冲，直接放开。
            if (flush_set)         flush_req <= 1'b1;
            else if (st == S_IDLE) flush_req <= 1'b0;
        end
    end

    // =========================================================================
    // 5) 分片 FIFO 读写（单 always，指针+计数单驱动）
    // =========================================================================
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            frag_wp  <= 11'd0;
            frag_rp  <= 11'd0;
            frag_cnt <= 12'd0;
        end else begin
            case ({push_byte, frag_pop})
            2'b10: begin
                frag_mem[frag_wp] <= src_data;
                frag_wp  <= frag_wp + 11'd1;
                frag_cnt <= frag_cnt + 12'd1;
            end
            2'b01: begin
                frag_rp  <= frag_rp + 11'd1;
                frag_cnt <= frag_cnt - 12'd1;
            end
            2'b11: begin
                frag_mem[frag_wp] <= src_data;
                frag_wp  <= frag_wp + 11'd1;
                frag_rp  <= frag_rp + 11'd1;
            end
            default: ;
            endcase
        end
    end

    // ================= TX FSM（S_IDLE..S_GAP + P7-b credit 记账）=================
    localparam [2:0] S_IDLE  = 3'd0,   // 等一个可发的分片
               S_START = 3'd1,   // 置 tx_en_pulse（data_length 已稳定）
               S_FEED  = 3'd2,   // 按 payload_req 逐字节喂
               S_WAIT  = 3'd3,   // 等 tx_done
               S_GAP   = 3'd4;   // 包间隔：等核回 IDLE（≥64 拍）

    // ---- P7-b credit 记账（全部状态更新在本块内，单驱动）----
    //   credit_avail   = 最近一次上报的 room（B 的字节 FIFO 剩余）
    //   outstanding    = 上报之后已发射的字节（未到达 B）
    //   门控：credit_avail − outstanding ≥ 待发片长 + 2,960（余量 = 一个分片
    //   1,472 + B 准入余量 1,488——覆盖"上报瞬间恰有分片在途"的记账盲区）
    //   触发：yx_a_credit_rx 的 cr_update 脉冲（仿真同域直连；板上跨域 CDC
    //   在 yx_a_credit_rx 输出口加两级同步，P7-c 收尾项）。
    //   credit 模式下字节流入 frag FIFO 不再走 Bresenham（win_go 直通），
    //   发送节奏完全由 credit 决定：死窗期间 B 不消费 → credit 不回来 → 停发。
    // ★ 占用窗口方案（简单且正确）：A 记住 B 上报的 FIFO 占用基座 + 此后
    //   A 自身发射量；两者之和 = A 对 B 的 FIFO 占用估计（含在途）。门控：
    //   估计占用 + 待发片 ≤ CREDIT_WIN（= B FIFO 深度 − 安全余量 2048）。
    //   cr_update 到来时用 B 的实测 room 重算基座并清零发射计数，自校准。
    reg [15:0] win_used_base;            // cr_update 时 B 的 FIFO 占用（DEPTH-room）
    reg [15:0] launched_cnt;             // cr_update 后 A 发射的字节数
    // ★ P7-e2：win_used_base + launched_cnt 的寄存影子（= 当前占用估计）。
    //   原式 `base + launched + pend` 把两个寄存量的 16 位加法也放进
    //   frag_cnt→win_over→credit_go_r 的组合锥（TD 10 级 / 8 ADDER，−0.950）。
    //   影子在同样的两个事件（cr_update / 发射）更新，数值**逐拍等价**：
    //     复位=0；cr_update=base'+1472；发射 += pend_frag。
    //   这样组合锥只剩 `shadow + pend_frag` 一次加法 + 比较。
    reg [15:0] launched_shadow;
    reg [15:0] cr_room_cur;              // 采样到的 room（观测）
    reg [23:0] cr_idle_cnt;              // 距上次 credit 的拍数（21 位不够 20ms 档）
    wire [15:0] pend_frag    = frag_full ? FRAG_LEN : {4'b0, frag_cnt};
    wire       win_over       = (launched_shadow + pend_frag >
                                 CREDIT_WIN);
    wire       cr_to          = (cr_idle_cnt >= CR_TMO_CYC);
    // ★ credit_go：开环模式（USE_CREDIT=0）恒 1（行为与 P6/P7-a 完全一致）；
    //   CREDIT = B 的占用估计 + 待发片 ≤ CREDIT_WIN；DEGRADED = 恒 1（开环节流）；
    //   WAIT_FIRST = 恒 0（还没拿到 B 的任何余量信息）。
    // ★ P7-e2：段尾放行。源已空闲（src_idle_flush）且只剩残余片时，
//   若 B 上报的 room 装得下「残余片 + 1 个在途分片(1472)」，就允许发射，
//   不再被 win_over 的保守窗口（base+launched+pend）卡死。
//   A_LOOP 2×2 实测：B 等最后 143 B 完成帧，room=1993 够装 143+1472，
//   但 win_over 拒绝 → B 无法腾 room → 死锁。正常包仍走原窗口。
//   比较结果打一拍：tail_ok 只影响段尾，不能把 16 位比较塞进 credit_go_r 锥。
reg tail_ok_r;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) tail_ok_r <= 1'b0;
        else       tail_ok_r <= src_idle_flush && !frag_empty &&
                                (cr_room_cur >= (pend_frag + 16'd1472));
    end
    wire       credit_go     = (!USE_CREDIT) || degr_mode ||
                               (credit_mode && !win_over);

    // P7-e2：发射许可打一拍，让 launched_cnt.ce 只看寄存器与 FSM 状态。
    //   ★ cr_update 当拍作废旧许可：新 room 到达的下一拍若仍用旧 room 算出的
    //     许可，死窗开始（room 16384→0）时最坏多发 1 个分片（1472 B）。
    //     作废一拍后陈旧量 ≤1 B，CREDIT_WIN=8192 的余量账不变。
    reg        credit_go_r;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p)          credit_go_r <= 1'b0;
        else if (cr_update) credit_go_r <= 1'b0;
        else                credit_go_r <= credit_go;
    end

    reg  [2:0]  st;
    // 数据发送器非空（含 S_GAP：厂商核还在 TX_DELAY）→ 给 ctrl_tx 让路
    assign tx_busy = (st != S_IDLE);
    assign buf_empty = frag_empty;
    reg  [7:0]  gap_cnt;
    reg         tx_en_pulse;
    reg  [15:0] frag_bytes;
    reg  [15:0] frag_rd;
    wire        tx_done;
    wire        payload_req;

    // 喂字节条件：在 S_FEED 且本分片还没喂完且 FIFO 非空且厂商要字节
    wire feed_go  = (st == S_FEED) && (frag_rd < frag_bytes);
    assign frag_pop = payload_req && feed_go && !frag_empty;
    // ★ P7-e2：frag_mem 读寄存（预取一级）。
    //   原式 `payload_dat_i = frag_mem[frag_rp]` 把 2K×8 LUTRAM 的
    //   frag_rp[0]（fanout 520）→ DRAM → vendor 5 级 mux → tx_data 串成
    //   8.57ns/7 级（−0.846）。改为读寄存 + 单读地址：
    //     非 pop 拍读 mem[rp]（发射前/空闲时一直预装当前首字节），
    //     pop 拍读 mem[rp+1]（下一拍正好是下一字节）。
    //   字节序列不变：vendor 在 TX_DATA 每拍采 payload_dat_i，pop 同拍 rp+1。
    //   ★ 只有**一个**读地址，不产生"预取/预装"两路数据 mux
    //     （pr9 试过两次读再 mux，路径反而拖到 −1.003）。
    wire [10:0] frag_rd_addr = frag_rp + (frag_pop ? 11'd1 : 11'd0);
    reg  [7:0]  frag_head_r;
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) frag_head_r <= 8'd0;
        else       frag_head_r <= frag_mem[frag_rd_addr];
    end
    wire [7:0] frag_head = frag_head_r;

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            st          <= S_IDLE;
            gap_cnt     <= 8'd0;
            tx_en_pulse <= 1'b0;
            frag_bytes  <= 16'd0;
            frag_rd     <= 16'd0;
            win_used_base<= 16'd0;
            launched_cnt <= 16'd0;
            launched_shadow <= 16'd0;
            cr_room_cur <= 16'd0;
            cr_idle_cnt <= 24'd0;
            cr_timeout_seen <= 1'b0;
            mode        <= USE_CREDIT ? MODE_WAIT : MODE_CREDIT;
        end else begin
            tx_en_pulse <= 1'b0;

            // ---- credit：脉冲触发 + 记账 + 超时 ----
            if (cr_update) begin
                cr_room_cur  <= cr_room;
                // ★ room 可能 > CREDIT_WIN（B FIFO 空 → room=16384 > 14336），
                //   此时 B 的占用 < margin，占用基座取 0（不透支窗口）
                win_used_base<= (cr_room >= CREDIT_WIN) ? 16'd0 : (CREDIT_WIN - cr_room);
                // ★ 不能清零：A 刚发出、尚未到达 B 的分片必须计入在途，
                //   否则 credit 虚高 1 个分片（实测 drop=1 的真因）。
                //   保守假设 1 个分片（1472 B）在途。余量（8192）再覆盖
                //   往返延迟与其余量化误差。
                launched_cnt <= 16'd1472;               // 在途：至少 1 个分片
                // 影子同拍重建：base' + 1472（base' 与上面 win_used_base 同式）
                launched_shadow <= ((cr_room >= CREDIT_WIN) ? 16'd0
                                     : (CREDIT_WIN - cr_room)) + 16'd1472;
                cr_idle_cnt  <= 24'd0;
                // ★ 任何合法 credit（magic/长度已在 yx_a_credit_rx 校验）→ 立即回 CREDIT
                mode         <= MODE_CREDIT;
            end else if (USE_CREDIT && (cr_idle_cnt != CR_TMO_CYC))
                cr_idle_cnt <= cr_idle_cnt + 24'd1;
            // ---- 无 credit 超时 → DEGRADED（开环兜底：慢但不冻结、不丢包）----
            //   cr_update 同拍优先（下一拍 idle 计数已清零，无需重复判）
            if (USE_CREDIT && cr_to && !cr_update && (mode != MODE_DEGRADED)) begin
                mode            <= MODE_DEGRADED;
                cr_timeout_seen <= 1'b1;       // sticky：进过降级（观测/告警）
            end

            case (st)
            S_IDLE: begin
                // 满片优先；否则帧/序幕末尾或源空闲后把残余发出
                // ★ P7-g2b：ctrl_busy=1 时让出 GMII（整包仲裁，控制优先）。
                if ((frag_full || (flush_req && !frag_empty) ||
                    (src_idle_flush && !frag_empty)) &&
                    (credit_go_r || tail_ok_r) && !ctrl_busy) begin
                    // ★ 必须 {4'b0, frag_cnt}：frag_cnt 是 12 位，越界位选在
                    //   iverilog 下返回 X 且不告警 → FSM 永久挂死。
                    frag_bytes  <= frag_full ? FRAG_LEN : {4'b0, frag_cnt};
                    frag_rd     <= 16'd0;
                    launched_cnt <= launched_cnt + pend_frag; // 占用窗口计数
                    launched_shadow <= launched_shadow + pend_frag;
                    st          <= S_START;
                end
            end
            S_START: begin
                tx_en_pulse <= 1'b1;
                st          <= S_FEED;
            end
            S_FEED: begin
                if (frag_pop) begin
                    frag_rd <= frag_rd + 16'd1;
                    if (frag_rd + 16'd1 >= frag_bytes) st <= S_WAIT;
                end
            end
            S_WAIT: if (tx_done) begin
                gap_cnt <= 8'd0;
                st      <= S_GAP;
            end
            S_GAP: begin
                gap_cnt <= gap_cnt + 8'd1;
                if (gap_cnt >= 8'd70) st <= S_IDLE;
            end
            default: st <= S_IDLE;
            endcase
        end
    end

    // =========================================================================
    // 7) 厂商发送核
    // =========================================================================
    eth_udp_tx_gmii u_tx (
        .clk125m        (clk125),
        .reset_p        (rst_p),
        .tx_en_pulse    (tx_en_pulse),
        .tx_done        (tx_done),
        .dst_mac        (DST_MAC),
        .src_mac        (SRC_MAC),
        .dst_ip         (DST_IP),
        .src_ip         (SRC_IP),
        .dst_port       (DST_PORT),
        .src_port       (SRC_PORT),
        .data_length    (frag_bytes),
        .payload_req_o  (payload_req),
        .payload_dat_i  (frag_head),
        .gmii_tx_clk    (gmii_tx_clk),
        .gmii_txen      (gmii_txen),
        .gmii_txd       (gmii_txd)
    );

    // =========================================================================
    // 8) 观测计数
    // =========================================================================
    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            tx_byte_cnt  <= 32'd0;
            tx_pkt_cnt   <= 16'd0;
            tx_short_cnt <= 16'd0;
            tx_frame_cnt <= 16'd0;
        end else begin
            if (push_byte) tx_byte_cnt <= tx_byte_cnt + 32'd1;
            if (tx_done) begin
                tx_pkt_cnt <= tx_pkt_cnt + 16'd1;
                if (frag_bytes != FRAG_LEN) tx_short_cnt <= tx_short_cnt + 16'd1;
            end
            if ((ps == PS_BODY) && win_last) tx_frame_cnt <= tx_frame_cnt + 16'd1;
        end
    end

endmodule
