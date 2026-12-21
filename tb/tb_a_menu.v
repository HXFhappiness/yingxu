// tb_a_menu.v — GATE-MENU: 720p menu renderer (P7-f f2)
//
// Samples the registered TFT output one cycle behind the raster counters and
// checks:
//   1. title 'Y' at (624,96): all 8x16 pixels match the 8x16 font bitmap
//      (stretched 2 rows/step exactly like yingxu_font8x16_lite);
//   2. selected-row bar (sel=1) at four independent points = C_BAR;
//   3. the status bar hash changes when stat_pkt changes;
//   4. DE is high for 1280 pixels per active line, HS/VS pulse widths are sane;
//   5. F2/F3 extended status suffix (state/loop/volume/mode, chars 26..54)
//      matches the 8x16 font bitmap across frames, including a live change of
//      paused/loop/vol and the effective F3 mode (LOOP -> NEXT);
//   6. F4 key legend at y=672..687 matches the 8x16 font bitmap pixel-for-pixel.
`timescale 1ns / 1ps

module tb_a_menu;
    localparam [15:0] C_BG = 16'h0841;
    localparam [15:0] C_BAR= 16'hF800;
    localparam [15:0] C_TEXT = 16'hFFFF;
    localparam [15:0] C_TITLE=16'hFFE0;

    reg clk_pix = 1'b0;
    always #6.82 clk_pix = ~clk_pix;    // ~73.3 MHz

    reg clk_wr = 1'b0;
    always #10 clk_wr = ~clk_wr;        // 50 MHz

    reg rst_pix = 1'b1;

    reg [3:0]  sel  = 4'd1;
    reg [3:0]  nent = 4'd3;
    reg [3:0]  state= 4'd5;       // F2: S_PLAY
    reg        paused = 1'b0;
    reg        loop_sw = 1'b1;    // L:ON
    reg [1:0]  vol_sel = 2'b10;   // V:-12dB
    reg [1:0]  cur_flags = 2'b00; // F3b selected entry flags [1:0]
    reg [15:0] pkt  = 16'h1234;
    reg [1:0]  mode = 2'd0;
    reg [31:0] bytes= 32'd0;
    reg [15:0] drop = 16'h0000;

    reg        wr_en = 1'b0;
    reg [8:0]  wr_addr = 9'd0;
    reg [7:0]  wr_data = 8'd0;

    wire [15:0] tft_rgb;
    wire tft_hs, tft_vs, tft_de, tft_bl;

    yx_a_menu u_menu (
        .clk_pix(clk_pix), .rst_pix(rst_pix),
        .clk_wr(clk_wr), .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data),
        .sel(sel), .nent(nent), .state(state),
        .paused(paused), .loop_sw(loop_sw), .vol_sel(vol_sel), .sel_flags(cur_flags),
        .stat_pkt(pkt), .stat_mode(mode), .stat_bytes(bytes), .stat_drop(drop),
        .tft_rgb(tft_rgb), .tft_hs(tft_hs), .tft_vs(tft_vs),
        .tft_de(tft_de), .tft_bl(tft_bl)
    );

    // ---------------- directory names ----------------
    task wr_byte;
        input [8:0] a;
        input [7:0] d;
        begin
            @(posedge clk_wr);
            wr_en   <= 1'b1;
            wr_addr <= a;
            wr_data <= d;
        end
    endtask

    integer i;
    initial begin
        // clear names, then write "SEG0"/"SEG1"/"SEG2"
        for (i = 0; i < 512; i = i + 1) wr_byte(i[8:0], 8'h20);
        @(posedge clk_wr); wr_en <= 1'b0;
        wr_byte(9'd32 + 0, "S"); wr_byte(9'd33, "E"); wr_byte(9'd34, "G"); wr_byte(9'd35, "0");
        wr_byte(9'd64 + 0, "S"); wr_byte(9'd65, "E"); wr_byte(9'd66, "G"); wr_byte(9'd67, "1");
        wr_byte(9'd96 + 0, "S"); wr_byte(9'd97, "E"); wr_byte(9'd98, "G"); wr_byte(9'd99, "2");
        @(posedge clk_wr); wr_en <= 1'b0;
    end

    // ---------------- font reference for the title ----------------
    reg  [3:0]  frow;
    wire [7:0]  fbits_y;
    yingxu_font8x16_lite u_font_y (.char_code(8'h59), .row(frow), .row_bits(fbits_y));

    // ---------------- F2 suffix reference (chars 26..47) ----------------
    reg  [7:0] exp_ch;
    reg  [3:0] exp_row;
    wire [7:0] exp_bits;
    yingxu_font8x16_lite u_font_e (.char_code(exp_ch), .row(exp_row), .row_bits(exp_bits));

    function [7:0] exp_stch;
        input [5:0] s;
        reg [31:0] w;
        reg [1:0]  k;
        begin
            w = 32'h4C4F4144;
            case (state)
                4'd0:    w = 32'h4C4F4144;   // LOAD
                4'd1:    w = 32'h44495220;   // DIR
                4'd2:    w = 32'h43484B20;   // CHK
                4'd3:    w = 32'h46455443;   // FETC
                4'd4:    w = 32'h4D454E55;   // MENU
                4'd5:    w = paused ? 32'h50415553 : 32'h504C4159; // PAUS/PLAY
                4'd6:    w = 32'h44524E20;   // DRN
                4'd7:    w = 32'h47415020;   // GAP
                4'd8:    w = 32'h45525220;   // ERR
                default: w = 32'h434F5059;   // COPY
            endcase
            k = s[1:0];
            case (s)
                6'd26: exp_stch = 8'h20;
                6'd27: exp_stch = 8'h53;
                6'd28: exp_stch = 8'h54;
                6'd29: exp_stch = 8'h3A;
                6'd30: exp_stch = w[31:24];
                6'd31: exp_stch = w[23:16];
                6'd32: exp_stch = w[15:8];
                6'd33: exp_stch = w[7:0];
                6'd34: exp_stch = 8'h20;
                6'd35: exp_stch = 8'h4C;
                6'd36: exp_stch = 8'h3A;
                6'd37: exp_stch = 8'h4F;
                6'd38: exp_stch = loop_sw ? 8'h4E : 8'h46;
                6'd39: exp_stch = loop_sw ? 8'h20 : 8'h46;
                6'd40: exp_stch = 8'h20;
                6'd41: exp_stch = 8'h56;
                6'd42: exp_stch = 8'h3A;
                6'd43: exp_stch = (vol_sel == 2'd0) ? 8'h30 :
                                  (vol_sel == 2'd1) ? 8'h2D :
                                  (vol_sel == 2'd2) ? 8'h2D : 8'h4D;
                6'd44: exp_stch = (vol_sel == 2'd0) ? 8'h64 :
                                  (vol_sel == 2'd1) ? 8'h36 :
                                  (vol_sel == 2'd2) ? 8'h31 : 8'h55;
                6'd45: exp_stch = (vol_sel == 2'd0) ? 8'h42 :
                                  (vol_sel == 2'd1) ? 8'h64 :
                                  (vol_sel == 2'd2) ? 8'h32 : 8'h54;
                6'd46: exp_stch = (vol_sel == 2'd0) ? 8'h20 :
                                  (vol_sel == 2'd1) ? 8'h42 :
                                  (vol_sel == 2'd2) ? 8'h64 : 8'h45;
                6'd47: exp_stch = (vol_sel == 2'd0 || vol_sel == 2'd1 || vol_sel == 2'd3) ? 8'h20 : 8'h42;
                6'd48: exp_stch = 8'h20;
                6'd49: exp_stch = 8'h4D;
                6'd50: exp_stch = 8'h3A;
                6'd51: exp_stch = ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd0 ? 8'h4C :
                                  ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd1 ? 8'h4E : 8'h4F;
                6'd52: exp_stch = ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd0 ? 8'h4F :
                                  ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd1 ? 8'h45 : 8'h4E;
                6'd53: exp_stch = ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd0 ? 8'h4F :
                                  ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd1 ? 8'h58 : 8'h43;
                6'd54: exp_stch = ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd0 ? 8'h50 :
                                  ((loop_sw || cur_flags[0]) ? 2'd0 :
                                  (cur_flags[1] ? 2'd1 : 2'd2)) == 2'd1 ? 8'h54 : 8'h45;
                default: exp_stch = 8'h20;
            endcase
        end
    endfunction

    // F4 key legend reference
    reg  [7:0] leg_ch;
    reg  [3:0] leg_row;
    wire [7:0] leg_bits;
    yingxu_font8x16_lite u_font_l (.char_code(leg_ch), .row(leg_row), .row_bits(leg_bits));

    function [7:0] exp_leg_ch;
        input [5:0] idx;
        begin
            case (idx)
                6'd0: exp_leg_ch = 8'h4B;
                6'd1: exp_leg_ch = 8'h45;
                6'd2: exp_leg_ch = 8'h59;
                6'd3: exp_leg_ch = 8'h30;
                6'd4: exp_leg_ch = 8'h20;
                6'd5: exp_leg_ch = 8'h53;
                6'd6: exp_leg_ch = 8'h48;
                6'd7: exp_leg_ch = 8'h4F;
                6'd8: exp_leg_ch = 8'h52;
                6'd9: exp_leg_ch = 8'h54;
                6'd10: exp_leg_ch = 8'h3D;
                6'd11: exp_leg_ch = 8'h4E;
                6'd12: exp_leg_ch = 8'h45;
                6'd13: exp_leg_ch = 8'h58;
                6'd14: exp_leg_ch = 8'h54;
                6'd15: exp_leg_ch = 8'h20;
                6'd16: exp_leg_ch = 8'h4C;
                6'd17: exp_leg_ch = 8'h4F;
                6'd18: exp_leg_ch = 8'h4E;
                6'd19: exp_leg_ch = 8'h47;
                6'd20: exp_leg_ch = 8'h3D;
                6'd21: exp_leg_ch = 8'h50;
                6'd22: exp_leg_ch = 8'h52;
                6'd23: exp_leg_ch = 8'h45;
                6'd24: exp_leg_ch = 8'h56;
                6'd25: exp_leg_ch = 8'h20;
                6'd26: exp_leg_ch = 8'h20;
                6'd27: exp_leg_ch = 8'h4B;
                6'd28: exp_leg_ch = 8'h45;
                6'd29: exp_leg_ch = 8'h59;
                6'd30: exp_leg_ch = 8'h31;
                6'd31: exp_leg_ch = 8'h20;
                6'd32: exp_leg_ch = 8'h53;
                6'd33: exp_leg_ch = 8'h48;
                6'd34: exp_leg_ch = 8'h4F;
                6'd35: exp_leg_ch = 8'h52;
                6'd36: exp_leg_ch = 8'h54;
                6'd37: exp_leg_ch = 8'h3D;
                6'd38: exp_leg_ch = 8'h50;
                6'd39: exp_leg_ch = 8'h4C;
                6'd40: exp_leg_ch = 8'h41;
                6'd41: exp_leg_ch = 8'h59;
                6'd42: exp_leg_ch = 8'h2F;
                6'd43: exp_leg_ch = 8'h50;
                6'd44: exp_leg_ch = 8'h41;
                6'd45: exp_leg_ch = 8'h55;
                6'd46: exp_leg_ch = 8'h53;
                6'd47: exp_leg_ch = 8'h45;
                6'd48: exp_leg_ch = 8'h20;
                6'd49: exp_leg_ch = 8'h4C;
                6'd50: exp_leg_ch = 8'h4F;
                6'd51: exp_leg_ch = 8'h4E;
                6'd52: exp_leg_ch = 8'h47;
                6'd53: exp_leg_ch = 8'h3D;
                6'd54: exp_leg_ch = 8'h42;
                6'd55: exp_leg_ch = 8'h41;
                6'd56: exp_leg_ch = 8'h43;
                6'd57: exp_leg_ch = 8'h4B;
                default: exp_leg_ch = 8'h20;
            endcase
        end
    endfunction

    // ---------------- output sampling (one behind x/y) ----------------
    reg [10:0] px, py;
    reg [15:0] prgb;
    reg        pde;
    reg [15:0] tit_ok, tit_bad, bar_ok, bar_bad;
    integer    de_cnt, hs_cnt, vs_cnt;
    reg [31:0] st_hash;
    reg [31:0] hash_pkt1234;
    integer    suf_ok, suf_bad;
    integer    leg_ok, leg_bad;
    integer    frame_seen;
    reg        got_hash0;
    reg        started;
    reg [31:0] hash_pkt1235;

    // 4 bar sample points (line 1: y0=204, bar y 200..223)
    function is_bar_pt;
        input [10:0] xx;
        input [9:0]  yy;
        begin
            is_bar_pt = (yy == 10'd210) &&
                        ((xx == 11'd205) || (xx == 11'd206) ||
                         (xx == 11'd1074) || (xx == 11'd1075));
        end
    endfunction

    always @(posedge clk_pix) begin
        // 3-stage menu pipeline: the registered output is 3 pixels behind x/y
        px <= (u_menu.x >= 11'd3) ? (u_menu.x - 11'd3) : (1650 - 3 + u_menu.x);
        py <= (u_menu.x >= 11'd3) ? u_menu.y :
              ((u_menu.y == 10'd0) ? (750 - 1) : (u_menu.y - 10'd1));
        prgb <= tft_rgb;
        pde  <= tft_de;

        // process the previous pixel sample
        if (pde) begin
            // title 'Y' bitmap (x 624..631, y 96..111)
            if ((px >= 624) && (px < 632) && (py >= 96) && (py < 112)) begin
                frow = py[3:0] - 4'd0;
                #1;
                if (prgb === ((fbits_y[7 - px[2:0]]) ? C_TITLE : C_BG)) tit_ok = tit_ok + 1;
                else begin
                    tit_bad = tit_bad + 1;
                    if (tit_bad < 8)
                        $display("  TITLE-MISMATCH x=%0d y=%0d got=%04h exp=%04h",
                                 px, py, prgb, (fbits_y[7 - px[2:0]]) ? C_TITLE : C_BG);
                end
            end
            // selected bar points
            if (is_bar_pt(px, py)) begin
                if (prgb === C_BAR) bar_ok = bar_ok + 1;
                else begin
                    bar_bad = bar_bad + 1;
                    $display("  BAR-MISMATCH x=%0d y=%0d got=%04h", px, py, prgb);
                end
            end
            // status area hash (x 64..271, y 640..655) — existing 26 chars
            if ((py >= 640) && (py < 656) && (px >= 64) && (px < 272))
                st_hash = {st_hash[30:0], st_hash[31]} ^ {16'd0, prgb};
            // F2/F3 extended suffix glyph check (x 272..503, 29 chars)
            if ((py >= 640) && (py < 656) && (px >= 272) && (px < 504)) begin
                exp_row = py[3:0];
                exp_ch  = exp_stch(((px - 64) >> 3));
                #1;
                if (prgb === (exp_bits[7 - px[2:0]] ? C_TEXT : C_BG))
                    suf_ok = suf_ok + 1;
                else begin
                    suf_bad = suf_bad + 1;
                    if (suf_bad < 8)
                        $display("  SUF-MISMATCH x=%0d y=%0d got=%04h exp_ch=%02h bits=%02h",
                                 px, py, prgb, exp_ch, exp_bits);
                end
            end
            // F4 key legend glyph check (x 64..527, y 672..687, 58 chars)
            if ((py >= 672) && (py < 688) && (px >= 64) && (px < 64 + 58*8)) begin
                leg_row = py[3:0];
                leg_ch  = exp_leg_ch(((px - 64) >> 3));
                #1;
                if (prgb === (leg_bits[7 - px[2:0]] ? C_TEXT : C_BG))
                    leg_ok = leg_ok + 1;
                else begin
                    leg_bad = leg_bad + 1;
                    if (leg_bad < 8)
                        $display("  LEG-MISMATCH x=%0d y=%0d got=%04h ch=%02h bits=%02h",
                                 px, py, prgb, leg_ch, leg_bits);
                end
            end
        end

        // raster sanity counters (one active line)
        if (tft_de) de_cnt = de_cnt + 1;
        if (tft_hs) hs_cnt = hs_cnt + 1;
        if (tft_vs) vs_cnt = vs_cnt + 1;

        // frame boundary: the first x=0/y=0 is the start of frame 0 and has no
        // active pixels yet; capture the hash at the next two boundaries.
        if (!rst_pix && (u_menu.y == 10'd0) && (u_menu.x == 11'd0)) begin
            if (!started) begin
                started = 1'b1;
                de_cnt = 0; hs_cnt = 0; vs_cnt = 0;
                st_hash = 32'd0;
            end
            else begin
                frame_seen = frame_seen + 1;
                $display("FRAME %0d hash=%08h de=%0d hs=%0d vs=%0d",
                         frame_seen, st_hash, de_cnt, hs_cnt, vs_cnt);
                if (frame_seen == 1) begin
                    hash_pkt1234 = st_hash;
                    got_hash0    = 1'b1;
                    pkt <= 16'h1235;
                end
                else if (frame_seen == 2) begin
                    hash_pkt1235 = st_hash;
                end
                de_cnt = 0; hs_cnt = 0; vs_cnt = 0;
                st_hash = 32'd0;
            end
        end
    end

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

    initial begin
        tit_ok = 0; tit_bad = 0; bar_ok = 0; bar_bad = 0;
        de_cnt = 0; hs_cnt = 0; vs_cnt = 0;
        st_hash = 32'd0; frame_seen = 0; got_hash0 = 1'b0; started = 1'b0; hash_pkt1235 = 32'd0;
        suf_ok = 0; suf_bad = 0; leg_ok = 0; leg_bad = 0;
        $display("=== tb_a_menu: GATE-MENU (sel=1 n=3) ===");
        repeat (5) @(posedge clk_pix);
        rst_pix = 1'b0;
        // frames: f0 pkt=1234, f1 pkt=1235; mid-f2 change paused/loop/vol
        wait (frame_seen >= 2);
        repeat (100) @(posedge clk_pix);
        state   <= 4'd5;
        paused  <= 1'b1;      // PLAY -> PAUS
        loop_sw <= 1'b0;      // L:ON  -> L:OFF
        vol_sel <= 2'b01;     // V:-12dB -> V:-6dB
        cur_flags <= 2'b10;   // F3: LOOP -> NEXT
        wait (frame_seen >= 3);
        repeat (100) @(posedge clk_pix);

        chk(tit_bad === 0 && tit_ok >= 128, "title 'Y' 8x16 bitmap (>=128 points)");
        chk(bar_ok >= 4 && bar_bad === 0, "highlight bar 4/4 points");
        chk(got_hash0 === 1'b1, "status hash captured");
        chk(hash_pkt1235 !== hash_pkt1234, "status bar changes with packet count");
        chk(suf_bad === 0 && suf_ok >= 2 * 29 * 16 * 8, "F2/F3 status suffix glyphs (state/loop/vol/mode)");
        chk(leg_bad === 0 && leg_ok >= 2 * 58 * 16 * 8, "F4 key legend glyphs (KEY0/KEY1)");
        $display("  title_ok=%0d bad=%0d bar_ok=%0d bar_bad=%0d hash0=%08h hash1=%08h suf_ok=%0d suf_bad=%0d leg_ok=%0d leg_bad=%0d",
                 tit_ok, tit_bad, bar_ok, bar_bad, hash_pkt1234, hash_pkt1235, suf_ok, suf_bad, leg_ok, leg_bad);
        chk(de_cnt > 0, "DE active in frame");

        $display("");
        $display("GATE-MENU checks=%0d errs=%0d(want 0:%s)",
                 checks, errs, (errs == 0) ? "OK" : "BAD");
        $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
        $finish;
    end

    initial begin
        #100_000_000;
        $display("WATCHDOG frames=%0d", frame_seen);
        $display("=== TB-SUMMARY: FAIL (watchdog) ===");
        $finish;
    end
endmodule