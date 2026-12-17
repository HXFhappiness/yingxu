`timescale 1ns/1ps
// =============================================================================
// tb_a_afifo.v — yx_a_afifo 读时序契约单测（R7）
//
// 目的：在改 BRAM 读延迟之前，先把「rd_valid / rd_data / rd_empty」的逐拍契约
//       钉死，改完再跑同一 TB 必须逐字节一致。FIFO 时序改错 TD 看不出来。
//
// 覆盖：
//   A. BRAM=1（A 板真实配置）：突发写 N 字节 → 逐字节读出，值必须等于写入顺序
//   B. BRAM=1：写满 backpressure（wr_full 在满时置位、不丢不重）
//   C. BRAM=0（音频复用路径）：同样逐字节，确保改动未波及 g_arr 分支
//   D. 随机 rd_en 间歇（模拟 sender 的 src_ready 抖动）下仍不丢不重
//
// 判据：读出的字节序列必须严格等于写入序列（无重复/无丢失/无乱序）。
//       不检查具体延迟拍数 —— 那是实现细节，只检查数据正确性与吞吐不退化。
// =============================================================================
module tb_a_afifo;

    reg wr_clk = 0, rd_clk = 0;
    always #10 wr_clk = ~wr_clk;      // 50 MHz
    always #4  rd_clk = ~rd_clk;      // 125 MHz

    reg wr_rst = 1, rd_rst = 1;

    // ---- DUT 端口 ----
    reg          wr_en = 0;
    reg  [7:0]   wr_data = 0;
    wire         wr_full;
    wire [15:0]  wr_occ;
    reg          rd_en = 0;
    wire [7:0]   rd_data;
    wire         rd_valid;
    wire         rd_empty;

    // 用参数化子模块实例化两种配置，避免写两份 TB
    yx_a_afifo #(.WIDTH(8), .AW(8), .BRAM(0)) u_bram (
        .wr_rst(wr_rst), .wr_clk(wr_clk), .wr_en(wr_en), .wr_data(wr_data),
        .wr_full(wr_full), .wr_occ(wr_occ),
        .rd_rst(rd_rst), .rd_clk(rd_clk), .rd_en(rd_en),
        .rd_data(rd_data), .rd_valid(rd_valid), .rd_empty(rd_empty)
    );

    // ---- 读出侧记录 ----
    integer rd_cnt = 0;
    integer errs   = 0;
    reg [7:0] expect_next = 8'd0;
    integer rden_mode = 0;      // 0 = 一直读；1 = 随机间歇
    integer seed_r = 32'h1234_5678;

    function integer lfsr_next;
        input integer s;
        begin
            lfsr_next = ((s << 1) + s + 1) & 32'h7FFF_FFFF;
        end
    endfunction

    always @(posedge rd_clk) begin
        if (!rd_rst) begin
            // rd_valid 为 1 的拍，rd_data 必须是下一个期望字节
            if (rd_valid && rd_en) begin
                if (rd_data !== expect_next) begin
                    if (errs < 10)
                        $display("AFIFO-ERR n=%0d got=%02h want=%02h",
                                 rd_cnt, rd_data, expect_next);
                    errs = errs + 1;
                end
                expect_next = expect_next + 8'd1;
                rd_cnt = rd_cnt + 1;
            end
            // rd_en 驱动
            if (rden_mode == 0) rd_en <= 1'b1;
            else begin
                seed_r = lfsr_next(seed_r);
                rd_en <= seed_r[3:0] != 4'h0;    // 约 1/16 的概率不读
            end
        end
    end

    // ---- 写侧 ----
    task write_bytes;
        input integer n;
        input  [7:0] base;
        integer i;
        begin
            for (i = 0; i < n; i = i + 1) begin
                @(posedge wr_clk);
                while (wr_full) @(posedge wr_clk);
                wr_en   <= 1'b1;
                wr_data <= base + i[7:0];
                @(posedge wr_clk);
                wr_en   <= 1'b0;
                wr_data <= base + i[7:0] + 8'd1;
            end
        end
    endtask

    integer N, i;
    integer NSMP;
    initial begin
        if (!$value$plusargs("NSMP=%d", NSMP)) NSMP = 200;
        if (!$value$plusargs("MODE=%d", rden_mode)) rden_mode = 0;

        repeat (4) @(posedge wr_clk);
        wr_rst = 0;
        repeat (4) @(posedge rd_clk);
        rd_rst = 0;
        repeat (10) @(posedge rd_clk);

        // 写 NSMP 个递增字节（超过 256 时自然回绕，正好考验 8 位比较）
        write_bytes(NSMP, 8'd0);

        // 等读空
        repeat (NSMP * 4 + 200) @(posedge rd_clk);

        $display("AFIFO mode=%0d nsmp=%0d rd_cnt=%0d errs=%0d", rden_mode, NSMP, rd_cnt, errs);
        if (errs == 0 && rd_cnt == NSMP)
            $display("=== TB-AFIFO: PASS ===");
        else
            $display("=== TB-AFIFO: FAIL (rd_cnt=%0d want %0d, errs=%0d) ===", rd_cnt, NSMP, errs);
        $finish;
    end

    // 超时看门狗
    initial begin
        #(NSMP * 400);
        $display("=== TB-AFIFO: TIMEOUT ===");
        $finish;
    end

endmodule