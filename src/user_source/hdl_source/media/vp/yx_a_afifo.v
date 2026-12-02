// yx_a_afifo.v — A 板 50 MHz → 125 MHz 异步字节 FIFO
//
// ★ 本文件由 yx_b_eth_rx.v 的 yx_b_afifo 机械复制并改名（2026-12-02, P7-e1），
//   逻辑逐字节相同；B 侧原文件零改动。复制原因：A 工程不应为了一个 FIFO
//   把整个 B 侧 eth_rx 拖进源单。
//   - 格雷码指针 + 两级同步；容量 2^AW 字节（默认 AW=14 → 16 KB）。
//   - BRAM=1 时显式例化 EG_LOGIC_BRAM（IMPLEMENT="32K"），与 B 板同构；
//     推断路径拿不到 32Kb 池，必须显式例化（P5-P1 结论）。
//   - 读侧 FWFT：rd_valid=1 时 rd_data 有效，rd_en 消费当前字。
//
module yx_a_afifo #(
    parameter WIDTH = 8,
    parameter AW    = 13,
    // ★ P7-a：存储实现选择。0 = reg 数组推断（小 FIFO 用，如描述符 FIFO）；
    //   1 = 显式例化 EG_LOGIC_BRAM（IMPLEMENT="32K"）。
    //   为什么大 FIFO 必须用 1：字节 FIFO 扩到 AW=14（16,384×8 = 128 Kbit）后，
    //   bram9k 池只剩 2 块（推断需要 ~16 块），TD 会按资源上限把它踢成分布式
    //   RAM（P5 实测 ~15.7K LUT 的重演）；而 32Kb 池有 6 块空闲，128 Kbit
    //   恰好 = 4 块 bram32k。推断路径永远拿不到 32Kb 池（P5-P1 结论），必须
    //   显式例化原语并指定 IMPLEMENT="32K"。
    parameter BRAM  = 0
)(
    input  wire             wr_rst,
    input  wire             wr_clk,
    input  wire             wr_en,
    input  wire [WIDTH-1:0] wr_data,
    output wire             wr_full,
    output wire [AW:0]      wr_occ,
    input  wire             rd_rst,
    input  wire             rd_clk,
    input  wire             rd_en,
    output wire [WIDTH-1:0] rd_data,
    output wire             rd_valid,
    output wire             rd_empty
);
    localparam DEPTH = (1 << AW);
    localparam PT    = AW + 1;

    // 格雷→二进制**两级流水**（原 13 级串行 XOR 在 100MHz 域实测 −337 ps）。
    //   低半段用"上一拍的高半结果 + 同一拍的格雷低半快照(g_lo_q)"配种，拼接自洽；
    //   代价是占用估算多滞后 1 拍 → 更保守（full 更早），方向安全。
    //   ★ 注意：**不要**改成"平衡前缀树"写法 —— TD elaborate 会报 HDL-8007
    //   （part-select direction / 局部 reg 位宽推断错）并把本模块判成黑盒。
    localparam PH = PT/2;
    function [PT-1:PH] g2b_hi;
        input [PT-1:0] g;
        integer i;
        begin
            g2b_hi[PT-1] = g[PT-1];
            for (i = PT-2; i >= PH; i = i - 1)
                g2b_hi[i] = g2b_hi[i+1] ^ g[i];
        end
    endfunction
    function [PH-1:0] g2b_lo;
        input [PH-1:0] gl;
        input          seed;                    // = bin[PH]（高半最低位）
        integer i;
        begin
            g2b_lo[PH-1] = seed ^ gl[PH-1];
            for (i = PH-2; i >= 0; i = i - 1)
                g2b_lo[i] = g2b_lo[i+1] ^ gl[i];
        end
    endfunction

    // ---------------- 写域 ----------------
    reg  [PT-1:0] wbin, wgray;
    reg  [AW-1:0] wptr;
    reg  [PT-1:0] rgray_w1, rgray_w2;
    reg  [PT-1:PH] rbin_whi;      // 高半段（寄存）
    reg  [PH-1:0]  g_lo_q;        // 与 rbin_whi 同拍的格雷低半快照
    reg  [PT-1:0]  rbin_w_q;      // 拼好的二进制读指针（= 上一拍 rgray_w2 的转换）
    wire [PT-1:0] wbin_nxt = wbin + 1'b1;
    wire [PT-1:0] wgray_nxt = wbin_nxt ^ (wbin_nxt >> 1);

    assign wr_occ  = wbin - rbin_w_q;
    // ★ P2b：full 用经典格雷判定（wgray == 读指针格雷"高两位取反"），
    //   不再走 g2b+减法+比较。等价性：占用 == DEPTH ⟺ 两个 PT 位格雷指针
    //   仅最高两位互为反相。方向同样保守（同步后的读指针滞后 → 更早 full）。
    assign wr_full = (wgray == {~rgray_w2[PT-1:PT-2], rgray_w2[PT-3:0]});

    // ---------------- 读域 ----------------
    reg  [PT-1:0] rbin, rgray;
    reg  [AW-1:0] rptr;
    reg  [PT-1:0] wgray_r1, wgray_r2;
    wire [PT-1:0] rbin_nxt = rbin + 1'b1;
    wire [PT-1:0] rgray_nxt = rbin_nxt ^ (rbin_nxt >> 1);
    wire [AW-1:0] rptr_nxt = rptr + 1'b1;

    // ★★ P2b：读侧**完全不需要**格雷→二进制转换。占用的三个用法都等价于
    //   格雷指针比较（格雷码是双射）：
    //     occ == 0  ⟺ wgray_r2 == rgray
    //     occ != 0  ⟺ wgray_r2 != rgray
    //     occ >  1  ⟺ wgray_r2 != rgray_nxt   （弹出一个后仍非空）
    //   原实现是 g2b（13 级串行 XOR）+ 减法 + 比较，实测
    //   u_bfifo/wgray_r2 → dvalid_r −198 ps，是全设计最后两条违例之一。
    wire rd_zero  = (wgray_r2 == rgray);
    wire rd_more  = (wgray_r2 != rgray_nxt);   // 弹出后仍非空（= occ > 1）

    // rd_data 由存储分支给出（BRAM=1 → g_bram.dob；BRAM=0 → g_arr.dout_r）
    reg             dvalid_r;

    assign rd_valid = dvalid_r;
    assign rd_empty = rd_zero && !dvalid_r;

    // ★ 存储读地址（唯一）：消费拍预取下一字，其余拍保持当前字。
    //   = pop ? rptr+1 : rptr —— 写成加法正好省掉一个地址多路器。
    wire                   pop    = dvalid_r && rd_en;
    wire [AW-1:0]          mem_ra = rptr + {{(AW-1){1'b0}}, pop};

    // ---------------- 存储体（按 BRAM 参数二选一）----------------
    // ★ 两种实现的读出时序**逐拍等价**：
    //   · 数组：dout_r <= mem[mem_ra]（组合读、当拍沿打入寄存器）；
    //   · BRAM：地址 mem_ra 当拍沿锁存，dob 下一拍出现同一地址的值。
    //   两者都是"cycle N+1 看到 Cycle N 采样地址的值"，故 dvalid 指针逻辑
    //   完全不用改（这是 P5-P1 验证过的同构，不是近似）。
    generate
    if (BRAM != 0) begin : g_bram
        // 显式厂商 BRAM：真双口（A 写 @wr_clk / B 读 @rd_clk）。
        // 16,384×8 = 128 Kbit = 4 块 bram32k（IMPLEMENT="32K"）。
        wire [WIDTH-1:0] dob_i;
        EG_LOGIC_BRAM #(
            .DATA_WIDTH_A (WIDTH),
            .DATA_WIDTH_B (WIDTH),
            .ADDR_WIDTH_A (AW),
            .ADDR_WIDTH_B (AW),
            .BYTE_ENABLE  (0),
            .MODE         ("DP"),            // A 写 / B 读，真双时钟
            .REGMODE_A    ("NOREG"),
            .REGMODE_B    ("NOREG"),         // 同步读：地址打入 → 下一拍出数
            .WRITEMODE_A  ("NORMAL"),
            .WRITEMODE_B  ("NORMAL"),
            .RESETMODE    ("ASYNC"),
            .INIT_FILE    ("NONE"),
            .FILL_ALL     ("NONE"),
            .IMPLEMENT    ("32K")
        ) u_mem (
            .dia   (wr_data),
            .addra (wptr),
            .cea   (1'b1),
            .ocea  (1'b1),
            .clka  (wr_clk),
            .wea   (wr_en && !wr_full),
            .rsta  (1'b0),
            .bea   (1'b1),
            .dib   ({WIDTH{1'b0}}),
            .addrb (mem_ra),
            .ceb   (1'b1),
            .oceb  (1'b1),
            .clkb  (rd_clk),
            .web   (1'b0),
            .rstb  (1'b0),
            .beb   (1'b1),
            .doa   (),
            .dob   (dob_i)
        );
        assign rd_data = dob_i;      // dob 每拍保持 = mem[mem_ra]，与数组 dout_r 等价
    end else begin : g_arr
        reg [WIDTH-1:0] mem    [0:DEPTH-1];
        reg [WIDTH-1:0] dout_r;
        always @(posedge wr_clk) begin
            if (wr_en && !wr_full) mem[wptr] <= wr_data;
        end
        always @(posedge rd_clk or posedge rd_rst) begin
            if (rd_rst) dout_r <= {WIDTH{1'b0}};
            else        dout_r <= mem[mem_ra];
        end
        assign rd_data = dout_r;
    end
    endgenerate

    always @(posedge wr_clk or posedge wr_rst) begin
        if (wr_rst) begin
            wbin <= {PT{1'b0}};
            wgray <= {PT{1'b0}};
            wptr <= {AW{1'b0}};
            rgray_w1 <= {PT{1'b0}};
            rgray_w2 <= {PT{1'b0}};
            rbin_whi <= {(PT-PH){1'b0}};
            g_lo_q   <= {PH{1'b0}};
            rbin_w_q <= {PT{1'b0}};
        end else begin
            rgray_w1 <= rgray;
            rgray_w2 <= rgray_w1;
            // 两级 g2b 流水（见上）：高半寄存；低半用同拍低半快照 + 高半结果配种
            rbin_whi <= g2b_hi(rgray_w2);
            g_lo_q   <= rgray_w2[PH-1:0];
            rbin_w_q <= {rbin_whi, g2b_lo(g_lo_q, rbin_whi[PH])};
            if (wr_en && !wr_full) begin
                wptr  <= wptr + 1'b1;
                wbin  <= wbin_nxt;
                wgray <= wgray_nxt;
            end
        end
    end

    always @(posedge rd_clk or posedge rd_rst) begin
        if (rd_rst) begin
            rbin <= {PT{1'b0}};
            rgray <= {PT{1'b0}};
            rptr <= {AW{1'b0}};
            wgray_r1 <= {PT{1'b0}};
            wgray_r2 <= {PT{1'b0}};
            dvalid_r <= 1'b0;
        end else begin
            wgray_r1 <= wgray;
            wgray_r2 <= wgray_r1;
            // ★ P5-P1：读口唯一地址 + 无条件同步读（BRAM 分支由原语完成同件事）。
            //   合并为 mem_ra = 消费则 +1 否则不动（= pop ? rptr+1 : rptr），
            //   读出每拍无气泡，逐拍语义与旧版完全一致。
            if (pop) begin
                // 消费当前字节；同时预取下一个（≥2 字节时无气泡）
                rbin  <= rbin_nxt;
                rgray <= rgray_nxt;
                rptr  <= rptr_nxt;
                dvalid_r <= rd_more;
            end else if (!dvalid_r) begin
                dvalid_r <= !rd_zero;
            end
        end
    end

endmodule
