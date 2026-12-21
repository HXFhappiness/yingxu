// yx_b_audio_telem.v — F5：B 板上板观测 UART 遥测（纯输出，115200 8N1）
//
// 目的：B-2 上板验证需要观察 yx_b_audio_rx 的 underrun/overrun 在真实晶振
// 漂移下是否长期单向增长。B 板 4 个 LED 已被 PHY 状态占用，因此把音视频
// 接收计数器通过 UART TX（AC201 载板 P2，与 A 板同脚）周期上报。
//
// 行格式（52 字节，约每 0.2 s 一行 @50 MHz，115200 8N1）：
//   B-AUD UN=xxxx OV=xxxx LV=xxx PK=xxxx BD=xxxx SQ=xx\r\n
// 各字段：underrun_cnt / overrun_cnt / level / pkt_cnt / bad_cnt / last_seq
//
// 说明：输入来自 B 顶层像素域/125M 域的准静态计数器，本模块在 50 MHz 域
// 内对每一位做 2FF 同步后再锁存快照，于报文开头同时采样，避免一帧内出现
// 不一致的跳变。纯观测，不参与任何数据/视频通路。
`timescale 1ns / 1ps
`default_nettype none

module yx_b_audio_telem #(
    parameter integer REPORT_CLKS = 10_000_000,   // 0.2 s @ 50 MHz
    parameter integer BAUD_DIV    = 434            // 50e6 / 115200
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire [15:0] underrun_cnt,
    input  wire [15:0] overrun_cnt,
    input  wire [8:0]  level,
    input  wire [15:0] pkt_cnt,
    input  wire [15:0] bad_cnt,
    input  wire [7:0]  last_seq,
    output reg         uart_tx
);

    localparam integer LEN = 52;

    // ---- 2FF synchronizers (counters are quasi-static diagnostics) ----
    reg [15:0] ur_s1, ur_s2, ov_s1, ov_s2;
    reg [15:0] pk_s1, pk_s2, bd_s1, bd_s2;
    reg [8:0]  lv_s1, lv_s2;
    reg [7:0]  sq_s1, sq_s2;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ur_s1 <= 16'd0; ur_s2 <= 16'd0;
            ov_s1 <= 16'd0; ov_s2 <= 16'd0;
            pk_s1 <= 16'd0; pk_s2 <= 16'd0;
            bd_s1 <= 16'd0; bd_s2 <= 16'd0;
            lv_s1 <= 9'd0;  lv_s2 <= 9'd0;
            sq_s1 <= 8'd0;  sq_s2 <= 8'd0;
        end else begin
            ur_s1 <= underrun_cnt; ur_s2 <= ur_s1;
            ov_s1 <= overrun_cnt;  ov_s2 <= ov_s1;
            pk_s1 <= pkt_cnt;      pk_s2 <= pk_s1;
            bd_s1 <= bad_cnt;      bd_s2 <= bd_s1;
            lv_s1 <= level;        lv_s2 <= lv_s1;
            sq_s1 <= last_seq;     sq_s2 <= sq_s1;
        end
    end

    // ---- snapshot at the start of each report ----
    reg [15:0] ur_l, ov_l, pk_l, bd_l;
    reg [11:0] lv_l;
    reg [7:0]  sq_l;

    function [7:0] hx;
        input [3:0] n;
        begin
            hx = (n < 4'd10) ? (8'd48 + {4'd0,n}) : (8'd65 + {4'd0,n} - 8'd10);
        end
    endfunction

    function [7:0] ch_at;
        input [5:0] p;
        begin
            case (p)
            0: ch_at = 8'h42;
            1: ch_at = 8'h2D;
            2: ch_at = 8'h41;
            3: ch_at = 8'h55;
            4: ch_at = 8'h44;
            5: ch_at = 8'h20;
            6: ch_at = 8'h55;
            7: ch_at = 8'h4E;
            8: ch_at = 8'h3D;
            9: ch_at = hx(ur_l[15:12]);
            10: ch_at = hx(ur_l[11:8]);
            11: ch_at = hx(ur_l[7:4]);
            12: ch_at = hx(ur_l[3:0]);
            13: ch_at = 8'h20;
            14: ch_at = 8'h4F;
            15: ch_at = 8'h56;
            16: ch_at = 8'h3D;
            17: ch_at = hx(ov_l[15:12]);
            18: ch_at = hx(ov_l[11:8]);
            19: ch_at = hx(ov_l[7:4]);
            20: ch_at = hx(ov_l[3:0]);
            21: ch_at = 8'h20;
            22: ch_at = 8'h4C;
            23: ch_at = 8'h56;
            24: ch_at = 8'h3D;
            25: ch_at = hx(lv_l[11:8]);
            26: ch_at = hx(lv_l[7:4]);
            27: ch_at = hx(lv_l[3:0]);
            28: ch_at = 8'h20;
            29: ch_at = 8'h50;
            30: ch_at = 8'h4B;
            31: ch_at = 8'h3D;
            32: ch_at = hx(pk_l[15:12]);
            33: ch_at = hx(pk_l[11:8]);
            34: ch_at = hx(pk_l[7:4]);
            35: ch_at = hx(pk_l[3:0]);
            36: ch_at = 8'h20;
            37: ch_at = 8'h42;
            38: ch_at = 8'h44;
            39: ch_at = 8'h3D;
            40: ch_at = hx(bd_l[15:12]);
            41: ch_at = hx(bd_l[11:8]);
            42: ch_at = hx(bd_l[7:4]);
            43: ch_at = hx(bd_l[3:0]);
            44: ch_at = 8'h20;
            45: ch_at = 8'h53;
            46: ch_at = 8'h51;
            47: ch_at = 8'h3D;
            48: ch_at = hx(sq_l[7:4]);
            49: ch_at = hx(sq_l[3:0]);
            50: ch_at = 8'h0D;
            51: ch_at = 8'h0A;
                default: ch_at = 8'h20;
            endcase
        end
    endfunction

    // ---- UART 8N1 TX + report timer ----
    reg [23:0] report_cnt;
    reg [5:0]  tx_idx;
    reg [9:0]  tx_shift;     // {stop, data[7:0], start}
    reg [8:0]  baud_cnt;
    reg [3:0]  bit_cnt;
    reg        sending;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            uart_tx    <= 1'b1;
            report_cnt <= 24'd0;
            tx_idx     <= 6'd0;
            tx_shift   <= 10'h3FF;
            baud_cnt   <= 9'd0;
            bit_cnt    <= 4'd0;
            sending    <= 1'b0;
            ur_l       <= 16'd0;
            ov_l       <= 16'd0;
            lv_l       <= 12'd0;
            pk_l       <= 16'd0;
            bd_l       <= 16'd0;
            sq_l       <= 8'd0;
        end else begin
            if (!sending) begin
                uart_tx <= 1'b1;
                if (report_cnt == REPORT_CLKS - 1) begin
                    report_cnt <= 24'd0;
                    ur_l <= ur_s2;
                    ov_l <= ov_s2;
                    lv_l <= {3'd0, lv_s2};
                    pk_l <= pk_s2;
                    bd_l <= bd_s2;
                    sq_l <= sq_s2;
                    tx_idx   <= 6'd0;
                    tx_shift <= {1'b1, ch_at(6'd0), 1'b0};
                    baud_cnt <= 9'd0;
                    bit_cnt  <= 4'd0;
                    sending  <= 1'b1;
                    uart_tx  <= 1'b0;         // start bit
                end else begin
                    report_cnt <= report_cnt + 24'd1;
                end
            end else begin
                if (baud_cnt == BAUD_DIV - 1) begin
                    baud_cnt <= 9'd0;
                    if (bit_cnt == 4'd9) begin
                        if (tx_idx == LEN - 1) begin
                            sending <= 1'b0;
                            uart_tx <= 1'b1;
                        end else begin
                            tx_idx   <= tx_idx + 6'd1;
                            tx_shift <= {1'b1, ch_at(tx_idx + 6'd1), 1'b0};
                            bit_cnt  <= 4'd0;
                            uart_tx  <= 1'b0;     // start bit of next char
                        end
                    end else begin
                        bit_cnt <= bit_cnt + 4'd1;
                        uart_tx <= tx_shift[bit_cnt + 4'd1];
                    end
                end else begin
                    baud_cnt <= baud_cnt + 9'd1;
                end
            end
        end
    end

endmodule

`default_nettype wire
