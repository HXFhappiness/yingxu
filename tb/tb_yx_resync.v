// tb_yx_resync.v — P7-d §1：B 侧流重同步单测（片段间隔 + 看门狗 + ixdec 回 S_HDR0）
//
// 只接 hdr_parse + ixdec（不接 ixbuf/band/SDRAM/scanout），因此跑得很快：
// 两段完整 .yxv2 之间插 ≥1.2 ms 静默（> IDLE_TMO_CYC=1 ms）。
//
// 判据（只看 GATE / TB-SUMMARY）：
//   1. hdr_ok 上升沿恰 2 次（两段各自解析成功）
//   2. stream_reset 脉冲恰 1 次（第二段认到头时；第一段是上电态无需复位）
//   3. frame_started = 10、frame_done = 10（两段各 5 帧）
//   4. hdr_err 全程无上升沿
//   5. 第二段首帧 kind = 0（KEY）
`timescale 1ns/1ps
module tb_yx_resync;
    // ★ 段间隔必须 > IDLE_TMO_CYC(50 ms)：看门狗 50 ms 才有资格判"段尾"。
    //   60 ms = 6,000,000 拍（原 1.2 ms 是 1 ms 时代的数，已随阈值同步放大）。
    localparam integer GAP_CYC = 6000000;
    // +PAUSE=<cyc>：段内中途停顿（验证"停顿不等于段尾"）。默认 0 = 跑两段连播用例。
    integer pause_cyc = 0;
    initial if (!$value$plusargs("PAUSE=%d", pause_cyc)) pause_cyc = 0;

    reg clk = 1'b0;
    always #5 clk = ~clk;                   // 100 MHz

    reg rst_n = 1'b0;
    initial begin #200; rst_n = 1'b1; end

    // ---- 源文件 ----
    reg  [7:0] smem [0:1048575];
    integer slen, i, sf, b;
    reg [255:0] path;
    initial begin
        if (!$value$plusargs("STREAM=%s", path)) begin
            $display("TB-ERR: +STREAM 必需"); $finish;
        end
        sf = $fopen(path, "rb");
        if (sf == 0) begin $display("TB-ERR: 打不开 %0s", path); $finish; end
        i = 0;
        while (!$feof(sf)) begin
            b = $fgetc(sf);
            if (b >= 0) begin smem[i] = b[7:0]; i = i + 1; end
        end
        $fclose(sf);
        slen = i;
        $display("RESYNC stream=%0s bytes=%0d gap=%0d cyc (tmo=50ms)", path, slen, GAP_CYC);
    end

    // ---- DUT ----
    reg  v = 1'b0;
    reg  [7:0] d = 8'd0;
    wire rdy;
    wire out_v, out_rdy;
    wire [7:0] out_d;
    wire book_we; wire [13:0] book_wa; wire [15:0] book_wd;
    wire hdr_ok, hdr_err, srst, dec_rdy;

    yx_b_hdr_parse #(.W(1280), .H(720), .CBSIZE(1024)) u_hdr (
        .clk(clk), .rst_n(rst_n),
        .in_valid(v), .in_data(d), .in_ready(rdy),
        .out_valid(out_v), .out_data(out_d), .out_ready(dec_rdy),
        .book_we(book_we), .book_wa(book_wa), .book_wd(book_wd),
        .hdr_ok(hdr_ok), .hdr_err(hdr_err), .stream_reset(srst)
    );

    wire        ix_we;
    wire [16:0] ix_blk;
    wire [9:0]  ix_idx;
    wire        fdone, fstarted, fkind;
    wire [15:0] fno;

    yx_vp_ixdec #(.W(1280), .H(720), .CBSIZE(1024)) u_dec (
        .clk(clk), .rst_n(rst_n),
        .stream_valid(out_v), .stream_data(out_d), .stream_ready(dec_rdy),
        .ix_we(ix_we), .ix_blk(ix_blk), .ix_idx(ix_idx), .ix_rdy(1'b1),
        .frame_done(fdone), .frame_key(), .frame_no(fno),
        .frame_started(fstarted), .frame_kind(fkind),
        .stream_reset(srst)
    );
    assign out_rdy = dec_rdy;

    // ---- 计数 ----
    integer n_ok = 0, n_srst = 0, n_start = 0, n_done = 0, n_err = 0, n_fall = 0;
    integer n_key2 = 0;
    reg ok_r = 0, err_r = 0, sr_r = 0, st_r = 0;
    always @(posedge clk) begin
        if (!rst_n) begin ok_r<=0; err_r<=0; sr_r<=0; st_r<=0; end
        else begin
            ok_r <= hdr_ok;
            if (hdr_ok && !ok_r) n_ok  = n_ok  + 1;
            if (!hdr_ok && ok_r) n_fall = n_fall + 1;   // hdr_ok 跌落 = 被当段尾
            err_r<= hdr_err; if (hdr_err&& !err_r) n_err = n_err + 1;
            sr_r <= srst;    if (srst && !sr_r) n_srst = n_srst + 1;
            st_r <= fstarted;if (fstarted && !st_r) begin
                n_start = n_start + 1;
                if (n_start == 6) n_key2 = fkind;   // 第二段首帧 kind
            end
            if (fdone) n_done = n_done + 1;
        end
    end

    // ---- 一段完整喂入（握手；喂完返回）----
    task feed_seg;
        reg fin;
        begin
            fin = 1'b0;
            v <= 1'b1; d <= smem[0]; i = 1;
            while (!fin) begin
                @(posedge clk);
                // 段内中途停顿（+PAUSE）：模拟 credit 死窗期间 A 不推字节
                if ((pause_cyc > 0) && (i == slen/2)) begin
                    v <= 1'b0;
                    repeat (pause_cyc) @(posedge clk);
                    v <= 1'b1;
                end
                if (rdy) begin
                    if (i >= slen) begin v <= 1'b0; i = 0; fin = 1'b1; end
                    else begin d <= smem[i]; i = i + 1; end
                end
            end
        end
    endtask

    // ---- 两段喂入（段间静默 > 1 ms）----
    initial begin : feed
        wait (rst_n === 1'b1);
        repeat (20) @(posedge clk);
        if (pause_cyc > 0) begin
            feed_seg;                          // 单段 + 中途停顿
        end else begin
            feed_seg;                          // 段 1
            repeat (GAP_CYC) @(posedge clk);   // 段间静默
            feed_seg;                          // 段 2
        end
        // 收尾：等 ixdec 把末帧补丁排空（末 DELTA 有 ~5.6k 个 changed 块）
        repeat (40000) @(posedge clk);

        $display("RESYNC ok=%0d fall=%0d srst=%0d start=%0d done=%0d err=%0d key2=%0d pause=%0d",
                 n_ok, n_fall, n_srst, n_start, n_done, n_err, n_key2, pause_cyc);
        if (pause_cyc > 0) begin
            // 单段 + 段内停顿：hdr_ok 不得跌落、无错、5 帧全解
            if (n_ok == 1 && n_fall == 0 && n_start == 5 && n_done == 5 && n_err == 0)
                $display("TB-SUMMARY: ALL PASS");
            else $display("TB-SUMMARY:     FAIL");
        end else begin
            if (n_ok == 2 && n_srst == 1 && n_start == 10 && n_done == 10 &&
                n_err == 0 && n_key2 == 0) $display("TB-SUMMARY: ALL PASS");
            else                       $display("TB-SUMMARY:     FAIL");
        end
        $finish;
    end
endmodule
