// tb_a_player.v — L2: YXVQ player FSM test (P7-f f1)
//
// A memory sector model answers the player's req_* requests from a 3-segment
// cartridge built in this TB (small synthetic payloads, exact byte_len values):
//   seg0: 700 B / 2 sectors / start 3,000,001
//   seg1: 1500 B / 3 sectors / start 3,000,003
//   seg2: 2600 B / 6 sectors / start 3,000,006
//
// Checks: wrap-around selection, exact forwarded byte count and content,
// pause/resume without loss/duplication, pre-switch silence (>= GAP_CYC after
// the last forwarded byte), sw_loop replay, return to menu, empty directory
// never enters PLAY, and bad magic lands in S_ERR without hanging.
//
// +EMPTY=1 builds an empty directory instead (separate short run).
// +FLAGS=1 sets F3 entry flags: seg0=next, seg1=loop+next, seg2=once and runs
// the loop/auto-next checks instead of the legacy flow.
`timescale 1ns / 1ps

module tb_a_player;
    localparam [27:0] BASE = 28'd3_000_000;
    localparam integer GAP_CYC = 100_000;

    localparam [3:0] S_MENU = 4'd4;
    localparam [3:0] S_PLAY = 4'd5;
    localparam [3:0] S_ERR  = 4'd8;

    reg clk = 1'b0;
    always #10 clk = ~clk;              // 50 MHz

    reg rst = 1'b1;
    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    // ---------------- cartridge model ----------------
    reg [7:0] disk [0:8191];

    function [7:0] pat;
        input integer seg;
        input integer off;
        begin
            case (seg)
                0: pat = (off * 3 + 1) & 255;
                1: pat = (off * 7 + 5) & 255;
                default: pat = (off * 13 + 9) & 255;
            endcase
        end
    endfunction

    integer i, s, off;
    reg empty_dir, bad_magic, n15, flags_mode;

    task dir_ent;
        input integer idx;
        input [127:0] nm;
        input [31:0] start;
        input [15:0] cnt;
        input [31:0] len;
        input [15:0] flg;
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1)
                disk[32 + idx * 32 + b] = nm[31 - b * 8 -: 8];
            disk[32 + idx * 32 + 16] = start[7:0];
            disk[32 + idx * 32 + 17] = start[15:8];
            disk[32 + idx * 32 + 18] = start[23:16];
            disk[32 + idx * 32 + 19] = start[31:24];
            disk[32 + idx * 32 + 20] = cnt[7:0];
            disk[32 + idx * 32 + 21] = cnt[15:8];
            disk[32 + idx * 32 + 22] = flg[7:0];
            disk[32 + idx * 32 + 23] = flg[15:8];
            disk[32 + idx * 32 + 24] = len[7:0];
            disk[32 + idx * 32 + 25] = len[15:8];
            disk[32 + idx * 32 + 26] = len[23:16];
            disk[32 + idx * 32 + 27] = len[31:24];
        end
    endtask

    initial begin
        empty_dir = 1'b0;
        if ($test$plusargs("EMPTY")) empty_dir = 1'b1;
        n15 = 1'b0;
        if ($test$plusargs("N15")) n15 = 1'b1;
        bad_magic = 1'b0;
        if ($test$plusargs("BADMAGIC")) bad_magic = 1'b1;
        flags_mode = 1'b0;
        if ($test$plusargs("FLAGS")) flags_mode = 1'b1;
        for (i = 0; i < 8192; i = i + 1) disk[i] = 8'h00;
        disk[0] = 8'h59; disk[1] = 8'h58; disk[2] = 8'h56; disk[3] = 8'h51;
        disk[4] = 8'd1;
        disk[5] = empty_dir ? 8'd0 : (n15 ? 8'd15 : 8'd3);
        disk[6] = 8'd32;
        if (bad_magic) disk[0] = 8'h58;
        if (n15) begin
            for (s = 0; s < 15; s = s + 1)
                dir_ent(s, "SEGX", BASE, 16'd0, 32'd0, 16'd0);
        end
        else if (!empty_dir) begin
            dir_ent(0, "SEG0", BASE + 1, 16'd2, 32'd700,
                    flags_mode ? 16'd2 : 16'd0);   // F3: next
            dir_ent(1, "SEG1", BASE + 3, 16'd3, 32'd1500,
                    flags_mode ? 16'd3 : 16'd0);   // F3: loop+next (loop wins)
            dir_ent(2, "SEG2", BASE + 6, 16'd6, 32'd2600, 16'd0); // once
            for (off = 0; off < 700;  off = off + 1) disk[512 + off] = pat(0, off);
            for (off = 0; off < 1500; off = off + 1) disk[1536 + off] = pat(1, off);
            for (off = 0; off < 2600; off = off + 1) disk[3072 + off] = pat(2, off);
        end
    end

    // ---------------- DUT ----------------
    reg        src_valid_r = 1'b0;
    reg  [7:0] src_data_r  = 8'd0;
    wire       src_ready;
    wire       out_valid;
    wire [7:0] out_data;
    wire       req_start;
    wire [27:0] req_sector;
    wire [15:0] req_count;

    reg kn = 0, kp = 0, ke = 0, kpp = 0, kb = 0, swl = 0;
    wire [3:0] state;
    wire [3:0] sel, nent;
    wire paused;
    wire [31:0] fed;
    wire [27:0] cstart;
    wire [15:0] csectors;
    wire [1:0] cflags;
    wire [1:0] sflags;
    wire [1:0] err;
    wire drdy, dmagic;
    wire [7:0] mdata;
    wire        menu_we;
    wire [8:0]  menu_waddr;
    wire [7:0]  menu_wdata;

    // menu-side RAM model: written byte-by-byte by the player's S_COPY state
    reg [7:0] mram [0:511];
    always @(posedge clk)
        if (menu_we) mram[menu_waddr] <= menu_wdata;

    yx_a_vq_player #(.DIR_LBA(BASE), .GAP_CYC(GAP_CYC)) u_player (
        .clk(clk), .rst(rst), .init_done(1'b1),
        .req_start(req_start), .req_sector(req_sector), .req_count(req_count),
        .src_valid(src_valid_r), .src_data(src_data_r), .src_ready(src_ready),
        .out_valid(out_valid), .out_data(out_data),
        .fifo_full(1'b0), .fifo_empty(1'b1),
        .key_next(kn), .key_prev(kp), .key_enter(ke),
        .key_play_pause(kpp), .key_back(kb), .sw_loop(swl),
        .state(state), .sel_idx(sel), .n_entries(nent),
        .paused(paused), .fed_bytes(fed), .cur_start(cstart), .cur_sectors(csectors),
        .cur_flags(cflags), .sel_flags(sflags),
        .err_code(err), .dir_ready(drdy), .dir_magic_ok(dmagic),
        .menu_addr(9'd0), .menu_data(mdata),
        .dir_we(menu_we), .dir_waddr(menu_waddr), .dir_wdata(menu_wdata)
    );

    // ---------------- source sector model ----------------
    reg [31:0] src_idx, src_rem, exp_base, exp_off;
    always @(posedge clk) begin
        if (rst) begin
            src_valid_r <= 1'b0;
            src_idx     <= 32'd0;
            src_rem     <= 32'd0;
        end
        else if (req_start) begin
            src_idx     <= ({4'd0, (req_sector - BASE)} << 9);
            src_rem     <= {16'd0, req_count} << 9;
            src_valid_r <= 1'b1;
            src_data_r  <= disk[{4'd0, (req_sector - BASE)} << 9];
        end
        else if (src_valid_r && src_ready) begin
            if (src_rem == 32'd1) begin
                src_valid_r <= 1'b0;
                src_rem     <= 32'd0;
            end
            else begin
                src_idx     <= src_idx + 32'd1;
                src_data_r  <= disk[src_idx + 32'd1];
                src_rem     <= src_rem - 32'd1;
            end
        end
    end

    // ---------------- forwarded-byte recorder/checker ----------------
    integer fwd_n = 0;
    integer fwd_err = 0;
    integer seg_fwd = 0;
    integer seg_starts = 0;
    integer last_fwd_cyc = 0;
    integer t_req = 0;
    integer gap_min = 1 << 30;
    reg     gap_check;
    reg [27:0] last_sector = 28'd0;
    reg [15:0] last_count = 16'd0;

    always @(posedge clk) begin
        if (req_start) begin
            exp_base = ({4'd0, (req_sector - BASE)} << 9);
            exp_off  = 32'd0;
            if (seg_starts > 1) begin
                t_req = cyc;
                if ((cyc - last_fwd_cyc) < gap_min) gap_min = cyc - last_fwd_cyc;
            end
            seg_starts = seg_starts + 1;
            seg_fwd    = 0;
            last_sector<= req_sector;
            last_count <= req_count;
        end
        if (out_valid) begin
            if (out_data !== disk[exp_base + exp_off]) begin
                if (fwd_err < 6)
                    $display("  FWD-MISMATCH n=%0d got=%02h exp=%02h (base=%0d off=%0d)",
                             fwd_n, out_data, disk[exp_base + exp_off], exp_base, exp_off);
                fwd_err = fwd_err + 1;
            end
            exp_off = exp_off + 1;
            fwd_n   = fwd_n + 1;
            seg_fwd = seg_fwd + 1;
            last_fwd_cyc = cyc;
        end
    end

    // ---------------- check helpers ----------------
    integer errs = 0, checks = 0;
    task chk;
        input cond;
        input [511:0] name;
        begin
            checks = checks + 1;
            if (!cond) begin errs = errs + 1; $display("  FAIL: %0s", name); end
            else $display("  ok  : %0s", name);
        end
    endtask

    task pulse_next;  begin @(posedge clk); kn <= 1; @(posedge clk); kn <= 0; @(posedge clk); end endtask
    task pulse_prev;  begin @(posedge clk); kp <= 1; @(posedge clk); kp <= 0; @(posedge clk); end endtask
    task pulse_enter; begin @(posedge clk); ke <= 1; @(posedge clk); ke <= 0; @(posedge clk); end endtask
    task pulse_pp;    begin @(posedge clk); kpp<= 1; @(posedge clk); kpp<= 0; @(posedge clk); end endtask
    task pulse_back;  begin @(posedge clk); kb <= 1; @(posedge clk); kb <= 0; @(posedge clk); end endtask

    integer wait_cnt;
    task wait_menu;
        begin
            wait_cnt = 0;
            while ((state != S_MENU) && (wait_cnt < 30_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
        end
    endtask

    integer f0, f_saved;
    integer menu_bad, mi;

    initial begin
        $display("=== tb_a_player: L2 player FSM (empty_dir=%0d GAP=%0d) ===", empty_dir, GAP_CYC);
        rst = 1'b1;
        repeat (5) @(posedge clk);
        rst = 1'b0;

        if (bad_magic) begin
            wait_cnt = 0;
            while ((state != S_ERR) && (wait_cnt < 200000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            repeat (20000) @(posedge clk);   // must stay in ERR, no playback
            chk(state === S_ERR, "bad magic: player enters S_ERR");
            chk(drdy === 1'b1 && dmagic === 1'b0, "bad magic: ready, magic_ok=0");
            chk(nent === 4'd0, "bad magic: n_entries=0");
            chk(err === 2'd1, "bad magic: err_code=1");
            chk(fwd_n === 0, "bad magic: no segment bytes forwarded");
            chk(seg_starts === 1, "bad magic: only the directory request");
            $display("");
            $display("GATE-APLAYER checks=%0d errs=%0d(want 0:%s) badmagic=1",
                     checks, errs, (errs == 0) ? "OK" : "BAD");
            $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
            $finish;
        end

        wait_menu;
        chk(state === S_MENU, "reaches MENU after directory load");
        chk(drdy === 1'b1 && dmagic === 1'b1, "directory magic ok");
        chk(nent === (empty_dir ? 4'd0 : (n15 ? 4'd15 : 4'd3)), "n_entries");

        // Menu RAM copy is done before S_MENU; compare all 512 bytes.
        repeat (3) @(posedge clk);
        menu_bad = 0;
        for (mi = 0; mi < 512; mi = mi + 1)
            if (mram[mi] !== disk[mi]) begin
                menu_bad = menu_bad + 1;
                if (menu_bad < 4)
                    $display("  MENU-MISMATCH addr=%0d got=%02h exp=%02h",
                             mi, mram[mi], disk[mi]);
            end
        chk(menu_bad === 0, "menu copy 512 B byte-exact");

        if (n15) begin
            // 15 entries: walk to the 15th, wrap to the 1st, and back.
            repeat (14) pulse_next;
            chk(sel === 4'd14, "NEXT reaches entry 15");
            pulse_next;
            chk(sel === 4'd0, "NEXT 15th -> 0 (wrap)");
            pulse_prev;
            chk(sel === 4'd14, "PREV 0 -> 15th (wrap)");
            $display("");
            $display("GATE-APLAYER checks=%0d errs=%0d(want 0:%s) n15=1",
                     checks, errs, (errs == 0) ? "OK" : "BAD");
            $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
            $finish;
        end

        if (flags_mode) begin
            // ---- F3: flags next / loop override / once ----
            // seg0 flags=next -> auto-advance to seg1; seg1 flags=loop+next
            // -> loops seg1 (loop wins); BACK returns to MENU; seg2 once.
            swl = 1'b0;
            repeat (10) @(posedge clk);
            chk(sflags === 2'd2, "flags preview: sel0 shows next before play");
            f_saved = seg_starts;
            pulse_enter;                      // sel=0 -> play seg0
            wait_cnt = 0;
            while ((seg_starts < f_saved + 2) && (wait_cnt < 30_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            chk(seg_starts == f_saved + 2, "flags next: seg0 auto-advances to seg1");
            wait_cnt = 0;
            while ((seg_fwd == 0) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            chk(last_sector === BASE + 3 && last_count === 16'd3,
                "flags next: seg1 request fields");
            chk(sel === 4'd1, "flags next: sel advances to 1");
            chk(cflags === 2'b11, "flags: cur_flags reflects seg1 flags");
            repeat (10) @(posedge clk);
            chk(sflags === 2'b11, "flags preview: sel1 shows loop+next");

            f_saved = seg_starts;
            wait_cnt = 0;
            while ((seg_starts == f_saved) && (wait_cnt < 30_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            chk(seg_starts == f_saved + 1, "flags loop: seg1 loops with SW0=0");
            chk(last_sector === BASE + 3 && last_count === 16'd3,
                "flags loop: same seg1 replayed");
            chk(sel === 4'd1, "flags loop: sel stays 1");

            wait_cnt = 0;
            while (((state != S_PLAY) || (seg_fwd < 100)) && (wait_cnt < 30_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            pulse_back;
            wait_menu;
            chk(state === S_MENU, "flags: BACK returns to MENU after loop");

            pulse_next;                       // sel 1 -> 2
            chk(sel === 4'd2, "flags: select seg2");
            repeat (10) @(posedge clk);
            chk(sflags === 2'd0, "flags preview: sel2 shows once");
            f_saved = seg_starts;
            pulse_enter;
            wait_cnt = 0;
            while ((seg_starts == f_saved) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            wait_menu;
            chk(seg_starts === f_saved + 1, "flags once: seg2 plays once, no auto-next");
            chk(state === S_MENU, "flags once: returns to MENU");
            chk(last_sector === BASE + 6 && last_count === 16'd6,
                "flags once: seg2 request fields");
            chk(gap_min >= GAP_CYC, "flags: gap between segments >= GAP_CYC");
            chk(fwd_err === 0, "flags: forwarded bytes match cartridge image");

            $display("");
            $display("GATE-APLAYER checks=%0d errs=%0d(want 0:%s) fwd=%0d seg_starts=%0d gap_min=%0d flags=1",
                     checks, errs, (errs == 0) ? "OK" : "BAD", fwd_n, seg_starts, gap_min);
            $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
            $finish;
        end

        if (empty_dir) begin
            f0 = fwd_n;
            pulse_enter;
            repeat (20000) @(posedge clk);
            chk(state === S_MENU, "empty directory: key_enter stays in MENU");
            chk(fwd_n === f0, "empty directory: no bytes forwarded");
            chk(seg_starts === 1, "empty directory: only the directory request");
        end
        else begin
            // ---- 1. wrap-around selection ----
            pulse_next;               // 0 -> 1
            chk(sel === 4'd1, "NEXT 0->1");
            pulse_next;               // 1 -> 2
            chk(sel === 4'd2, "NEXT 1->2");
            pulse_next;               // 2 -> 0
            chk(sel === 4'd0, "NEXT 2->0 (wrap)");
            pulse_prev;               // 0 -> 2
            chk(sel === 4'd2, "PREV 0->2 (wrap)");
            pulse_next;               // 2 -> 0
            chk(sel === 4'd0, "NEXT 2->0");

            // ---- 2. play seg1 (1500 B), pause/resume ----
            pulse_next;               // sel = 1
            f0 = fwd_n; seg_fwd = 0;
            pulse_enter;
            wait_cnt = 0;
            while ((seg_fwd < 400) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            pulse_pp;
            repeat (5) @(posedge clk);
            chk(paused === 1'b1, "pause asserted");
            f_saved = fwd_n;
            repeat (2000) @(posedge clk);
            chk(fwd_n === f_saved, "paused: no byte forwarded");
            chk(src_valid_r === 1'b1 && src_ready === 1'b0, "paused: source stalled (no loss)");
            pulse_pp;
            repeat (5) @(posedge clk);
            chk(paused === 1'b0, "resume");
            wait_menu;
            chk(seg_fwd === 1500, "seg1 forwarded exactly 1500 B");
            chk(last_sector === BASE + 3 && last_count === 16'd3, "seg1 request/fields");
            chk(fwd_err === 0, "seg1 content matches pattern");

            // ---- 3. play seg2, switch to seg0 mid-stream ----
            pulse_next;               // sel = 2
            f0 = fwd_n; seg_fwd = 0;
            pulse_enter;
            wait_cnt = 0;
            while ((seg_fwd < 500) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            pulse_next;               // sel = 0
            pulse_enter;              // switch request
            f_saved = fwd_n;
            wait_cnt = 0;
            while ((seg_starts < 4) && (wait_cnt < 30_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            chk(fwd_n === f_saved, "switch: no old bytes forwarded after key_enter");
            wait_cnt = 0;
            while ((seg_fwd < 700) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            chk(last_sector === BASE + 1 && last_count === 16'd2, "switch: new segment request");
            chk(seg_fwd === 700, "switch: new segment forwarded exactly 700 B");
            wait_menu;

            // ---- 4. loop replay of seg0 ----
            swl = 1'b1;
            pulse_enter;              // sel=0, play with loop
            wait_cnt = 0;
            while ((seg_fwd < 700) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            f_saved = seg_starts;
            wait_cnt = 0;
            while ((seg_starts == f_saved) && (wait_cnt < 30_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            chk(seg_starts == f_saved + 1, "loop: segment restarted");
            chk(last_sector === BASE + 1, "loop: same segment");
            wait_cnt = 0;
            while ((seg_fwd < 700) && (wait_cnt < 2_000_000)) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            swl = 1'b0;
            wait_menu;
            chk(state === S_MENU, "sw_loop=0: returns to MENU after segment end");

            // ---- 5. silence before every restart ----
            chk(gap_min >= GAP_CYC, "gap between last byte and restart >= GAP_CYC");
            $display("  gap_min=%0d cycles (GAP=%0d)", gap_min, GAP_CYC);
            chk(fwd_err === 0, "all forwarded bytes match the cartridge image");
        end

        $display("");
        $display("GATE-APLAYER checks=%0d errs=%0d(want 0:%s) fwd=%0d seg_starts=%0d gap_min=%0d",
                 checks, errs, (errs == 0) ? "OK" : "BAD", fwd_n, seg_starts, gap_min);
        $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
        $finish;
    end

    initial begin
        #400_000_000;
        $display("WATCHDOG state=%0d sel=%0d fwd=%0d seg_starts=%0d",
                 state, sel, fwd_n, seg_starts);
        $display("=== TB-SUMMARY: FAIL (watchdog) ===");
        $finish;
    end
endmodule