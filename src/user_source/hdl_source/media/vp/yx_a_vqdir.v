// yx_a_vqdir.v — YXVQ cartridge directory sector parser (P7-f f1)
//
// Holds one 512-byte directory sector in a small RAM. The producer (player)
// writes bytes via wr_en/wr_addr/wr_data; parsing starts on the 512th write
// (or on an explicit parse pulse) and validates:
//   +0  "YXVQ"  +4 ver=1  +5 n_entries (0..15)  +6 ent=32
// ready stays high until the next parse. A bad magic/version/ent never hangs
// the caller: ready still rises and err_code tells what was wrong.
//
// The read port is combinational (512x8 distributed RAM) so the player and the
// menu can fetch entry fields by address without an extra FSM.
`timescale 1ns / 1ps
`default_nettype none

module yx_a_vqdir (
    input  wire        clk,
    input  wire        rst,

    // producer write port
    input  wire        wr_en,
    input  wire [8:0]  wr_addr,
    input  wire [7:0]  wr_data,
    input  wire        parse,          // optional explicit parse pulse

    // entry/header read port (combinational)
    input  wire [8:0]  rd_addr,
    output wire [7:0]  rd_data,

    // parsed status
    output reg         ready,
    output reg         magic_ok,
    output reg  [7:0]  ver,
    output reg  [3:0]  n_entries,
    output reg  [7:0]  ent_size,
    output reg  [1:0]  err_code       // 0 ok, 1 magic, 2 ver/ent, 3 count
);

    reg [7:0] mem [0:511];

    assign rd_data = mem[rd_addr];

    // One-cycle delayed parse after the last byte lands.
    reg auto_parse;

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            ready     <= 1'b0;
            magic_ok  <= 1'b0;
            ver       <= 8'd0;
            n_entries <= 4'd0;
            ent_size  <= 8'd0;
            err_code  <= 2'd0;
            auto_parse <= 1'b0;
        end
        else begin
            if (wr_en)
                mem[wr_addr] <= wr_data;

            // 512th write -> parse one cycle later, after the RAM update.
            auto_parse <= wr_en && (wr_addr == 9'd511);

            if (auto_parse | parse) begin
                ready <= 1'b1;
                if ({mem[0], mem[1], mem[2], mem[3]} != 32'h59585651) begin
                    magic_ok <= 1'b0;
                    err_code <= 2'd1;
                    ver      <= mem[4];
                    n_entries<= 4'd0;
                    ent_size <= mem[6];
                end
                else begin
                    ver      <= mem[4];
                    ent_size <= mem[6];
                    magic_ok <= 1'b1;
                    if ((mem[4] != 8'd1) || (mem[6] != 8'd32)) begin
                        err_code  <= 2'd2;
                        n_entries <= 4'd0;
                    end
                    else if (mem[5] > 8'd15) begin
                        err_code  <= 2'd3;
                        n_entries <= 4'd0;
                    end
                    else begin
                        err_code  <= 2'd0;
                        n_entries <= mem[5][3:0];
                    end
                end
            end
        end
    end

endmodule

`default_nettype wire