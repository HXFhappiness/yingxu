// yx_b_ctrl_rx.v — B 板：暂停/恢复控制包接收（P7-g2b，UDP 5002）
//
// 独立例化一个厂商 eth_udp_rx_gmii（视频 5000 的那个实例完全不动），只解析
// 端口 5002 的 24 B 载荷：
//
//   [0..3] magic "YXPC"  [4] ver=1  [5] type  [6] seq  [7] rsvd  [8..23] 0
//   type: 1=PAUSE 2=RESUME 3=HEARTBEAT
//
// 输出 pause_lvl：收到合法 PAUSE 置 1，收到合法 RESUME 清 0（电平，便于跨域
// 2FF）。HEARTBEAT 只计数，不改变电平。
//
// ★ 不占用视频字节 FIFO、不占 VQ 缓冲：本模块只读 GMII 总线，自身零 BRAM
//   （厂商核的 eth_data_buf 是寄存器数组，本板未用其缓存路径）。
// ★ 视频 RX 核与本源核都按各自 local_port 过滤：非本端口的包在 RX_UDP_HEADER
//   阶段就回 IDLE，不产生 one_pkt_done / pkt_error（已核对厂商 FSM），
//   因此控制包不会污染视频通路的 pkt_ok/pkt_drop 计数。
module yx_b_ctrl_rx #(
    parameter [15:0] LOCAL_PORT = 16'd5002,
    parameter [15:0] PAY_LEN    = 16'd24
)(
    input  wire        rst_n,           // 低有效（与 yx_b_eth_rx 一致）
    input  wire        gmii_rx_clk,     // 125M GMII RX 时钟（厂商核内部 BUFG）
    input  wire [7:0]  gmii_rxd,
    input  wire        gmii_rxdv,
    // 静态身份（与视频通路同一个 local_mac/ip；厂商核在 IDLE 拍锁存）
    input  wire [47:0] local_mac,
    input  wire [31:0] local_ip,

    // ---- 输出（控制核 125M 域电平）----
    output reg         pause_lvl,       // 1 = 处于 PAUSE，0 = RESUME/未暂停
    output wire        pause_pulse,     // 每个合法 PAUSE 包一个 8 拍宽脉冲（跨域用）
    output reg  [15:0] pause_cnt,
    output reg  [15:0] resume_cnt,
    output reg  [15:0] hb_cnt,
    output reg  [15:0] bad_cnt,         // 校验失败/长度不符/CRC 错
    output reg  [7:0]  last_seq,
    output wire        rx_clk125        // 厂商 BUFG 输出（观测）
);
    wire        clk125;
    wire        pv;
    wire [7:0]  pdat;
    wire [15:0] rx_len;
    wire        op_done;
    wire        pkt_err;
    wire [31:0] crc_dbg;
    wire        rst_p = ~rst_n;

    eth_udp_rx_gmii u_mac (
        .reset_p            (rst_p),
        .local_mac          (local_mac),
        .local_ip           (local_ip),
        .local_port         (LOCAL_PORT),
        .clk125m_o          (clk125),
        .exter_mac          (),
        .exter_ip           (),
        .exter_port         (),
        .rx_data_length     (rx_len),
        .data_overflow_i    (1'b0),
        .payload_valid_o    (pv),
        .payload_dat_o      (pdat),
        .one_pkt_done       (op_done),
        .pkt_error          (pkt_err),
        .debug_crc_check    (crc_dbg),
        .gmii_rx_clk        (gmii_rx_clk),
        .gmii_rxdv          (gmii_rxdv),
        .gmii_rxd           (gmii_rxd)
    );
    assign rx_clk125 = clk125;

    // ---- 载荷前 7 字节捕获（每包从 pv 上升沿重新计数）----
    reg [3:0] pp_cnt;
    assign pause_pulse = (pp_cnt != 4'd0);

    reg [4:0] bidx;
    reg       pv_d;
    reg [7:0] b0, b1, b2, b3, b4, b5, b6;

    always @(posedge clk125 or posedge rst_p) begin
        if (rst_p) begin
            bidx <= 5'd0; pv_d <= 1'b0;
            b0 <= 8'd0; b1 <= 8'd0; b2 <= 8'd0; b3 <= 8'd0;
            b4 <= 8'd0; b5 <= 8'd0; b6 <= 8'd0;
            pause_lvl  <= 1'b0;
            pp_cnt     <= 4'd0;
            pause_cnt  <= 16'd0;
            resume_cnt <= 16'd0;
            hb_cnt     <= 16'd0;
            bad_cnt    <= 16'd0;
            last_seq   <= 8'd0;
        end else begin
            pv_d <= pv;
            if (pp_cnt != 4'd0) pp_cnt <= pp_cnt - 4'd1;
            if (pv && !pv_d) begin
                bidx <= 5'd1;
                b0   <= pdat;
            end else if (pv) begin
                bidx <= bidx + 5'd1;
                case (bidx)
                    5'd1: b1 <= pdat;
                    5'd2: b2 <= pdat;
                    5'd3: b3 <= pdat;
                    5'd4: b4 <= pdat;
                    5'd5: b5 <= pdat;
                    5'd6: b6 <= pdat;
                    default: ;
                endcase
            end

            // ---- 整包判定（厂商核已完成 MAC/IP/UDP 端口过滤与 CRC 校验）----
            if (op_done) begin
                if (!pkt_err && (rx_len == PAY_LEN) &&
                    (b0 == 8'h59) && (b1 == 8'h58) && (b2 == 8'h50) && (b3 == 8'h43) &&
                    (b4 == 8'h01)) begin
                    last_seq <= b6;
                    case (b5)
                        8'd1: begin pause_lvl  <= 1'b1; pp_cnt <= 4'd8;
                                     pause_cnt <= pause_cnt + 16'd1; end
                        8'd2: begin pause_lvl  <= 1'b0; resume_cnt <= resume_cnt + 16'd1; end
                        8'd3: hb_cnt <= hb_cnt + 16'd1;
                        default: bad_cnt <= bad_cnt + 16'd1;   // 未知 type
                    endcase
                end else
                    bad_cnt <= bad_cnt + 16'd1;
            end
        end
    end
endmodule
