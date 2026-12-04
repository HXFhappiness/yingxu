// yx_a_vqdir.v — YXVQ cartridge directory sector parser (P7-f f1, P7-g1 BRAM)
//
// Holds one 512-byte directory sector in a single 9K block RAM. The producer
// (player) writes bytes via wr_en/wr_addr/wr_data; after the 512th write the
// parser reads the 7-byte header back out of the BRAM, one byte per cycle, and
// validates magic/version/entry size/n_entries.
//
// P7-g1: the storage is an explicit EG_LOGIC_BRAM (IMPLEMENT="9K") instead of
// the former 512x8 distributed-RAM array. TD maps inferred small RAMs to
// distributed RAM in this flow (see yx_a_afifo.v), so the primitive is
// instantiated directly. One block is enough for 512x8.
//
// Read port: synchronous, 1-cycle latency. rd_en/rd_addr are muxed with the
// parser's internal header scan. ready is cleared when a new capture starts
// (wr_addr==0) and rises after the header scan; a bad header never hangs the
// caller: ready still rises and err_code tells what was wrong.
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

    // entry/header read port (synchronous, 1-cycle latency)
    input  wire        rd_en,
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

    // ---------------- 512x8 block RAM (explicit 9K primitive) ----------------
    wire [7:0] bram_dout;

    EG_LOGIC_BRAM #(
        .DATA_WIDTH_A (8),
        .DATA_WIDTH_B (8),
        .ADDR_WIDTH_A (9),
        .ADDR_WIDTH_B (9),
        .BYTE_ENABLE  (0),
        .MODE         ("DP"),          // port A write, port B read
        .REGMODE_A    ("NOREG"),
        .REGMODE_B    ("NOREG"),       // synchronous read: address -> next cycle data
        .WRITEMODE_A  ("NORMAL"),
        .WRITEMODE_B  ("NORMAL"),
        .RESETMODE    ("ASYNC"),
        .INIT_FILE    ("NONE"),
        .FILL_ALL     ("NONE"),
        .IMPLEMENT    ("9K")
    ) u_mem (
        .dia   (wr_data),
        .addra (wr_addr),
        .cea   (1'b1),
        .ocea  (1'b1),
        .clka  (clk),
        .wea   (wr_en),
        .rsta  (1'b0),
        .bea   (1'b1),
        .dib   (8'd0),
        .addrb (bram_raddr),
        .ceb   (bram_ren),
        .oceb  (1'b1),
        .clkb  (clk),
        .web   (1'b0),
        .rstb  (1'b0),
        .beb   (1'b1),
        .doa   (),
        .dob   (bram_dout)
    );

    assign rd_data = bram_dout;

    // ---------------- header parse FSM ----------------
    // After the last write, scan addresses 0..6. The BRAM read is one cycle
    // behind the address, so issue and consume are counted separately; pv is
    // the "consume valid" flag (first cycle is a bubble).
    reg        auto_parse;
    reg        parsing;
    reg [8:0]  paddr;
    reg [2:0]  pstep;
    reg        pv;
    reg [55:0] psh;

    wire [55:0] psh_next = {psh[47:0], bram_dout};
    wire        parse_go = auto_parse | parse;

    wire [8:0]  bram_raddr = parsing ? paddr : rd_addr;
    wire        bram_ren   = parsing ? 1'b1  : rd_en;

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            ready      <= 1'b0;
            magic_ok   <= 1'b0;
            ver        <= 8'd0;
            n_entries  <= 4'd0;
            ent_size   <= 8'd0;
            err_code   <= 2'd0;
            auto_parse <= 1'b0;
            parsing    <= 1'b0;
            paddr      <= 9'd0;
            pstep      <= 3'd0;
            pv         <= 1'b0;
            psh        <= 56'd0;
        end
        else begin
            // 512th write -> parse one cycle later, after the RAM update.
            auto_parse <= wr_en && (wr_addr == 9'd511);

            // A new capture invalidates the previous result immediately, so the
            // player cannot consume a stale d_ready while the new parse runs.
            if (wr_en && (wr_addr == 9'd0))
                ready <= 1'b0;

            if (parse_go) begin
                parsing <= 1'b1;
                paddr   <= 4'd0;
                pstep   <= 3'd0;
                pv      <= 1'b0;
                psh     <= 56'd0;
            end
            else if (parsing) begin
                paddr <= paddr + 9'd1;
                pv    <= 1'b1;
                if (pv) begin
                    if (pstep == 3'd6) begin
                        // psh_next = header bytes 0..6
                        parsing <= 1'b0;
                        ready   <= 1'b1;
                        if (psh_next[55:24] != 32'h59585651) begin
                            magic_ok  <= 1'b0;
                            err_code  <= 2'd1;
                            ver       <= psh_next[23:16];
                            n_entries <= 4'd0;
                            ent_size  <= psh_next[7:0];
                        end
                        else begin
                            ver      <= psh_next[23:16];
                            ent_size <= psh_next[7:0];
                            magic_ok <= 1'b1;
                            if ((psh_next[23:16] != 8'd1) ||
                                (psh_next[7:0]  != 8'd32)) begin
                                err_code  <= 2'd2;
                                n_entries <= 4'd0;
                            end
                            else if (psh_next[15:8] > 8'd15) begin
                                err_code  <= 2'd3;
                                n_entries <= 4'd0;
                            end
                            else begin
                                err_code  <= 2'd0;
                                n_entries <= psh_next[11:8];
                            end
                        end
                    end
                    else begin
                        psh   <= psh_next;
                        pstep <= pstep + 3'd1;
                    end
                end
            end
        end
    end

endmodule

`default_nettype wire
