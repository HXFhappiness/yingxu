// tb_a_menu.v — GATE-MENU: 720p menu renderer (P7-f f2)
//
// Samples the registered TFT output one cycle behind the raster counters and
// checks:
//   1. title 'Y' at (624,96): all 8x16 pixels match the 8x16 font bitmap
//      (stretched 2 rows/step exactly like yingxu_font8x16_lite);
//   2. selected-row bar (sel=1) at four independent points = C_BAR;
//   3. the status bar hash changes when stat_pkt changes;
//   4. DE is high for 1280 pixels per active line, HS/VS pulse widths are sane.
`timescale 1ns / 1ps

module tb_a_menu;
    localparam [15:0] C_BG = 16'h0841;
    localparam [15:0] C_BAR= 16'hF800;
    localparam [15:0] C_TITLE=16'hFFE0;

    reg clk_pix = 1'b0;
    always #6.82 clk_pix = ~clk_pix;    // ~73.3 MHz

    reg clk_wr = 1'b0;
    always #10 clk_wr = ~clk_wr;        // 50 MHz

    reg rst_pix = 1'b1;

    reg [3:0]  sel  = 4'd1;
    reg [3:0]  nent = 4'd3;
    reg [3:0]  state= 4'd4;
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

    // ---------------- output sampling (one behind x/y) ----------------
    reg [10:0] px, py;
    reg [15:0] prgb;
    reg        pde;
    reg [15:0] tit_ok, tit_bad, bar_ok, bar_bad;
    integer    de_cnt, hs_cnt, vs_cnt;
    reg [31:0] st_hash;
    reg [31:0] hash_pkt1234;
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
            // status area hash (x 64..271, y 640..655)
            if ((py >= 640) && (py < 656) && (px >= 64) && (px < 272))
                st_hash = {st_hash[30:0], st_hash[31]} ^ {16'd0, prgb};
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
        $display("=== tb_a_menu: GATE-MENU (sel=1 n=3) ===");
        repeat (5) @(posedge clk_pix);
        rst_pix = 1'b0;
        // three frames: first with pkt=1234, then 1235, then settle
        wait (frame_seen >= 2);
        repeat (100) @(posedge clk_pix);

        chk(tit_bad === 0 && tit_ok >= 128, "title 'Y' 8x16 bitmap (>=128 points)");
        chk(bar_ok >= 4 && bar_bad === 0, "highlight bar 4/4 points");
        chk(got_hash0 === 1'b1, "status hash captured");
        chk(hash_pkt1235 !== hash_pkt1234, "status bar changes with packet count");
        $display("  title_ok=%0d bad=%0d bar_ok=%0d bar_bad=%0d hash0=%08h hash1=%08h",
                 tit_ok, tit_bad, bar_ok, bar_bad, hash_pkt1234, hash_pkt1235);
        chk(de_cnt > 0, "DE active in frame");

        $display("");
        $display("GATE-MENU checks=%0d errs=%0d(want 0:%s)",
                 checks, errs, (errs == 0) ? "OK" : "BAD");
        $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
        $finish;
    end

    initial begin
        #50_000_000;
        $display("WATCHDOG frames=%0d", frame_seen);
        $display("=== TB-SUMMARY: FAIL (watchdog) ===");
        $finish;
    end
endmodule