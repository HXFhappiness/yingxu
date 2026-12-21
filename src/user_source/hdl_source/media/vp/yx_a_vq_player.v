// yx_a_vq_player.v — YXVQ cartridge player FSM (P7-f f1)
//
// 50 MHz domain. Owns the SD stream request (start/sector/count) and turns the
// byte stream into either directory capture or segment playback:
//
//   S_LOAD -> S_DIR -> S_MENU -> S_FETCH -> S_PLAY -> S_DRAIN -> S_GAP
//
// Directory: one 512 B sector at DIR_LBA, captured into yx_a_vqdir (which
// validates magic/version/entry size). A bad directory goes to S_ERR and never
// hangs; an empty directory stays in S_MENU and key_enter (KEY1 short on
// the board) does nothing.
//
// Segment: the entry gives start_sector / sector_count and the exact byte_len
// (reserved field +24). The player forwards exactly byte_len bytes to the
// FIFO, then drains the rest of the sector range internally (the source is
// stateful, so a request must be consumed to completion before the next
// start). It then waits for the AFIFO to be empty and for GAP_CYC before the
// next segment, so the B-side watchdog (50 ms) always sees a full idle gap.
//
// Pause stops src_ready (the SD reader stalls in place); no byte is dropped,
// no reset is issued to the sender. Resume continues the same byte stream.
//
// A switch request during playback discards the remainder of the current
// source request, waits FIFO-empty + GAP_CYC, then starts the newly selected
// entry. Segment end either repeats the same entry (sw_loop=1) or returns to
// S_MENU (sw_loop=0) after the same gap.
`timescale 1ns / 1ps
`default_nettype none

module yx_a_vq_player #(
    parameter [27:0] DIR_LBA = 28'd3_000_000,
    parameter integer GAP_CYC = 5_000_000      // 100 ms @ 50 MHz
)(
    input  wire        clk,
    input  wire        rst,

    input  wire        init_done,     // SD initialisation complete

    // source request (SD reader / simulation sector model)
    output reg         req_start,
    output reg  [27:0] req_sector,
    output reg  [15:0] req_count,
    input  wire        src_valid,
    input  wire [7:0]  src_data,
    output wire        src_ready,

    // byte output toward the async FIFO
    output wire        out_valid,
    output wire [7:0]  out_data,
    input  wire        fifo_full,
    input  wire        fifo_empty,

    // debounced key events (one-cycle pulses) and DIP switch
    input  wire        key_next,
    input  wire        key_prev,
    input  wire        key_enter,
    input  wire        key_play_pause,
    input  wire        key_back,
    input  wire        sw_loop,

    // status / debug
    output wire [3:0]  state,
    output wire [3:0]  sel_idx,
    output wire [3:0]  n_entries,
    output wire        paused,
    output wire [31:0] fed_bytes,
    output wire [27:0] cur_start,
    output wire [15:0] cur_sectors,
    output wire [1:0]  cur_flags,      // F3: current entry flags bits [1:0]
    output wire [1:0]  sel_flags,      // F3b: selected entry flags preview
    output wire [1:0]  err_code,
    output wire        dir_ready,
    output wire        dir_magic_ok,

    // directory read port for the menu (pixel domain must use its own copy)
    input  wire [8:0]  menu_addr,
    output wire [7:0]  menu_data,

    // directory write copy for the menu's dual-clock RAM
    output wire        dir_we,
    output wire [8:0]  dir_waddr,
    output wire [7:0]  dir_wdata
);

    localparam [3:0] S_LOAD   = 4'd0;
    localparam [3:0] S_DIR = 4'd1;
    localparam [3:0] S_DIRCHK = 4'd2;
    localparam [3:0] S_FETCH = 4'd3;
    localparam [3:0] S_MENU = 4'd4;
    localparam [3:0] S_PLAY = 4'd5;
    localparam [3:0] S_DRAIN = 4'd6;
    localparam [3:0] S_GAP = 4'd7;
    localparam [3:0] S_ERR = 4'd8;
    localparam [3:0] S_COPY = 4'd9;

    reg [3:0]  st;
    reg [3:0]  sel, nent;
    reg        paused_r;

    // current request
    reg [31:0] req_total;      // req_count * 512
    reg [31:0] acc;            // bytes accepted in this request
    reg [31:0] fed;            // bytes forwarded for this segment
    reg [27:0] cur_start_r;
    reg [15:0] cur_cnt_r;
    reg [31:0] cur_len_r;
    reg [15:0] cur_flags_r;
    reg [1:0]  sel_flags_r;
    reg [1:0]  pf_cnt;
    reg [3:0]  sel_pf_q;

    // fetch
    reg [3:0]  fstep;
    reg [95:0] fshift;
    reg        fetch_switch;   // 1: came from a playback switch
    reg        fetch_warm;     // first S_FETCH cycle: BRAM read latency bubble
    reg        switch_pending;
    reg        back_after_gap;

    // directory -> menu copy (512 bytes read from BRAM, written to menu RAM)
    reg [8:0]  copy_idx;
    reg        copy_warm;      // first S_COPY cycle: BRAM read latency bubble

    // gap
    reg [31:0] gap_cnt;
    reg        gap_ok;

    reg        load_done;

    // --- directory parser ---------------------------------------------------
    wire        dir_wr_en;
    wire [8:0]  dir_wr_addr;
    wire [7:0]  dir_wr_data;
    wire [7:0]  dir_rd_data;
    wire [8:0]  dir_rd_addr;
    wire        dir_rd_en;
    wire        d_ready, d_magic;
    wire [7:0]  d_ver, d_ent;
    wire [3:0]  d_nent;
    wire [1:0]  d_err;

    assign dir_wr_en   = (st == S_DIR) && src_valid && src_ready && (acc < 32'd512);
    assign dir_wr_addr = acc[8:0];
    assign dir_wr_data = src_data;

    yx_a_vqdir u_dir (
        .clk       (clk),
        .rst       (rst),
        .wr_en     (dir_wr_en),
        .wr_addr   (dir_wr_addr),
        .wr_data   (dir_wr_data),
        .parse     (1'b0),
        .rd_en     (dir_rd_en),
        .rd_addr   (dir_rd_addr),
        .rd_data   (dir_rd_data),
        .ready     (d_ready),
        .magic_ok  (d_magic),
        .ver       (d_ver),
        .n_entries (d_nent),
        .ent_size  (d_ent),
        .err_code  (d_err)
    );

    // Fetch reads entry bytes +16..+27 of the selected 32 B entry. The BRAM
    // read is one cycle behind the address: during the warm cycle the address
    // is the first byte; afterwards the address runs one byte ahead of the
    // byte being shifted in.
    wire [8:0] ent_base   = 9'd32 + {sel, 5'b0};
    wire [8:0] fetch_addr = ent_base + 9'd16 + {5'd0, fstep} +
                            (fetch_warm ? 9'd0 : 9'd1);
    wire [8:0] copy_raddr = copy_idx + (copy_warm ? 9'd0 : 9'd1);
    // F3b: in MENU/PLAY the BRAM read port is free, so use it to preview the
    // selected entry's flags byte (+22: low byte, bits [1:0] = loop/next).
    wire [8:0] sel_flags_addr = 9'd54 + {sel, 5'b0};
    assign dir_rd_addr  = (st == S_FETCH) ? fetch_addr :
                          (st == S_COPY)  ? copy_raddr :
                          ((st == S_MENU) || (st == S_PLAY)) ? sel_flags_addr :
                          menu_addr;
    // The parser owns the read port during S_DIRCHK (internal mux in vqdir);
    // all other states use the external port (fetch / menu copy / menu debug).
    assign dir_rd_en    = (st != S_DIR) && (st != S_DIRCHK);
    assign menu_data    = dir_rd_data;

    // After sel or state changes, wait 2 cycles for the synchronous BRAM read
    // to settle, then track the selected entry's flags.
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            sel_flags_r <= 2'd0;
            pf_cnt      <= 2'd0;
            sel_pf_q    <= 4'd0;
        end
        else if ((st == S_MENU) || (st == S_PLAY)) begin
            if (sel != sel_pf_q) begin
                sel_pf_q <= sel;
                pf_cnt   <= 2'd0;
            end
            else if (pf_cnt != 2'd2) begin
                pf_cnt <= pf_cnt + 2'd1;
            end
            if (pf_cnt == 2'd2)
                sel_flags_r <= dir_rd_data[1:0];
        end
        else begin
            sel_pf_q <= sel;
            pf_cnt   <= 2'd0;
        end
    end

    // P7-g1: the menu RAM is filled from the directory BRAM, one byte per
    // cycle, after the header has been validated. This keeps the menu's
    // clk_wr/wr_en/wr_addr/wr_data interface unchanged and avoids any
    // cross-domain combinational read.
    assign dir_we       = (st == S_COPY) && !copy_warm;
    assign dir_waddr    = copy_idx;
    assign dir_wdata    = dir_rd_data;

    // --- source / output handshake -----------------------------------------
    wire in_play  = (st == S_PLAY);
    wire fwd_ok   = in_play && !paused_r && (fed < cur_len_r);
    assign src_ready = (st == S_DIR) ? (acc < 32'd512) :
                       in_play        ? ((fwd_ok && !fifo_full) || (fed >= cur_len_r)) :
                       (st == S_DRAIN) ? 1'b1 : 1'b0;
    assign out_valid = fwd_ok && src_valid && !fifo_full;
    assign out_data  = src_data;

    wire src_hs = src_valid && src_ready;
    wire out_hs = out_valid && !fifo_full;

    // --- request launcher ---------------------------------------------------
    task begin_req;
        input [27:0] sec;
        input [15:0] cnt;
        begin
            req_sector <= sec;
            req_count  <= cnt;
            req_start  <= 1'b1;
            req_total  <= {16'd0, cnt} << 9;
            acc        <= 32'd0;
            fed        <= 32'd0;
            pause_reset;
        end
    endtask

    task pause_reset;
        begin
            paused_r <= 1'b0;
        end
    endtask

    // --- main FSM -----------------------------------------------------------
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            st            <= S_LOAD;
            sel           <= 4'd0;
            nent          <= 4'd0;
            paused_r      <= 1'b0;
            req_start     <= 1'b0;
            req_sector    <= DIR_LBA;
            req_count     <= 16'd1;
            req_total     <= 32'd512;
            acc           <= 32'd0;
            fed           <= 32'd0;
            cur_start_r   <= 28'd0;
            cur_cnt_r     <= 16'd0;
            cur_len_r     <= 32'd0;
            cur_flags_r   <= 16'd0;
            fstep         <= 4'd0;
            fshift        <= 96'd0;
            fetch_switch  <= 1'b0;
            fetch_warm    <= 1'b0;
            copy_idx      <= 9'd0;
            copy_warm     <= 1'b0;
            switch_pending<= 1'b0;
            back_after_gap<= 1'b0;
            gap_cnt       <= 32'd0;
            gap_ok        <= 1'b0;
            load_done     <= 1'b0;
        end
        else begin
            // one-cycle request pulse
            req_start <= 1'b0;

            case (st)
            // -------------------------------------------------------------
            S_LOAD: begin
                if (init_done && !load_done) begin
                    load_done <= 1'b1;
                    req_sector<= DIR_LBA;
                    req_count <= 16'd1;
                    req_start <= 1'b1;
                    req_total <= 32'd512;
                    acc       <= 32'd0;
                    st        <= S_DIR;
                end
            end
            // -------------------------------------------------------------
            S_DIR: begin
                if (src_hs)
                    acc <= acc + 32'd1;
                // The 512th byte completes the directory sector.
                if (src_hs && (acc == 32'd511))
                    st <= S_DIRCHK;
            end
            // -------------------------------------------------------------
            S_DIRCHK: begin
                if (d_ready) begin
                    if (!d_magic || (d_err != 2'd0)) begin
                        st <= S_ERR;
                    end
                    else begin
                        nent      <= d_nent;
                        sel       <= 4'd0;
                        copy_idx  <= 9'd0;
                        copy_warm <= 1'b1;
                        st        <= S_COPY;
                    end
                end
            end
            // -------------------------------------------------------------
            S_MENU: begin
                if (key_next && (nent != 4'd0))
                    sel <= (sel + 4'd1 >= nent) ? 4'd0 : (sel + 4'd1);
                if (key_prev && (nent != 4'd0))
                    sel <= (sel == 4'd0) ? (nent - 4'd1) : (sel - 4'd1);
                if (key_enter && (nent != 4'd0)) begin
                    fetch_switch <= 1'b0;
                    fstep        <= 4'd0;
                    fshift       <= 96'd0;
                    fetch_warm   <= 1'b1;
                    st           <= S_FETCH;
                end
            end
            // -------------------------------------------------------------
            // Copy the validated 512 B directory from the BRAM into the menu's
            // own clock-domain RAM, one byte per cycle (1-cycle read latency).
            S_COPY: begin
                if (copy_warm) begin
                    copy_warm <= 1'b0;
                end
                else if (copy_idx == 9'd511) begin
                    st <= S_MENU;
                end
                else begin
                    copy_idx <= copy_idx + 9'd1;
                end
            end
            // -------------------------------------------------------------
            S_FETCH: begin
                if (fetch_warm) begin
                    // First cycle after entry only issues the BRAM read.
                    fetch_warm <= 1'b0;
                end
                else if (fstep < 4'd12) begin
                    fshift <= {fshift[87:0], dir_rd_data};
                    fstep  <= fstep + 4'd1;
                end
                else begin
                    // fshift = b0..b11 of the 12-byte field block
                    begin : fetch_latch
                        reg [31:0] n_start, n_len;
                        reg [15:0] n_cnt, n_flg;
                        begin
                            n_start = {fshift[71:64], fshift[79:72],
                                       fshift[87:80], fshift[95:88]};
                            n_cnt   = {fshift[55:48], fshift[63:56]};
                            n_flg   = {fshift[39:32], fshift[47:40]};
                            n_len   = {fshift[7:0], fshift[15:8],
                                       fshift[23:16], fshift[31:24]};
                            cur_start_r <= n_start[27:0];
                            cur_cnt_r   <= n_cnt;
                            cur_flags_r <= n_flg;
                            if (n_cnt == 16'd0)
                                cur_len_r <= 32'd0;
                            else if ((n_len == 32'd0) ||
                                     (n_len > ({16'd0, n_cnt} << 9)))
                                cur_len_r <= {16'd0, n_cnt} << 9;
                            else
                                cur_len_r <= n_len;

                            fstep <= 4'd0;
                            if (n_cnt == 16'd0) begin
                                // empty entry: no request
                                if (fetch_switch) begin
                                    switch_pending <= 1'b0;
                                    gap_ok  <= 1'b0;
                                    gap_cnt <= 32'd0;
                                    st      <= S_GAP;
                                end
                                else
                                    st <= S_MENU;
                            end
                            else if (fetch_switch) begin
                                // Fetched during a switch: do NOT start yet.
                                // S_GAP waits FIFO-empty + GAP_CYC, then launches
                                // this entry (a second begin_req here would start
                                // an early request that the source then restarts).
                                switch_pending <= 1'b1;
                                gap_ok  <= 1'b0;
                                gap_cnt <= 32'd0;
                                st      <= S_GAP;
                            end
                            else begin
                                begin_req(n_start[27:0], n_cnt);
                                st <= S_PLAY;
                            end
                        end
                    end
                end
            end
            // -------------------------------------------------------------
            S_PLAY: begin
                if (key_play_pause)
                    paused_r <= !paused_r;

                if (key_next && (nent != 4'd0))
                    sel <= (sel + 4'd1 >= nent) ? 4'd0 : (sel + 4'd1);
                if (key_prev && (nent != 4'd0))
                    sel <= (sel == 4'd0) ? (nent - 4'd1) : (sel - 4'd1);

                // A switch must never drop a byte that is handshaking on the
                // same cycle: count/forward it first, then leave for S_DRAIN.
                if (key_enter && (nent != 4'd0))
                    switch_pending <= 1'b1;
                if (key_back)
                    back_after_gap <= 1'b1;

                if (src_hs) begin
                    acc <= acc + 32'd1;
                    if (fed < cur_len_r) begin
                        fed <= fed + 32'd1;
                        if ((fed + 32'd1) == cur_len_r)
                            st <= S_DRAIN;
                    end
                end

                if ((key_enter && (nent != 4'd0) || key_back) &&
                    !(src_hs && (fed < cur_len_r) &&
                      ((fed + 32'd1) == cur_len_r)))
                    st <= S_DRAIN;
            end
            // -------------------------------------------------------------
            S_DRAIN: begin
                // No padding left (cur_len == sector range): leave at once.
                if (acc >= req_total) begin
                    if (switch_pending) begin
                        fetch_switch <= 1'b1;
                        fetch_warm   <= 1'b1;
                        fstep        <= 4'd0;
                        fshift       <= 96'd0;
                        st           <= S_FETCH;
                    end
                    else begin
                        gap_ok  <= 1'b0;
                        gap_cnt <= 32'd0;
                        st      <= S_GAP;
                    end
                end
                else begin
                    if (src_hs)
                        acc <= acc + 32'd1;
                    if (src_hs && ((acc + 32'd1) >= req_total)) begin
                        if (switch_pending) begin
                            fetch_switch <= 1'b1;
                            fetch_warm   <= 1'b1;
                            fstep        <= 4'd0;
                            fshift       <= 96'd0;
                            st           <= S_FETCH;
                        end
                        else begin
                            gap_ok  <= 1'b0;
                            gap_cnt <= 32'd0;
                            st      <= S_GAP;
                        end
                    end
                end
            end
            // -------------------------------------------------------------
            S_GAP: begin
                if (!fifo_empty) begin
                    gap_ok  <= 1'b0;
                    gap_cnt <= 32'd0;
                end
                else if (!gap_ok) begin
                    gap_ok  <= 1'b1;
                    gap_cnt <= 32'd1;
                end
                else if (gap_cnt >= GAP_CYC) begin
                    gap_cnt <= 32'd0;
                    gap_ok  <= 1'b0;
                    if (switch_pending) begin
                        switch_pending <= 1'b0;
                        back_after_gap <= 1'b0;
                        begin_req(cur_start_r, cur_cnt_r);
                        st <= S_PLAY;
                    end
                    else if (back_after_gap) begin
                        back_after_gap <= 1'b0;
                        fed <= 32'd0;
                        st  <= S_MENU;
                    end
                    // F3: sw_loop (SW0) forcibly loops the current entry
                    // (backward compatible). With SW0 off, the entry's
                    // directory flags decide: bit0 = loop by default,
                    // bit1 = auto-advance to the next entry (wraps at nent).
                    else if ((sw_loop || cur_flags_r[0]) && (cur_cnt_r != 16'd0)) begin
                        begin_req(cur_start_r, cur_cnt_r);
                        st <= S_PLAY;
                    end
                    else if (cur_flags_r[1] && (nent != 4'd0)) begin
                        sel           <= (sel + 4'd1 >= nent) ? 4'd0 : (sel + 4'd1);
                        fetch_switch  <= 1'b0;
                        fetch_warm    <= 1'b1;
                        fstep         <= 4'd0;
                        fshift        <= 96'd0;
                        fed           <= 32'd0;
                        paused_r      <= 1'b0;
                        st            <= S_FETCH;
                    end
                    else begin
                        fed <= 32'd0;
                        st  <= S_MENU;
                    end
                end
                else begin
                    gap_cnt <= gap_cnt + 32'd1;
                end
            end
            // -------------------------------------------------------------
            S_ERR: ; // sticky; no request, no output
            default: st <= S_LOAD;
            endcase
        end
    end

    // --- status -------------------------------------------------------------
    assign state       = st;
    assign sel_idx     = sel;
    assign n_entries   = nent;
    assign paused      = paused_r;
    assign fed_bytes   = fed;
    assign cur_start   = cur_start_r;
    assign cur_sectors = cur_cnt_r;
    assign cur_flags   = cur_flags_r[1:0];
    assign sel_flags   = sel_flags_r;
    assign err_code    = d_err;
    assign dir_ready   = d_ready;
    assign dir_magic_ok= d_magic;

endmodule

`default_nettype wire