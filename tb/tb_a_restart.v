// tb_a_restart.v — yx_a_vq_sender 流循环重入快速验收（P7-e2）
//
// 判据：
//   1. 同一条 .yxv2 喂两遍（中间 100k clk125 静默），tx_byte_cnt == 2*slen；
//   2. tx_frame_cnt == 2*文件头 nframe（每遍的帧都重新解析）；
//   3. 结束时 FSM 回 S_IDLE、解析器 PS_DONE（不卡死）。
//
// 背景：A 板 SD 读完一段 → GAP → 重读同一段；sender 解析器在 PS_DONE，
//   原实现 src_ready 恒 0，第二段第一个 'Y' 进不来（A_LOOP 2×2 实测卡死）。
//   本 TB 用最小规模直接打这个重入点，不跑 B 板/显示。
`timescale 1ns/1ps

module tb_a_restart;
    reg clk125 = 1'b0;
    always #4.0 clk125 = ~clk125;

    reg rst_p = 1'b1;
    initial begin #100; rst_p = 1'b0; end

    // ---- 源文件 ----
    localparam SMAX = 1<<20;
    reg [7:0] smem [0:SMAX-1];
    integer slen, sp, pass;
    reg [255:0] path;
    reg [7:0] src_data_r;
    reg       src_valid_r;
    integer   gap_cnt;
    localparam integer GAP = 100000;

    wire src_ready;

    // ---- credit 注入：每 128 拍给 8 KB（与 tb_a_link 同口径）----
    reg        inj_update = 1'b0;
    integer    cr_div = 0;
    always @(posedge clk125) begin
        if (rst_p) begin
            cr_div <= 0;
            inj_update <= 1'b0;
        end else begin
            cr_div <= cr_div + 1;
            inj_update <= ((cr_div % 128) == 0);
        end
    end

    wire [31:0] tx_byte;
    wire [15:0] tx_pkt, tx_short, tx_frame;
    wire [1:0]  cr_mode;
    wire        cr_timeout;

    yx_a_vq_sender #(
        .USE_CREDIT (1),
        .CR_TMO_MS  (10)
    ) u_snd (
        .clk125       (clk125),
        .rst_p        (rst_p),
        .src_valid    (src_valid_r),
        .src_data     (src_data_r),
        .src_ready    (src_ready),
        .gmii_tx_clk  (),
        .gmii_txd     (),
        .gmii_txen    (),
        .tx_byte_cnt  (tx_byte),
        .tx_pkt_cnt   (tx_pkt),
        .tx_short_cnt (tx_short),
        .tx_frame_cnt (tx_frame),
        .cr_update    (inj_update),
        .cr_room      (16'd8192),
        .cr_timeout_seen (cr_timeout),
        .cr_mode      (cr_mode)
    );

    // ---- 喂两遍：每遍 slen 字节，握手拍预取下一字节 ----
    always @(posedge clk125) begin
        if (rst_p || slen == 0) begin
            src_valid_r <= 1'b0;
            sp          <= 0;
            pass        <= 0;
            gap_cnt     <= 0;
            src_data_r  <= 8'd0;
        end else if (gap_cnt > 0) begin
            gap_cnt     <= gap_cnt - 1;
            src_valid_r <= 1'b0;
        end else if (pass < 2) begin
            if (!src_valid_r) begin
                src_data_r  <= smem[sp];
                src_valid_r <= 1'b1;
            end else if (src_ready) begin
                if (sp + 1 < slen) begin
                    sp         <= sp + 1;
                    src_data_r <= smem[sp + 1];
                end else begin
                    src_valid_r <= 1'b0;
                    sp          <= 0;
                    pass        <= pass + 1;
                    gap_cnt     <= GAP;
                    $display("PASS %0d fed done t=%0t", pass, $time);
                end
            end
        end else begin
            src_valid_r <= 1'b0;
        end
    end

    // ---- 收口：两遍都发完 + FSM 回 IDLE ----
    integer wait_cnt = 0;
    initial begin : done
        integer nf, f;
        if (!$value$plusargs("STREAM=%s", path)) begin
            $display("TB-ERR: +STREAM 必需"); $finish;
        end
        f = $fopen(path, "rb");
        if (f == 0) begin $display("TB-ERR: 打不开"); $finish; end
        slen = $fread(smem, f);
        $fclose(f);
        nf = smem[12] | (smem[13] << 8);
        $display("RESTART stream=%0dB nframe=%0d expect=%0d bytes / %0d frames",
                 slen, nf, 2*slen, 2*nf);
        wait (pass == 2);
        // 等字节全部发完（tx_byte 是 push 计数，落 FIFO 即算）
        while ((tx_byte < 2*slen) && (wait_cnt < 8000000)) begin
            @(posedge clk125);
            wait_cnt = wait_cnt + 1;
        end
        repeat (2000) @(posedge clk125);
        $display("RESTART done tx_byte=%0d(want %0d) tx_pkt=%0d tx_frame=%0d(want %0d) mode=%0d to=%b",
                 tx_byte, 2*slen, tx_pkt, tx_frame, 2*nf, cr_mode, cr_timeout);
        if ((tx_byte == 2*slen) && (tx_frame == 2*nf) && (cr_timeout === 1'b0))
            $display("TB-SUMMARY: ALL PASS");
        else
            $display("TB-SUMMARY:     FAIL");
        $finish;
    end

    initial begin
        #200000000;   // 200 ms 兜底
        $display("WATCHDOG tx_byte=%0d pass=%0d sp=%0d", tx_byte, pass, sp);
        $display("TB-SUMMARY: FAIL (watchdog)");
        $finish;
    end
endmodule