`timescale 1ns/1ps
// ODDR_0 行为模型（仿真 shim，tb/bshims/）
//
// 厂商原语 EG_LOGIC_ODDR 的仿真替身：与 al_ip/ODDR_0/ODDR_0.v 端口一一对应
// （q/clk/d1/d0/rst），语义按 Anlogic EG_LOGIC_ODDR 的 ASYNCRST="ENABLE"：
//   · rst 高 → q 异步清 0
//   · 上升沿采 d0，下降沿采 d1（DDR 输出）
// 用途：P7-c 板级 TX 通路（gmii_to_rgmii 内 3 只 ODDR：txd / txen / tx_clk）。
// 仿真里该通路只做"能例化、能跑、不产生 X"，GMII↔RGMII 的字节级正确性由
// TD 的 IO 约束与既有 gmii_to_rgmii 逻辑保证（P5 已在 RX 侧验证过同一 IP）。
module ODDR_0 (q, clk, d1, d0, rst);
    output reg q;
    input      clk;
    input      d1;
    input      d0;
    input      rst;

    always @(posedge clk or posedge rst)
        if (rst) q <= 1'b0;
        else     q <= d0;

    always @(negedge clk or posedge rst)
        if (rst) q <= 1'b0;
        else     q <= d1;
endmodule
