// yx_a_key_ctrl.v — A-board key debounce + short/long classification (P7-f f2)
//
// key_remove_shakes already produces one clean pulse after the key has been
// low for ~2 ms. This wrapper turns that pulse into either a short event
// (release before LONG_CYC) or a long event (still held at LONG_CYC), without
// using $time (counters only, as required for synthesis).
//
// Mapping (physical buttons are active-low; the board has only KEY0/KEY1,
// KEY2 is the reset pin):
//   KEY0 (key_0) short -> key_next    KEY0 long -> key_prev
//   KEY1 (key_1) short -> key1_short  KEY1 long -> key_back
// There is no dedicated Enter/Play button. The top maps KEY1 short to the
// logical key_enter pulse in MENU and to key_play_pause in PLAY.
// DIP switches read 0 when ON: sw0 ON -> loop, sw1 ON -> force DEGRADED.
`timescale 1ns / 1ps
`default_nettype none

module yx_a_key_one #(
    parameter integer LONG_CYC = 25_000_000,   // 500 ms @ 50 MHz
    parameter integer REL_CYC  = 20_000        // 0.4 ms release debounce
)(
    input  wire clk,
    input  wire rst_n,
    input  wire raw,          // active-low button
    input  wire press,        // one-cycle pulse from key_remove_shakes
    output reg  short_p,
    output reg  long_p
);

    reg [1:0]  sync;
    always @(posedge clk) sync <= {sync[0], raw};
    wire held = ~sync[1];

    reg        armed, long_done;
    reg [25:0] hold_cnt, rel_cnt;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            armed     <= 1'b0;
            long_done <= 1'b0;
            hold_cnt  <= 26'd0;
            rel_cnt   <= 26'd0;
            short_p   <= 1'b0;
            long_p    <= 1'b0;
        end
        else begin
            short_p <= 1'b0;
            long_p  <= 1'b0;

            if (press) begin
                armed     <= 1'b1;
                long_done <= 1'b0;
                hold_cnt  <= 26'd0;
                rel_cnt   <= 26'd0;
            end
            else if (armed) begin
                if (!long_done) begin
                    if (held) begin
                        rel_cnt <= 26'd0;
                        if (hold_cnt >= LONG_CYC) begin
                            long_p    <= 1'b1;
                            long_done <= 1'b1;
                        end
                        else
                            hold_cnt <= hold_cnt + 26'd1;
                    end
                    else begin
                        if (rel_cnt >= REL_CYC) begin
                            short_p <= 1'b1;
                            armed   <= 1'b0;
                            rel_cnt <= 26'd0;
                        end
                        else
                            rel_cnt <= rel_cnt + 26'd1;
                    end
                end
                else begin
                    if (!held) begin
                        if (rel_cnt >= REL_CYC) begin
                            armed   <= 1'b0;
                            rel_cnt <= 26'd0;
                        end
                        else
                            rel_cnt <= rel_cnt + 26'd1;
                    end
                    else
                        rel_cnt <= 26'd0;
                end
            end
        end
    end

endmodule

module yx_a_key_ctrl #(
    parameter integer LONG_CYC = 25_000_000,
    parameter integer REL_CYC  = 20_000
)(
    input  wire clk,
    input  wire rst_n,

    input  wire key0,
    input  wire key1,
    input  wire sw0,
    input  wire sw1,

    output wire key_next,
    output wire key_prev,
    output wire key1_short,
    output wire key_back,
    output wire sw_loop,
    output wire force_deg
);

    wire p0, p1;
    key_remove_shakes u_deb0 (
        .I_clk(clk), .I_rst_n(rst_n), .I_key_in(key0), .O_key_trig_out(p0)
    );
    key_remove_shakes u_deb1 (
        .I_clk(clk), .I_rst_n(rst_n), .I_key_in(key1), .O_key_trig_out(p1)
    );

    wire s0, l0, s1, l1;
    yx_a_key_one #(.LONG_CYC(LONG_CYC), .REL_CYC(REL_CYC)) u_ch0 (
        .clk(clk), .rst_n(rst_n), .raw(key0), .press(p0),
        .short_p(s0), .long_p(l0)
    );
    yx_a_key_one #(.LONG_CYC(LONG_CYC), .REL_CYC(REL_CYC)) u_ch1 (
        .clk(clk), .rst_n(rst_n), .raw(key1), .press(p1),
        .short_p(s1), .long_p(l1)
    );

    assign key_next  = s0;
    assign key_prev  = l0;
    assign key1_short= s1;
    assign key_back  = l1;
    assign sw_loop   = ~sw0;    // DIP ON = 0
    assign force_deg = ~sw1;

endmodule

`default_nettype wire