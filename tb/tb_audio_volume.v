`timescale 1ns / 1ps
// =============================================================================
// tb_audio_volume.v — F1 单元测试：yingxu_audio_volume 四档音量 + 2FF 同步
//
// 判据：
//   1) 复位后默认 0 dB（sel 同步器复位值），输出与输入逐位相同；
//   2) sel 是跨时钟域输入，2 拍同步：第 1 拍后输出仍为旧档，第 2 拍后才切档；
//   3) 01/-6 dB、10/-12 dB 为二进制补码算术右移（含负值/最小值/负 1）；
//   4) 11/静音输出全 0；
//   5) 左/右声道独立，无串扰。
// =============================================================================
module tb_audio_volume;

    reg clk = 1'b0;
    always #6.818 clk = ~clk;             // 73.33 MHz 像素域

    reg        rst   = 1'b1;
    reg [1:0]  sel   = 2'b00;
    reg [23:0] in_l  = 24'd0;
    reg [23:0] in_r  = 24'd0;
    wire [23:0] out_l;
    wire [23:0] out_r;

    yingxu_audio_volume dut (
        .clk   (clk),
        .rst   (rst),
        .sel   (sel),
        .in_l  (in_l),
        .in_r  (in_r),
        .out_l (out_l),
        .out_r (out_r)
    );

    integer errs   = 0;
    integer checks = 0;
    reg [1:0] cur_sel = 2'b00;

    // 期望值用 $signed >>>（与 DUT 的手工符号扩展写法相互独立）
    function [23:0] expv;
        input [23:0] x;
        input [1:0]  s;
        reg signed [23:0] sx;
        begin
            sx = x;
            case (s)
                2'b00:   expv = x;
                2'b01:   expv = sx >>> 1;
                2'b10:   expv = sx >>> 2;
                default: expv = 24'd0;
            endcase
        end
    endfunction

    task expect_pair;
        begin
            checks = checks + 1;
            if ((out_l !== expv(in_l, cur_sel)) ||
                (out_r !== expv(in_r, cur_sel))) begin
                errs = errs + 1;
                $display("FAIL t=%0t sel=%b in_l=%h in_r=%h out_l=%h out_r=%h exp_l=%h exp_r=%h",
                         $time, cur_sel, in_l, in_r, out_l, out_r,
                         expv(in_l, cur_sel), expv(in_r, cur_sel));
            end
        end
    endtask

    task set_sel;
        input [1:0] s;
        begin
            @(negedge clk);
            sel = s;
            @(posedge clk); #1;          // 第 1 拍：sel_s1 更新，sel_s2 仍为旧值
            @(posedge clk); #1;          // 第 2 拍：sel_s2 更新
            cur_sel = s;
        end
    endtask

    reg [23:0] vals [0:9];
    integer i;
    reg [23:0] old_l, old_r;

    initial begin
        vals[0] = 24'h000000;
        vals[1] = 24'h123456;
        vals[2] = 24'h7FFFFF;
        vals[3] = 24'h800000;
        vals[4] = 24'h800001;
        vals[5] = 24'hFFFFFF;
        vals[6] = 24'hFFFFFE;
        vals[7] = 24'h400000;
        vals[8] = 24'hC00000;
        vals[9] = 24'hA5A5A5;

        // ---- 1) 复位期间：即使 sel=11，输出仍是直通（0 dB 默认）----
        rst   = 1'b1;
        sel   = 2'b11;
        in_l  = 24'h123456;
        in_r  = 24'hA5A5A5;
        cur_sel = 2'b00;
        repeat (2) @(posedge clk);
        #1;
        expect_pair();                   // 1

        // ---- 2) 释放复位：第 1 拍仍直通，第 2 拍后进入静音 ----
        @(negedge clk);
        rst = 1'b0;
        old_l = out_l;
        old_r = out_r;
        @(posedge clk); #1;
        checks = checks + 1;
        if ((out_l !== old_l) || (out_r !== old_r)) begin
            errs = errs + 1;
            $display("FAIL sync stage1 changed output too early at t=%0t", $time);
        end
        @(posedge clk); #1;
        cur_sel = 2'b11;
        expect_pair();                   // 2

        // ---- 3) 四档逐向量 ----
        // 0 dB
        set_sel(2'b00);
        for (i = 0; i < 10; i = i + 1) begin
            @(negedge clk);
            in_l = vals[i];
            in_r = ~vals[i] ^ 24'h5A5A5A;
            #1;
            expect_pair();
        end
        // -6 dB
        set_sel(2'b01);
        for (i = 0; i < 10; i = i + 1) begin
            @(negedge clk);
            in_l = vals[i];
            in_r = ~vals[i] ^ 24'h5A5A5A;
            #1;
            expect_pair();
        end
        // -12 dB
        set_sel(2'b10);
        for (i = 0; i < 10; i = i + 1) begin
            @(negedge clk);
            in_l = vals[i];
            in_r = ~vals[i] ^ 24'h5A5A5A;
            #1;
            expect_pair();
        end
        // 静音
        set_sel(2'b11);
        for (i = 0; i < 10; i = i + 1) begin
            @(negedge clk);
            in_l = vals[i];
            in_r = ~vals[i] ^ 24'h5A5A5A;
            #1;
            expect_pair();
        end

        // ---- 4) 关键点位手工判据（防止 >>> 与 DUT 同错）----
        set_sel(2'b01);
        @(negedge clk);
        in_l = 24'h800000; in_r = 24'hFFFFFF; #1;
        checks = checks + 1;
        if (out_l !== 24'hC00000 || out_r !== 24'hFFFFFF) begin
            errs = errs + 1;
            $display("FAIL literal >>1: out_l=%h out_r=%h", out_l, out_r);
        end
        set_sel(2'b10);
        @(negedge clk);
        in_l = 24'h800000; in_r = 24'h123456; #1;
        checks = checks + 1;
        if (out_l !== 24'hE00000 || out_r !== 24'h048D15) begin
            errs = errs + 1;
            $display("FAIL literal >>2: out_l=%h out_r=%h", out_l, out_r);
        end

        // ---- 5) 左右声道独立：只改右声道，左输出不变 ----
        set_sel(2'b00);
        @(negedge clk);
        in_l = 24'h010203; in_r = 24'h000000; #1;
        old_l = out_l;
        @(negedge clk);
        in_r = 24'hFEFDFC; #1;
        checks = checks + 1;
        if (out_l !== old_l || out_l !== 24'h010203 || out_r !== 24'hFEFDFC) begin
            errs = errs + 1;
            $display("FAIL channel independence: out_l=%h out_r=%h", out_l, out_r);
        end

        $display("GATE-VOL checks=%0d errs=%0d", checks, errs);
        if (errs == 0)
            $display("TB-SUMMARY: ALL PASS");
        else
            $display("TB-SUMMARY: FAIL errs=%0d", errs);
        $finish;
    end

endmodule
