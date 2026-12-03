// yx_a_menu.v — A-board 1280x720 / 73.3 MHz menu layer (P7-f f2)
//
// 3-stage pipeline (all stages in the 73.3 MHz pixel domain):
//   S1: raster counters -> line index/row/on, active/hs/vs
//   S2: choose character (title / index / name RAM / status) and bar flags
//   S3: 8x16 font lookup + colour mux + output register
//
// The line geometry uses constant-threshold comparisons and constant
// subtractions only (no variable *28), which keeps S1 shallow. The directory
// names live in a dual-clock 512x8 RAM (write = 50 MHz player, read = pixel
// domain) and are selected in S2.
`timescale 1ns / 1ps
`default_nettype none

module yx_a_menu #(
    parameter integer HACTIVE = 1280,
    parameter integer VACTIVE = 720,
    parameter integer HTOTAL  = 1650,
    parameter integer VTOTAL  = 750,
    parameter integer HFP     = 110,
    parameter integer HSA     = 40,
    parameter integer HBP     = 220,
    parameter integer VFP     = 5,
    parameter integer VSA     = 5,
    parameter integer VBP     = 20
)(
    input  wire        clk_pix,
    input  wire        rst_pix,

    // directory copy (write in the 50 MHz domain)
    input  wire        clk_wr,
    input  wire        wr_en,
    input  wire [8:0]  wr_addr,
    input  wire [7:0]  wr_data,

    // player / status (50 MHz domain, quasi-static)
    input  wire [3:0]  sel,
    input  wire [3:0]  nent,
    input  wire [3:0]  state,
    input  wire [15:0] stat_pkt,
    input  wire [1:0]  stat_mode,
    input  wire [31:0] stat_bytes,
    input  wire [15:0] stat_drop,

    // TFT
    output wire [15:0] tft_rgb,
    output wire        tft_hs,
    output wire        tft_vs,
    output wire        tft_de,
    output wire        tft_bl
);

    localparam [15:0] C_BG    = 16'h0841;
    localparam [15:0] C_BAR   = 16'hF800;
    localparam [15:0] C_TEXT  = 16'hFFFF;
    localparam [15:0] C_TITLE = 16'hFFE0;

    // ---------------- directory copy RAM ----------------
    reg [7:0] nmem [0:511];
    always @(posedge clk_wr)
        if (wr_en) nmem[wr_addr] <= wr_data;

    // ---------------- sync UI inputs ----------------
    reg [3:0]  sel_s1, sel_s2, nent_s1, nent_s2;
    reg [15:0] pkt_s1, pkt_s2, drop_s1, drop_s2;
    reg [1:0]  mode_s1, mode_s2;
    reg [31:0] byt_s1, byt_s2;

    always @(posedge clk_pix) begin
        sel_s1 <= sel;   sel_s2 <= sel_s1;
        nent_s1<= nent;  nent_s2<= nent_s1;
        pkt_s1 <= stat_pkt;  pkt_s2 <= pkt_s1;
        drop_s1<= stat_drop; drop_s2<= drop_s1;
        mode_s1<= stat_mode; mode_s2<= mode_s1;
        byt_s1 <= stat_bytes; byt_s2 <= byt_s1;
    end

    reg [19:0] win;
    reg [7:0]  rate;
    reg [31:0] byt_last;
    always @(posedge clk_pix or posedge rst_pix) begin
        if (rst_pix) begin
            win <= 20'd0; rate <= 8'd0; byt_last <= 32'd0;
        end
        else begin
            win <= win + 20'd1;
            if (win == 20'hFFFFF) begin
                rate     <= (byt_s2 - byt_last) >> 14;
                byt_last <= byt_s2;
            end
        end
    end

    // ---------------- S0: raster counters ----------------
    reg [10:0] x;
    reg [9:0]  y;
    always @(posedge clk_pix or posedge rst_pix) begin
        if (rst_pix) begin
            x <= 11'd0; y <= 10'd0;
        end
        else if (x == HTOTAL - 1) begin
            x <= 11'd0;
            y <= (y == VTOTAL - 1) ? 10'd0 : (y + 10'd1);
        end
        else
            x <= x + 11'd1;
    end

    wire active = (x < HACTIVE) && (y < VACTIVE);
    wire hs_c   = (x >= HACTIVE + HFP) && (x < HACTIVE + HFP + HSA);
    wire vs_c   = (y >= VACTIVE + VFP) && (y < VACTIVE + VFP + VSA);

    wire [3:0] scroll = (nent_s2 > 4'd10 && sel_s2 >= 4'd10) ? (sel_s2 - 4'd9) : 4'd0;

    // line geometry: constant thresholds only (no variable multiply)
    reg [3:0] line_i;
    reg [4:0] line_y;
    reg       line_on;
    always @(*) begin
        line_i = 4'd0; line_y = 5'd0; line_on = 1'b0;
        if      ((y >= 176) && (y < 192)) begin line_i=4'd0; line_y=y-176; line_on=1'b1; end
        else if ((y >= 204) && (y < 220)) begin line_i=4'd1; line_y=y-204; line_on=1'b1; end
        else if ((y >= 232) && (y < 248)) begin line_i=4'd2; line_y=y-232; line_on=1'b1; end
        else if ((y >= 260) && (y < 276)) begin line_i=4'd3; line_y=y-260; line_on=1'b1; end
        else if ((y >= 288) && (y < 304)) begin line_i=4'd4; line_y=y-288; line_on=1'b1; end
        else if ((y >= 316) && (y < 332)) begin line_i=4'd5; line_y=y-316; line_on=1'b1; end
        else if ((y >= 344) && (y < 360)) begin line_i=4'd6; line_y=y-344; line_on=1'b1; end
        else if ((y >= 372) && (y < 388)) begin line_i=4'd7; line_y=y-372; line_on=1'b1; end
        else if ((y >= 400) && (y < 416)) begin line_i=4'd8; line_y=y-400; line_on=1'b1; end
        else if ((y >= 428) && (y < 444)) begin line_i=4'd9; line_y=y-428; line_on=1'b1; end
    end

    // ---------------- S1 registers ----------------
    reg [10:0] x1;
    reg [9:0]  y1;
    reg [3:0]  line_i1;
    reg [4:0]  line_y1;
    reg        line_on1, act1, hs1, vs1;
    reg [3:0]  scroll1;
    always @(posedge clk_pix or posedge rst_pix) begin
        if (rst_pix) begin
            x1 <= 11'd0; y1 <= 10'd0;
            line_i1 <= 4'd0; line_y1 <= 5'd0; line_on1 <= 1'b0;
            act1 <= 1'b0; hs1 <= 1'b0; vs1 <= 1'b0;
            scroll1 <= 4'd0;
        end
        else begin
            x1 <= x; y1 <= y;
            line_i1 <= line_i; line_y1 <= line_y; line_on1 <= line_on;
            act1 <= active; hs1 <= hs_c; vs1 <= vs_c;
            scroll1 <= scroll;
        end
    end

    // ---------------- S2: character / bar selection ----------------
    wire [4:0] entry = {1'b0, scroll1} + {1'b0, line_i1};
    wire       ent_ok = (entry < {1'b0, nent_s2}) && (entry < 5'd15);

    wire [10:0] sx_t = x1 - 11'd624;
    wire [10:0] sx_i = x1 - 11'd208;
    wire [10:0] sx_n = x1 - 11'd240;
    wire [10:0] sx_s = x1 - 11'd64;

    function [7:0] hexch;
        input [3:0] v;
        begin
            hexch = (v < 4'd10) ? (8'h30 + {4'd0, v}) : (8'h41 + {4'd0, v} - 8'd10);
        end
    endfunction

    function [7:0] stch;
        input [4:0] s;
        begin
            case (s)
                5'd0:  stch = 8'h23;
                5'd1:  stch = hexch(pkt_s2[15:12]);
                5'd2:  stch = hexch(pkt_s2[11:8]);
                5'd3:  stch = hexch(pkt_s2[7:4]);
                5'd4:  stch = hexch(pkt_s2[3:0]);
                5'd5:  stch = 8'h20;
                5'd6:  stch = (mode_s2 == 2'd0) ? 8'h43 : ((mode_s2 == 2'd1) ? 8'h44 : 8'h57);
                5'd7:  stch = (mode_s2 == 2'd0) ? 8'h52 : ((mode_s2 == 2'd1) ? 8'h45 : 8'h41);
                5'd8:  stch = (mode_s2 == 2'd0) ? 8'h45 : ((mode_s2 == 2'd1) ? 8'h47 : 8'h49);
                5'd9:  stch = (mode_s2 == 2'd0) ? 8'h44 : ((mode_s2 == 2'd1) ? 8'h52 : 8'h54);
                5'd10: stch = (mode_s2 == 2'd0) ? 8'h49 : ((mode_s2 == 2'd1) ? 8'h41 : 8'h20);
                5'd11: stch = (mode_s2 == 2'd0) ? 8'h54 : ((mode_s2 == 2'd1) ? 8'h44 : 8'h20);
                5'd12: stch = (mode_s2 == 2'd0) ? 8'h20 : ((mode_s2 == 2'd1) ? 8'h45 : 8'h20);
                5'd13: stch = (mode_s2 == 2'd0) ? 8'h20 : ((mode_s2 == 2'd1) ? 8'h44 : 8'h20);
                5'd14: stch = 8'h20;
                5'd15: stch = hexch(rate[7:4]);
                5'd16: stch = hexch(rate[3:0]);
                5'd17: stch = 8'h4D;
                5'd18: stch = 8'h42;
                5'd19: stch = 8'h2F;
                5'd20: stch = 8'h53;
                5'd21: stch = 8'h20;
                5'd22: stch = 8'h44;
                5'd23: stch = 8'h2D;
                5'd24: stch = hexch(drop_s2[7:4]);
                5'd25: stch = hexch(drop_s2[3:0]);
                default: stch = 8'h20;
            endcase
        end
    endfunction

    wire [3:0] nchar = sx_n[6:3];
    wire [8:0] nm_addr = 9'd32 + {entry[3:0], 5'b0} + {5'd0, nchar};
    wire [7:0] nm_byte = nmem[nm_addr];

    reg  [7:0] fch2;
    reg  [3:0] frow2;
    reg  [2:0] fcol2;
    reg        text2, bar2, title2;
    always @(*) begin
        fch2 = 8'h20; frow2 = 4'd0; fcol2 = 3'd0;
        text2 = 1'b0; bar2 = 1'b0; title2 = 1'b0;

        // title "YXV2"
        if ((y1 >= 96) && (y1 < 112) && (x1 >= 624) && (x1 < 656)) begin
            text2 = 1'b1; title2 = 1'b1;
            frow2 = y1[3:0];
            fcol2 = sx_t[2:0];
            case (sx_t[4:3])
                2'd0: fch2 = 8'h59;
                2'd1: fch2 = 8'h58;
                2'd2: fch2 = 8'h56;
                default: fch2 = 8'h32;
            endcase
        end
        // list index digits
        else if (line_on1 && (x1 >= 208) && (x1 < 224)) begin
            text2 = 1'b1;
            frow2 = line_y1[3:0];
            fcol2 = sx_i[2:0];
            fch2  = 8'h20;
            if (ent_ok) begin
                if (!sx_i[3])
                    fch2 = ((entry + 5'd1) >= 5'd10) ? 8'h31 : 8'h30;
                else
                    fch2 = 8'h30 + ((entry + 5'd1) % 5'd10);
            end
        end
        // list name
        else if (line_on1 && (x1 >= 240) && (x1 < 368)) begin
            text2 = 1'b1;
            frow2 = line_y1[3:0];
            fcol2 = sx_n[2:0];
            fch2  = ent_ok ? nm_byte : 8'h20;
        end
        // status line
        else if ((y1 >= 640) && (y1 < 656) && (x1 >= 64) && (x1 < 64 + 26*8)) begin
            text2 = 1'b1;
            frow2 = y1[3:0];
            fcol2 = sx_s[2:0];
            fch2  = stch(sx_s[7:3]);
        end

        // selected-row bar (glyph rows only; no variable y arithmetic)
        bar2 = (x1 >= 200) && (x1 < 1080) && line_on1 &&
               (sel_s2 >= scroll1) && (sel_s2 < scroll1 + 4'd10) &&
               (line_i1 == (sel_s2 - scroll1));
    end

    // ---------------- S2 registers ----------------
    reg [7:0] fch3;
    reg [3:0] frow3;
    reg [2:0] fcol3;
    reg       text3, bar3, title3, act2, hs2, vs2;
    always @(posedge clk_pix or posedge rst_pix) begin
        if (rst_pix) begin
            fch3 <= 8'h20; frow3 <= 4'd0; fcol3 <= 3'd0;
            text3 <= 1'b0; bar3 <= 1'b0; title3 <= 1'b0;
            act2 <= 1'b0; hs2 <= 1'b0; vs2 <= 1'b0;
        end
        else begin
            fch3 <= fch2; frow3 <= frow2; fcol3 <= fcol2;
            text3 <= text2; bar3 <= bar2; title3 <= title2;
            act2 <= act1; hs2 <= hs1; vs2 <= vs1;
        end
    end

    // ---------------- S3: font + colour ----------------
    wire [7:0] fbits;
    yingxu_font8x16_lite u_font (
        .char_code (fch3),
        .row       (frow3),
        .row_bits  (fbits)
    );
    wire glyph = text3 && fbits[7 - fcol3];
    wire [15:0] color = glyph ? (title3 ? C_TITLE : C_TEXT) :
                        (bar3 ? C_BAR : C_BG);

    reg [15:0] rgb_r;
    reg        de_r, hs_r, vs_r;
    always @(posedge clk_pix or posedge rst_pix) begin
        if (rst_pix) begin
            rgb_r <= C_BG; de_r <= 1'b0; hs_r <= 1'b0; vs_r <= 1'b0;
        end
        else begin
            rgb_r <= color;
            de_r  <= act2;
            hs_r  <= hs2;
            vs_r  <= vs2;
        end
    end

    assign tft_rgb = rgb_r;
    assign tft_hs  = hs_r;
    assign tft_vs  = vs_r;
    assign tft_de  = de_r;
    assign tft_bl  = 1'b1;

endmodule

`default_nettype wire