// yx_b_hdr_parse.v — YXV2 文件头解析 + 码本装载 + 字节流直通
//
// 文件头 20B（实测 vp_*_5f.yxv2 布局）：
//   [0:3]="YXV2" [4]=ver [5]=04 [6]=00 [7:8]=W(L) [9:10]=H(L) [11]=fps
//   [12:13]=nframe(L) [14:15]=codebook 数(L) [16:19]=保留
// 行为：校验 magic 与 W/H/CB 匹配参数（不符置 hdr_err 停机），随后 cb×32B
// 逐字灌 band 码本 BRAM（小端 16b），装载完成置 hdr_ok，此后字节流原样直通
// ixdec（首个到达字节 = 帧头 kind，ixdec 从 S_HDR0 起正好消费）。
//
// ★ 首帧 KEY 强制校验（YX5 遗留债清偿）：码本装载后的第一个直通字节 = 帧 0
//   的 kind（0=KEY 1=DELTA）。首帧若为 DELTA，合并流将读未初始化窗 → 静默
//   全错；此处校验首字节必须 0，违规置 hdr_err（TB GATE 有 phe 判据收口）。
//   校验不吞字节——同拍直通照常（out_valid 与检查并行）。
//
// ★ 输入 skid（1 字节弹性寄存器，2026-12-02 时序收敛）：
//   入口字节先寄存一拍再进状态机/直通口，切断 eth_rx bfifo (BRAM) →
//   st 次态锥的组合路径（TD: u_bfifo → u_hdr/st_reg[*]，SWNS −0.167）。
//   out_valid / out_data / in_ready / f0_chk 必须全部改吃寄存字节：
//   只加输入寄存而保留当拍组合直通，会在"码本末字节 → 首帧 kind"那一拍吞字节。
//
// 回压语义：头/码本阶段每拍消费 1 字节，in_ready 恒 1（码本写 1 字/拍 ≤ 字节率）；
//   PASS 段 skid 即输出寄存级，out_ready 反压时留住当前字节，in_ready 随之关闭。
module yx_b_hdr_parse #(
    parameter W      = 1280,
    parameter H      = 720,
    parameter CBSIZE = 1024,
    // 字节到达看门狗（拍 @100M）。50 ms = 5,000,000 拍。
    // ★ 依据（实测）：A 侧 credit 超时是 CR_TMO_MS=10 ms，P7-a 实测 B 的最长
    //   消费死窗在 4.11 MB/s 档约 15 ms —— 1 ms 的阈值会在**每个死窗**都误判成
    //   段尾（bboard 实测：1 ms 档下 3 ms 停顿即 ok_fall=1/err=1/done=1）。
    //   50 ms 同时是 10 ms 降级阈值的 5 倍、最长死窗的 3.3 倍。
    parameter integer IDLE_TMO_CYC = 5000000
)(
    input  wire        clk,
    input  wire        rst_n,
    // ---- 入口字节流 ----
    input  wire        in_valid,
    input  wire [7:0]  in_data,
    output wire        in_ready,
    // ---- 出口字节流（→ ixdec）----
    output wire        out_valid,
    output wire [7:0]  out_data,
    input  wire        out_ready,
    // ---- 码本写口（→ band）----
    output reg         book_we,
    output reg  [13:0] book_wa,
    output reg  [15:0] book_wd,
    // ---- 状态 ----
    output reg         hdr_ok,
    output reg         hdr_err,
    // ---- P7-d：片段重同步 ----
    //   连续 IDLE_TMO_CYC 拍无有效字节 → 认为一段播完，回到 S_MAGIC 等新头；
    //   之后真正认到 "YXV2" 时打一拍 stream_reset（给 ixdec 回 S_HDR0）。
    output reg         stream_reset,

    // ---- P7-g2b：暂停/恢复控制通道（UDP 5002 → yx_b_ctrl_rx）----
    //   pause_hold=1 时冻结字节到达看门狗：区分"用户暂停"与"段尾"。
    //   暂停长短不受 IDLE_TMO_CYC 限制；RESUME 丢失时，第一字节到达会由
    //   yx_b_eth_rx 侧清 pause_hold（本模块只读取，不参与清除）。
    input  wire        pause_hold
);
    localparam S_MAGIC = 3'd0, S_PARAM = 3'd1,
               S_CB    = 3'd3, S_PASS  = 3'd4, S_ERR   = 3'd5;

    reg [2:0]  st;
    reg [4:0]  bidx;                  // 头内字节序号 0..19
    reg [15:0] w_r, h_r, nf_r, cb_r;
    reg [15:0] cb_cnt;                // 已装载字节/2 的字计数
    reg [7:0]  lo_b;
    reg        lo_v;
    reg        f0_chk;                // 首帧 kind 字节已校验
    // ---- P7-d 重同步 ----
    reg [22:0] idle_cnt;              // 距上一个有效字节的拍数（50ms 需 23 位）
    reg        rs_armed;              // 看门狗已触发 → 等 "YXV2" 再打 reset
    reg        to_c;                  // 23 位比较结果（独立一级）
    reg        to_r;                  // 超时条件打一拍（缩短 st 次态锥）

    // ---- 输入 skid（1 字节弹性寄存器）----
    //   头/码本阶段：FSM 每拍消费一个 skid 字节，in_ready 恒 1；
    //   PASS 段：skid 即输出寄存级，out_ready 反压时留住当前字节。
    //   ★ 四处同源：out_valid / out_data / in_ready / f0_chk 都只能看 skid_d。
    reg  [7:0] skid_d;
    reg        skid_v;
    wire skid_pop = skid_v && ((st == S_PASS) ? out_ready : 1'b1);
    assign in_ready  = !skid_v || skid_pop;
    assign out_valid = skid_v && (st == S_PASS);
    assign out_data  = skid_d;
    wire get = skid_pop;          // 本拍 FSM/输出口实际消费的字节
    reg [15:0] dbg_cnt = 16'd0;
    always @(posedge clk) dbg_cnt <= dbg_cnt + (get ? 16'd1 : 16'd0);
    always @(posedge clk) begin
        if (get && dbg_cnt < 16'd12)
            $display("PARSE %0d (st=%0d): %02x", dbg_cnt, st, skid_d);
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_MAGIC; bidx <= 5'd0;
            w_r <= 16'd0; h_r <= 16'd0; nf_r <= 16'd0; cb_r <= 16'd0;
            cb_cnt <= 16'd0; lo_b <= 8'd0; lo_v <= 1'b0;
            f0_chk <= 1'b0;
            book_we <= 1'b0; book_wa <= 14'd0; book_wd <= 16'd0;
            hdr_ok <= 1'b0; hdr_err <= 1'b0;
            idle_cnt <= 23'd0; rs_armed <= 1'b0; stream_reset <= 1'b0;
            to_c     <= 1'b0;
            to_r     <= 1'b0;
            skid_d   <= 8'd0; skid_v <= 1'b0;
        end else begin
            book_we <= 1'b0;
            stream_reset <= 1'b0;

            // ---- 输入 skid 更新 ----
            //   捕获优先：同拍可"消费旧字节 + 收下新字节"（吞吐 1 字节/拍）。
            if (in_valid && in_ready) begin
                skid_d <= in_data;
                skid_v <= 1'b1;
            end else if (skid_pop) begin
                skid_v <= 1'b0;
            end

            // ---- P7-d 重同步（单驱动：与主状态机同一个 always 块）----
            //   看门狗：只有"已经离开 S_MAGIC"才计时（等头时本来就空闲）
            //   ★ 计时基准仍是入口字节"到达"(in_valid)，不是 skid 消费：否则
            //     下游 50 ms 级反压时 skid 满载会被误判成段尾。
            //   ★ P7-g2b：pause_hold=1（用户暂停）时冻结计数，不触发看门狗；
            //     恢复后从冻结值继续计时，等于把暂停期间"时间静止"。
            if (in_valid)                  idle_cnt <= 23'd0;
            else if (pause_hold)           idle_cnt <= idle_cnt;          // 冻结
            else if (idle_cnt != IDLE_TMO_CYC[22:0]) idle_cnt <= idle_cnt + 23'd1;

            //   超时条件先打一拍（to_r）：否则 `st != S_MAGIC && idle_cnt >= TMO`
            //   直接进 st 的次态锥，实测把 clk100 域 SWNS 从 +0.228 拖到 −0.344
            //   （最差路径 u_ethrx/u_bfifo → u_hdr/st_reg[2]）。
            to_c <= (idle_cnt >= IDLE_TMO_CYC[22:0]);          // 比较单独成级
            to_r <= (!in_valid && !pause_hold && (st != S_MAGIC) && to_c);
            //   超时 → 回 S_MAGIC 等新片段（hdr_err 保持 sticky，不掩盖真错）
            if (to_r) begin
                st      <= S_MAGIC;
                bidx    <= 5'd0;
                lo_v    <= 1'b0;
                f0_chk  <= 1'b0;
                hdr_ok  <= 1'b0;
                cb_cnt  <= 16'd0;
                rs_armed<= 1'b1;
            end
            //   认到新片段头（"YXV2" 四字节全部校验通过那拍）→ 给 ixdec 一拍 stream_reset
            //   ★ 不在"见 Y"就打：那时魔数还没校验，数据里的偶然 'Y' 会误复位
            if (rs_armed && get && (st == S_MAGIC) && (bidx == 4'd3) && (skid_d == 8'h32)) begin
                stream_reset <= 1'b1;
                rs_armed     <= 1'b0;
            end
            if (book_we) book_wa <= book_wa + 14'd1;   // band 写在次拍，写完再进下一址
            if (get) begin
                case (st)
                S_MAGIC: begin
                    if ((bidx == 0 && skid_d != 8'h59) ||
                        (bidx == 1 && skid_d != 8'h58) ||
                        (bidx == 2 && skid_d != 8'h56) ||
                        (bidx == 3 && skid_d != 8'h32)) begin
                        hdr_err <= 1'b1; st <= S_ERR;
                    end
                    bidx <= bidx + 5'd1;
                    if (bidx == 4'd3) st <= S_PARAM;
                end
                S_PARAM: begin
                    case (bidx)
                    5'd7:  w_r[7:0]   <= skid_d;
                    5'd8:  w_r[15:8]  <= skid_d;
                    5'd9:  h_r[7:0]   <= skid_d;
                    5'd10: h_r[15:8]  <= skid_d;
                    5'd12: nf_r[7:0]  <= skid_d;
                    5'd13: nf_r[15:8] <= skid_d;
                    5'd14: cb_r[7:0]  <= skid_d;
                    5'd15: cb_r[15:8] <= skid_d;
                    default: ;
                    endcase
                    // ★ 校验并入末字节拍（不占独立状态——独立状态会吞一个字节）
                    if (bidx == 5'd19) begin
                        if (w_r == W[15:0] && h_r == H[15:0] && cb_r == CBSIZE[15:0]) begin
                            cb_cnt  <= 16'd0; lo_v <= 1'b0;
                            book_wa <= 14'd0;
                            st <= S_CB;
                        end else begin
                            hdr_err <= 1'b1; st <= S_ERR;
                        end
                    end else
                        bidx <= bidx + 5'd1;
                end
                S_CB: begin
                    if (!lo_v) begin
                        lo_b  <= skid_d;
                        lo_v  <= 1'b1;
                    end else begin
                        book_we <= 1'b1;
                        book_wd <= {skid_d, lo_b};
                        cb_cnt  <= cb_cnt + 16'd1;
                        lo_v    <= 1'b0;
                        // ★ book_wa 在 book_we 拍后自增：band 的写晚一拍，
                        //   用的必须是当前字的地址（同拍自增会写 wa+1、漏 wa）
                        if (cb_cnt == CBSIZE * 16 - 1) begin
                            hdr_ok <= 1'b1;
                            st     <= S_PASS;
                        end
                    end
                end
                S_PASS: begin
                    // ★ 首帧 KEY 强制校验：直通首字节 = 帧 0 kind，必须 0（KEY）。
                    //   不吞字节——同拍直通照常，违规仅置 hdr_err 由 GATE 收口。
                    if (!f0_chk) begin
                        f0_chk <= 1'b1;
                        if (skid_d != 8'h00) begin
                            hdr_err <= 1'b1;
                            if (hdr_err == 1'b0)
                                $display("HDRPARSE-ERR: first frame kind=%02h (want 00=KEY)", skid_d);
                            st <= S_ERR;
                        end
                    end
                end
                default: st <= S_ERR;
                endcase
            end
        end
    end
endmodule
