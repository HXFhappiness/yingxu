`timescale 1ns/1ps
// tb_ixdec_ixbuf.v — P7-g2a minimal RED test for the f7 frame-boundary loss.
// yx_vp_ixbuf alone cannot reproduce it; the decoder has to be in the loop:
//   frame 0's DELTA COPY is still running (slow cp port) while the decoder
//   finishes frame 1 and frame 2 (both DELTA ch=0: no patches, so the skid never
//   backpressures).  The decoder announces both during frame 0's PH_COPY; the
//   single pend slot of yx_vp_ixbuf is overwritten by the newer announce and a
//   whole frame is committed nowhere — the f7 loss seen in a_soak_10.
// Expected: every announced frame is committed exactly once, in order, with its
// own patches (f1 == f0 == f2; f3 = f2 + its 2 patches).
module tb_ixdec_ixbuf;
    localparam W = 512, H = 16, CBSIZE = 1024;
    localparam BW = W/4, BH = H/4, NB = BW*BH, MB = (NB + 7) / 8;   // 128*4 = 512, 64
    localparam AW = 10;
    localparam CP_LAT = 20;        // slow copy port: one COPY >> one DELTA decode

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    // ---- byte-stream source: valid/ready, current byte held while ready=0 ----
    reg [7:0] sbytes [0:8191];
    integer slen = 0, sp = 0;
    wire       s_valid = (sp < slen);
    wire [7:0] s_data  = sbytes[sp];
    wire       s_ready;
    always @(posedge clk) if (rst_n && s_valid && s_ready) sp <= sp + 1;

    wire        ix_we;
    wire [16:0] ix_blk;
    wire [9:0]  ix_idx;
    wire        ix_rdy;
    wire        frame_done, frame_key, frame_started, frame_kind;
    wire [15:0] frame_no;

    yx_vp_ixdec #(.W(W), .H(H), .CBSIZE(CBSIZE)) u_ixdec (
        .clk(clk), .rst_n(rst_n),
        .stream_valid(s_valid), .stream_data(s_data), .stream_ready(s_ready),
        .ix_we(ix_we), .ix_blk(ix_blk), .ix_idx(ix_idx), .ix_rdy(ix_rdy),
        .stream_reset(1'b0),
        .frame_done(frame_done), .frame_key(frame_key), .frame_no(frame_no),
        .frame_started(frame_started), .frame_kind(frame_kind)
    );

    wire        wr_valid;
    wire [AW-1:0] wr_addr;
    wire [15:0]  wr_data;
    wire        wr_gnt = 1'b1;
    wire        cp_rd;
    wire [AW-1:0] cp_addr;
    reg         cp_dvld = 0;
    reg  [15:0] cp_data = 0;
    wire        swap_done;
    wire [15:0] commit_no;
    wire [AW-1:0] act_base;
    reg  [15:0] rendered_no = 16'hffff;

    yx_vp_ixbuf #(.NB(NB), .AW(AW)) u_ixbuf (
        .clk(clk), .rst_n(rst_n),
        .ix_we(ix_we), .ix_blk(ix_blk), .ix_idx(ix_idx), .ix_rdy(ix_rdy),
        .frame_done(frame_done), .frame_started(frame_started), .frame_kind(frame_kind),
        .wr_valid(wr_valid), .wr_addr(wr_addr), .wr_data(wr_data), .wr_gnt(wr_gnt),
        .cp_rd(cp_rd), .cp_addr(cp_addr), .cp_dvld(cp_dvld), .cp_data(cp_data),
        .swap_done(swap_done), .commit_no(commit_no), .act_base(act_base),
        .rendered_no(rendered_no)
    );

    reg [15:0] mem [0:2*NB-1];
    integer i, c, errors = 0;
    integer cp_cnt = 0;
    integer chg [0:7];
    reg [9:0] cidx [0:7];
    integer k, b;

    // SDRAM write side
    always @(posedge clk) if (wr_valid && wr_gnt) mem[wr_addr] <= wr_data;

    // SDRAM read side: level cp_rd, dvld after CP_LAT
    always @(posedge clk) begin
        cp_dvld <= 1'b0;
        if (!cp_rd) cp_cnt <= 0;
        else if (cp_cnt < CP_LAT-1) cp_cnt <= cp_cnt + 1;
        else begin
            cp_dvld <= 1'b1;
            cp_data <= mem[cp_addr];
        end
    end

    // renderer releases a buffer some cycles after commit
    reg [15:0] rel_no = 16'hffff;
    integer rel_cnt = 0;
    always @(posedge clk) begin
        if (swap_done) begin
            rel_no <= commit_no;
            rel_cnt <= 100;
        end else if (rel_cnt != 0) begin
            rel_cnt <= rel_cnt - 1;
            if (rel_cnt == 1) rendered_no <= rel_no;
        end
    end

    always @(posedge clk) if (rst_n) begin
        if (frame_started)
            $display("TRC-STRT t=%0t fno=%0d kind=%0d commit=%0d ixph=%0d pend=%0d cfd=%0d cpi=%0d",
                     $time, frame_no, frame_kind, commit_no, u_ixbuf.phase,
                     u_ixbuf.pend_v, u_ixbuf.cp_fd, u_ixbuf.cp_i);
        if (frame_done)
            $display("TRC-DONE t=%0t fno=%0d commit=%0d ixph=%0d pend=%0d cfd=%0d cpi=%0d",
                     $time, frame_no, commit_no, u_ixbuf.phase,
                     u_ixbuf.pend_v, u_ixbuf.cp_fd, u_ixbuf.cp_i);
        if (swap_done)
            $display("TRC-SWAP t=%0t commit=%0d base=%0d", $time, commit_no, act_base);
    end

    task putb;
        input [7:0] d;
        begin sbytes[slen] = d; slen = slen + 1; end
    endtask

    // DELTA frame: kind, changed(u24), rsv, bitmap (block 8m+i -> byte m bit(7-i)),
    // then lo/hi index per changed block in ascending block order
    task frame_delta;
        input integer n;
        begin
            putb(8'h01);
            putb(n[7:0]); putb(8'h00); putb(8'h00);
            putb(8'h00);
            for (b = 0; b < MB; b = b + 1) sbytes[slen + b] = 8'h00;
            for (k = 0; k < n; k = k + 1) begin
                b = chg[k];
                sbytes[slen + (b >> 3)] = sbytes[slen + (b >> 3)] | (8'h80 >> (b & 7));
            end
            slen = slen + MB;
            for (k = 0; k < n; k = k + 1) begin
                putb(cidx[k][7:0]);                     // lo first, then hi (YXV2 order)
                putb({6'b0, cidx[k][9:8]});
            end
        end
    endtask

    task wait_commit;
        input integer cn;
        integer t;
        begin : wt
            t = 0;
            while (commit_no !== cn[15:0]) begin
                @(posedge clk);
                t = t + 1;
                if (t > 300000) begin
                    $display("IXDEC-IXBUF-ERR timeout: want commit=%0d but commits=%0d dec_frames=%0d ixph=%0d cp_i=%0d cp_fd=%0d bytes=%0d/%0d",
                             cn, commit_no, frame_no, u_ixbuf.phase, u_ixbuf.cp_i,
                             u_ixbuf.cp_fd, sp, slen);
                    $display("=== TB-IXDEC-IXBUF: FAIL (frame skipped) ===");
                    $finish;
                end
            end
        end
    endtask

    // window just committed by frame cn: f3 adds blocks 5/10 on top of f0's block 3
    task check_window;
        input integer base;
        input integer cn;
        integer wi;
        reg [15:0] want;
        begin
            for (wi = 0; wi < NB; wi = wi + 1) begin
                want = 16'h0000;
                if (wi == 3) want = 16'h0111;
                if (cn == 3 && wi == 5)  want = 16'h0222;
                if (cn == 3 && wi == 10) want = 16'h0333;
                if (mem[base + wi] !== want) begin
                    errors = errors + 1;
                    if (errors <= 12)
                        $display("IXDEC-IXBUF-ERR frame=%0d base=%0d i=%0d got=%04h want=%04h",
                                 cn, base, wi, mem[base + wi], want);
                end
            end
        end
    endtask

    initial begin
        for (i = 0; i < 2*NB; i = i + 1) mem[i] = 16'd0;

        chg[0] = 3;   cidx[0] = 10'h111;
        frame_delta(1);                      // f0: DELTA, block 3 -> 0x111
        frame_delta(0);                      // f1: DELTA ch=0
        frame_delta(0);                      // f2: DELTA ch=0
        chg[0] = 5;   cidx[0] = 10'h222;
        chg[1] = 10;  cidx[1] = 10'h333;
        frame_delta(2);                      // f3: DELTA, blocks 5/10
        $display("TB: stream bytes=%0d NB=%0d MB=%0d", slen, NB, MB);

        repeat (5) @(posedge clk);
        rst_n = 1; repeat (5) @(posedge clk);

        for (c = 0; c < 4; c = c + 1) begin
            wait_commit(c);
            repeat (4) @(posedge clk);
            check_window(act_base, c);
        end
        if (frame_no !== 16'd4) begin
            errors = errors + 1;
            $display("IXDEC-IXBUF-ERR dec_frames=%0d want=4", frame_no);
        end
        if (u_ixbuf.cp_err != 0) begin
            errors = errors + 1;
            $display("IXDEC-IXBUF-ERR cp_err=%0d", u_ixbuf.cp_err);
        end
        if (errors == 0) $display("=== TB-IXDEC-IXBUF: PASS ===");
        else             $display("=== TB-IXDEC-IXBUF: FAIL errors=%0d ===", errors);
        $finish;
    end
endmodule
