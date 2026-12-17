`timescale 1ns/1ps
// tb_afifo_trace.v — 逐拍打印 afifo 读侧内部状态（R7 调试用，不进仓库回归）
module tb_afifo_trace;

    reg wr_clk = 0, rd_clk = 0;
    always #10 wr_clk = ~wr_clk;
    always #4  rd_clk = ~rd_clk;

    reg wr_rst = 1, rd_rst = 1;
    reg        wr_en = 0;
    reg  [7:0] wr_data = 0;
    wire       wr_full, rd_valid, rd_empty;
    wire [15:0] wr_occ;
    reg        rd_en = 0;
    wire [7:0] rd_data;

    yx_a_afifo #(.WIDTH(8), .AW(8), .BRAM(1)) dut (
        .wr_rst(wr_rst), .wr_clk(wr_clk), .wr_en(wr_en), .wr_data(wr_data),
        .wr_full(wr_full), .wr_occ(wr_occ),
        .rd_rst(rd_rst), .rd_clk(rd_clk), .rd_en(rd_en),
        .rd_data(rd_data), .rd_valid(rd_valid), .rd_empty(rd_empty)
    );

    integer cyc = 0;
    always @(posedge rd_clk) if (!rd_rst) begin
        cyc = cyc + 1;
        if (cyc <= 24)
            $display("c%0d rptr=%0d dv=%b en=%b rd=%02h vld=%b emp=%b",
                     cyc, dut.rptr, dut.dvalid_r, rd_en, rd_data, rd_valid, rd_empty);
    end

    integer i;
    initial begin
        repeat (4) @(posedge wr_clk); wr_rst = 0;
        repeat (6) @(posedge rd_clk); rd_rst = 0;
        // 写 8 字节
        for (i = 0; i < 8; i = i + 1) begin
            @(posedge wr_clk); wr_en <= 1'b1; wr_data <= i[7:0];
            @(posedge wr_clk); wr_en <= 1'b0;
        end
        repeat (30) @(posedge rd_clk);
        $finish;
    end

    // rd_en：模式 —— 前 6 拍读，停 2 拍，再读
    integer k = 0;
    always @(posedge rd_clk) if (!rd_rst) begin
        k = k + 1;
        rd_en <= !((k > 6 && k < 9) || (k > 14 && k < 17));
    end

endmodule