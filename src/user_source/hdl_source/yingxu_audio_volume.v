// yingxu_audio_volume.v — 运行时可调音量（A 板音频出口，73.33 MHz 像素域）
//
// 位置：design_top_wrapper 的音源选择（I2S / PSG+WAV 混音）之后，ACR、本地 HDMI
//       与 VQ 音频发送共用这一份输出。
// 档位：sel 为逻辑档位（顶层由 DIP 开关取反得到，ON=1）
//       2'b00   0 dB  直通，输出与接入前逐位相同（两个开关都 OFF 时的默认档）
//       2'b01  -6 dB  算术右移 1 位
//       2'b10 -12 dB  算术右移 2 位
//       2'b11  静音    输出全 0（valid 不经过本模块，48 kHz 节拍不变）
// 说明：sel 来自机械开关，异步于像素时钟，模块内做 2 拍同步，复位默认 0 dB。
`timescale 1ns / 1ps
`default_nettype none

module yingxu_audio_volume (
    input  wire        clk,
    input  wire        rst,
    input  wire [1:0]  sel,
    input  wire [23:0] in_l,
    input  wire [23:0] in_r,
    output wire [23:0] out_l,
    output wire [23:0] out_r
);

    // 2-FF 同步
    reg [1:0] sel_s1;
    reg [1:0] sel_s2;
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            sel_s1 <= 2'b00;
            sel_s2 <= 2'b00;
        end
        else begin
            sel_s1 <= sel;
            sel_s2 <= sel_s1;
        end
    end

    // 二进制补码算术右移（符号扩展）
    function [23:0] apply_vol;
        input [23:0] x;
        input [1:0]  s;
        begin
            case (s)
                2'b00:   apply_vol = x;
                2'b01:   apply_vol = {x[23], x[23:1]};
                2'b10:   apply_vol = {{2{x[23]}}, x[23:2]};
                default: apply_vol = 24'h000000;
            endcase
        end
    endfunction

    assign out_l = apply_vol(in_l, sel_s2);
    assign out_r = apply_vol(in_r, sel_s2);

endmodule

`default_nettype wire
