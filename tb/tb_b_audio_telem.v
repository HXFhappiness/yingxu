`timescale 1ns / 1ps
// =============================================================================
// tb_b_audio_telem.v — F5 单元测试：B 板音频计数 UART 遥测
//   判据：复位后空闲高；两行报文（52 B/行）逐字节与期望 ASCII 一致，包含
//         underrun/overrun/level/pkt/bad/last_seq 六字段；每字节 stop 位为高。
// =============================================================================
module tb_b_audio_telem;

    localparam integer REPORT_CLKS = 1000; // 20 us @50M (short for sim)
    localparam integer BAUD_DIV    = 4;    // 4 clk = 80 ns/bit
    localparam integer BIT_NS      = 80;

    reg clk = 1'b0;
    always #10 clk = ~clk;                 // 50 MHz

    reg rst_n = 1'b0;
    reg [15:0] ur = 16'h0001, ov = 16'h0002;
    reg [15:0] pk = 16'h0004, bd = 16'h0005;
    reg [8:0]  lv = 9'h003;
    reg [7:0]  sq = 8'h06;
    wire       uart_tx;

    yx_b_audio_telem #(
        .REPORT_CLKS (REPORT_CLKS),
        .BAUD_DIV    (BAUD_DIV)
    ) dut (
        .clk          (clk),
        .rst_n        (rst_n),
        .underrun_cnt (ur),
        .overrun_cnt  (ov),
        .level        (lv),
        .pkt_cnt      (pk),
        .bad_cnt      (bd),
        .last_seq     (sq),
        .uart_tx      (uart_tx)
    );

    reg [7:0] exp1 [0:51];
    reg [7:0] exp2 [0:51];
    initial begin
        exp1[0] = 8'h42;
        exp1[1] = 8'h2D;
        exp1[2] = 8'h41;
        exp1[3] = 8'h55;
        exp1[4] = 8'h44;
        exp1[5] = 8'h20;
        exp1[6] = 8'h55;
        exp1[7] = 8'h4E;
        exp1[8] = 8'h3D;
        exp1[9] = 8'h30;
        exp1[10] = 8'h30;
        exp1[11] = 8'h30;
        exp1[12] = 8'h31;
        exp1[13] = 8'h20;
        exp1[14] = 8'h4F;
        exp1[15] = 8'h56;
        exp1[16] = 8'h3D;
        exp1[17] = 8'h30;
        exp1[18] = 8'h30;
        exp1[19] = 8'h30;
        exp1[20] = 8'h32;
        exp1[21] = 8'h20;
        exp1[22] = 8'h4C;
        exp1[23] = 8'h56;
        exp1[24] = 8'h3D;
        exp1[25] = 8'h30;
        exp1[26] = 8'h30;
        exp1[27] = 8'h33;
        exp1[28] = 8'h20;
        exp1[29] = 8'h50;
        exp1[30] = 8'h4B;
        exp1[31] = 8'h3D;
        exp1[32] = 8'h30;
        exp1[33] = 8'h30;
        exp1[34] = 8'h30;
        exp1[35] = 8'h34;
        exp1[36] = 8'h20;
        exp1[37] = 8'h42;
        exp1[38] = 8'h44;
        exp1[39] = 8'h3D;
        exp1[40] = 8'h30;
        exp1[41] = 8'h30;
        exp1[42] = 8'h30;
        exp1[43] = 8'h35;
        exp1[44] = 8'h20;
        exp1[45] = 8'h53;
        exp1[46] = 8'h51;
        exp1[47] = 8'h3D;
        exp1[48] = 8'h30;
        exp1[49] = 8'h36;
        exp1[50] = 8'h0D;
        exp1[51] = 8'h0A;
        exp2[0] = 8'h42;
        exp2[1] = 8'h2D;
        exp2[2] = 8'h41;
        exp2[3] = 8'h55;
        exp2[4] = 8'h44;
        exp2[5] = 8'h20;
        exp2[6] = 8'h55;
        exp2[7] = 8'h4E;
        exp2[8] = 8'h3D;
        exp2[9] = 8'h30;
        exp2[10] = 8'h30;
        exp2[11] = 8'h41;
        exp2[12] = 8'h42;
        exp2[13] = 8'h20;
        exp2[14] = 8'h4F;
        exp2[15] = 8'h56;
        exp2[16] = 8'h3D;
        exp2[17] = 8'h43;
        exp2[18] = 8'h44;
        exp2[19] = 8'h45;
        exp2[20] = 8'h46;
        exp2[21] = 8'h20;
        exp2[22] = 8'h4C;
        exp2[23] = 8'h56;
        exp2[24] = 8'h3D;
        exp2[25] = 8'h31;
        exp2[26] = 8'h46;
        exp2[27] = 8'h46;
        exp2[28] = 8'h20;
        exp2[29] = 8'h50;
        exp2[30] = 8'h4B;
        exp2[31] = 8'h3D;
        exp2[32] = 8'h31;
        exp2[33] = 8'h32;
        exp2[34] = 8'h33;
        exp2[35] = 8'h34;
        exp2[36] = 8'h20;
        exp2[37] = 8'h42;
        exp2[38] = 8'h44;
        exp2[39] = 8'h3D;
        exp2[40] = 8'h35;
        exp2[41] = 8'h36;
        exp2[42] = 8'h37;
        exp2[43] = 8'h38;
        exp2[44] = 8'h20;
        exp2[45] = 8'h53;
        exp2[46] = 8'h51;
        exp2[47] = 8'h3D;
        exp2[48] = 8'h39;
        exp2[49] = 8'h41;
        exp2[50] = 8'h0D;
        exp2[51] = 8'h0A;
    end

    integer checks = 0, errs = 0;
    reg [7:0] got;

    task recv_byte;
        output [7:0] b;
        integer k;
        begin
            @(negedge uart_tx);
            #(BIT_NS + BIT_NS/2);
            for (k = 0; k < 8; k = k + 1) begin
                b[k] = uart_tx;
                if (k != 7) #(BIT_NS);
            end
            #(BIT_NS);
            if (uart_tx !== 1'b1) begin
                errs = errs + 1;
                $display("  STOP-LOW at byte time=%0t", $time);
            end
        end
    endtask

    task check_line;
        input integer which;
        integer i;
        begin
            for (i = 0; i < 52; i = i + 1) begin
                recv_byte(got);
                checks = checks + 1;
                if (which == 1) begin
                    if (got !== exp1[i]) begin
                        errs = errs + 1;
                        if (errs < 12)
                            $display("  L1-MISMATCH i=%0d got=%02h exp=%02h", i, got, exp1[i]);
                    end
                end else begin
                    if (got !== exp2[i]) begin
                        errs = errs + 1;
                        if (errs < 12)
                            $display("  L2-MISMATCH i=%0d got=%02h exp=%02h", i, got, exp2[i]);
                    end
                end
            end
        end
    endtask

    initial begin
        $display("=== tb_b_audio_telem: F5 B-audio UART telemetry ===");
        rst_n = 1'b0;
        repeat (5) @(posedge clk);
        if (uart_tx !== 1'b1) begin
            errs = errs + 1;
            $display("  RESET-IDLE-FAIL uart_tx=%b", uart_tx);
        end
        rst_n = 1'b1;

        check_line(1);

        // change all six fields for the second report line
        ur <= 16'h00AB; ov <= 16'hCDEF; lv <= 9'h1FF;
        pk <= 16'h1234; bd <= 16'h5678; sq <= 8'h9A;
        check_line(2);

        $display("GATE-BTELEM checks=%0d errs=%0d(want 0:%s)",
                 checks, errs, (errs == 0) ? "OK" : "BAD");
        $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
        $finish;
    end

    initial begin
        #200_000;
        $display("WATCHDOG checks=%0d errs=%0d", checks, errs);
        $display("=== TB-SUMMARY: FAIL (watchdog) ===");
        $finish;
    end
endmodule
