// yx_a_credit_rx.v — 板 A：credit 回传接收（P7-b）
//
// 接收板 B 回传的 credit 包（UDP payload 24 B，magic=16'hA55A，见
// yx_b_credit_tx.v），解析出 room 与 seq，输出给发送器做 credit 记账。
// 复用厂商 UDP RX 核 eth_udp_rx_gmii（端口过滤：本板 MAC/IP + UDP 目的端口 5001，
// 与数据流 5000 区分；IP 头校验由厂商核检查，UDP 校验厂商核不查）。
//
// 观测/诊断（只计数，不影响功能）：
//   · magic_errs   ：payload 头两字节不是 A5 5A（不该发生）
//   · seq_gaps     ：seq 不连续（credit 包在网络上丢失——UDP 允许；
//                     丢失只会让 A 保守（credit 少记），不会多发）
//   · len_errs     ：payload 长度不是 24（不该发生）
//
// 输出全是 125M RX 域（gmii_rx_clk）单拍脉冲/电平，发送器在同一域消费。
module yx_a_credit_rx #(
    parameter [47:0] LOCAL_MAC  = 48'h00_0a_35_01_fe_c0,   // 板 A MAC（数据流 SRC）
    parameter [31:0] LOCAL_IP   = 32'hc0_a8_00_02,         // 板 A IP
    parameter [15:0] LOCAL_PORT = 16'd5001                 // credit 专用端口
)(
    input  wire        gmii_rx_clk,
    input  wire        reset_p,                            // 高有效（厂商核口径）
    input  wire [7:0]  gmii_rxd,
    input  wire        gmii_rxdv,

    output reg         cr_update,                          // 单拍：新 credit 到
    output reg  [15:0] cr_room,                            // B 侧 room（绝对值）
    output reg  [7:0]  cr_seq,                             // credit 包序号
    output reg  [15:0] cr_pkts,                            // 观测：有效 credit 数
    output reg  [15:0] cr_magic_errs,
    output reg  [15:0] cr_seq_gaps,
    output reg  [15:0] cr_len_errs
);
    localparam PAYLOAD_BYTES = 24;

    // ---- 厂商 UDP RX 核（无缓冲：credit 包 24B，当场消费）----
    wire        pv;
    wire [7:0]  pdat;
    wire [15:0] rx_len;
    wire        op_done;
    wire        pkt_err;
    wire        rx_rst_p = reset_p;

    eth_udp_rx_gmii u_mac (
        .reset_p        (rx_rst_p),
        .local_mac      (LOCAL_MAC),
        .local_ip       (LOCAL_IP),
        .local_port     (LOCAL_PORT),
        .clk125m_o      (),                     // 本模块跟随 gmii_rx_clk，无需引出
        .exter_mac      (),
        .exter_ip       (),
        .exter_port     (),
        .rx_data_length (rx_len),
        .data_overflow_i(1'b0),                 // credit 包 24B，无溢出路径
        .payload_valid_o(pv),
        .payload_dat_o  (pdat),
        .one_pkt_done   (op_done),
        .pkt_error      (pkt_err),
        .debug_crc_check(),
        .gmii_rx_clk    (gmii_rx_clk),
        .gmii_rxdv      (gmii_rxdv),
        .gmii_rxd       (gmii_rxd)
    );

    // ---- 24 字节收集 + magic/seq 校验 ----
    reg [4:0]  bcnt;
    reg [7:0]  b0, b1, b2, b3, b4;             // magic/magic/room/room/seq

    always @(posedge gmii_rx_clk or posedge reset_p) begin
        if (reset_p) begin
            bcnt <= 5'd0; b0 <= 8'd0; b1 <= 8'd0; b2 <= 8'd0; b3 <= 8'd0; b4 <= 8'd0;
            cr_update <= 1'b0; cr_room <= 16'd0; cr_seq <= 8'd0;
            cr_pkts <= 16'd0; cr_magic_errs <= 16'd0;
            cr_seq_gaps <= 16'd0; cr_len_errs <= 16'd0;
        end else begin
            cr_update <= 1'b0;

            if (pv) begin
                case (bcnt)
                5'd0: b0 <= pdat;
                5'd1: b1 <= pdat;
                5'd2: b2 <= pdat;
                5'd3: b3 <= pdat;
                5'd4: b4 <= pdat;
                default: ;
                endcase
                bcnt <= bcnt + 5'd1;
            end

            if (op_done) begin
                // ★ 校验用本包当拍收集的值（b0..b4 在 pv 拍已锁存）；
                //   长度直接比 rx_len，不用中间标志（NBA 当拍查旧值的坑）。
                if (rx_len == 16'd24 && b0 == 8'hA5 && b1 == 8'h5A) begin
                    cr_update <= 1'b1;
                    cr_room   <= {b2, b3};
                    cr_seq    <= b4;
                    cr_pkts   <= cr_pkts + 16'd1;
                    // seq 连续性（8 位回绕）：不连续 = 丢了一条 credit（保守）
                    if (b4 != (cr_seq + 8'd1)) cr_seq_gaps <= cr_seq_gaps + 16'd1;
                end else if (rx_len == 16'd24 && b0 == 8'hA5) begin
                    cr_magic_errs <= cr_magic_errs + 16'd1;   // 长度对但 magic 错
                end else if (rx_len != 16'd24) begin
                    cr_len_errs <= cr_len_errs + 16'd1;       // 端口对但长度不对
                end
                bcnt <= 5'd0;                                 // 下一包重新收集
            end
        end
    end

endmodule
