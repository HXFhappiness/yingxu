// yx_b_pause_hold.v — B 板：暂停保持电平（clk100 域，P7-g2b）
//
// 输入是控制通道解出的 pause 电平（125M RX 域，PAUSE 置 1 / RESUME 清 0）。
// 输出 pause_hold 给 yx_b_hdr_parse：1 = 用户暂停中，字节到达看门狗冻结。
//
// 规则（三条，缺一不可）：
//   1) PAUSE 上升沿（2FF 后）→ hold=1；
//   2) 电平回 0（RESUME 到达）→ hold=0；
//   3) **任一视频数据字节到达 → hold=0**。
//      RESUME 丢失时靠数据自动恢复；重发的 PAUSE 不产生新的上升沿，
//      因此数据恢复后不会被重发重新武装。
module yx_b_pause_hold #(
    // 暂停后仍会从 B 的字节 FIFO 里流出的"旧数据"上限（FIFO 16KB + 一片 1472B）。
    // 超过这个量说明暂停已结束（RESUME 丢失时的自动恢复）。
    parameter integer DATA_GUARD = 20_480
)(
    input  wire clk,            // clk100
    input  wire rst_n,          // 低有效
    input  wire pause_lvl,      // 125M 域电平（异步）
    input  wire pause_pulse,    // 125M 域：每个 PAUSE 包 8 拍宽脉冲
    input  wire data_valid,     // clk100：视频字节到达（stream_valid）
    output wire pause_hold
);
    // 电平跨域：单 bit，变化远慢于时钟，两级同步足够
    reg [1:0] lvl_ff;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) lvl_ff <= 2'b00;
        else        lvl_ff <= {lvl_ff[0], pause_lvl};
    wire lvl_s = lvl_ff[1];

    // pause_pulse 8 拍宽 → 两级同步不会漏采
    reg [1:0] pp_ff;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) pp_ff <= 2'b00;
        else        pp_ff <= {pp_ff[0], pause_pulse};
    wire pp_s = pp_ff[1];

    // ★ 为什么不是"任一数据字节就清"：B 的字节 FIFO 有 16 KB，PAUSE 到达时
    //   里面还压着暂停前发出的数据，这些字节会在 PAUSE 之后陆续流出来。
    //   若按字节清 hold，暂停期间 hold 又变成 0，看门狗照旧触发（实测）。
    //   正确判据：PAUSE 之后累计流出 > DATA_GUARD（16 KB + 一片）才认定
    //   "暂停已结束"（对应 RESUME 丢失的恢复路径）。
    reg [15:0] dcount;
    reg hold_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hold_r <= 1'b0;
            dcount <= 16'd0;
        end else begin
            if (pp_s) dcount <= 16'd0;
            else if (data_valid && (dcount != 16'hffff)) dcount <= dcount + 16'd1;

            if (!lvl_s)                          hold_r <= 1'b0;   // RESUME
            else if (pp_s)                       hold_r <= 1'b1;   // PAUSE（含重发）
            else if (dcount > DATA_GUARD[15:0])  hold_r <= 1'b0;   // RESUME 丢失恢复
            else if (!data_valid)                hold_r <= hold_r;
        end
    end

    assign pause_hold = hold_r;
endmodule
