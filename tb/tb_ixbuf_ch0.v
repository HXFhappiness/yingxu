`timescale 1ns/1ps
// tb_ixbuf_ch0.v — P7-g2a minimal RED test for yx_vp_ixbuf frame_done association.
// Scenario A: frame 0 DELTA COPY is still running; frame 1 (DELTA ch=0) is announced
// and its frame_done arrives BEFORE frame 1's own COPY starts.  The next frame's
// patches (frame 2) must not leak into frame 1's index window.
// Scenario C: a pending frame's frame_done arrives on the PH_SWAP cycle itself;
// it must still be inherited by that frame's COPY.
module tb_ixbuf_ch0;
    localparam NB = 128;
    localparam AW = 17;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    reg         ix_we = 0;
    reg  [16:0] ix_blk = 0;
    reg  [9:0]  ix_idx = 0;
    wire        ix_rdy;
    reg         frame_done = 0, frame_started = 0, frame_kind = 0;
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

    yx_vp_ixbuf #(.NB(NB), .AW(AW)) u_dut (
        .clk(clk), .rst_n(rst_n),
        .ix_we(ix_we), .ix_blk(ix_blk), .ix_idx(ix_idx), .ix_rdy(ix_rdy),
        .frame_done(frame_done), .frame_started(frame_started), .frame_kind(frame_kind),
        .wr_valid(wr_valid), .wr_addr(wr_addr), .wr_data(wr_data), .wr_gnt(wr_gnt),
        .cp_rd(cp_rd), .cp_addr(cp_addr), .cp_dvld(cp_dvld), .cp_data(cp_data),
        .swap_done(swap_done), .commit_no(commit_no), .act_base(act_base),
        .rendered_no(rendered_no)
    );

    reg [15:0] mem [0:2*NB-1];
    integer i, errors = 0, t = 0;
    integer cp_cnt = 0;
    reg [15:0] expw;
    reg [AW-1:0] base1 = 0, basec = 0;
    localparam CP_LAT = 3;

    // SDRAM write side
    always @(posedge clk) if (wr_valid && wr_gnt) mem[wr_addr] <= wr_data;

    // SDRAM read side: level cp_rd, 1-cycle dvld after CP_LAT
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

    task pulse_started;
        input kind;
        begin
            @(posedge clk); frame_started <= 1'b1; frame_kind <= kind;
            @(posedge clk); frame_started <= 1'b0;
        end
    endtask

    task pulse_done;
        begin
            @(posedge clk); frame_done <= 1'b1;
            @(posedge clk); frame_done <= 1'b0;
        end
    endtask

    task patch;
        input [16:0] blk;
        input [9:0] idx;
        begin
            while (!ix_rdy) @(posedge clk);
            ix_we <= 1'b1; ix_blk <= blk; ix_idx <= idx;
            @(posedge clk); ix_we <= 1'b0;
        end
    endtask

    initial begin
        for (i = 0; i < 2*NB; i = i + 1) mem[i] = 16'd0;
        repeat (5) @(posedge clk);
        rst_n = 1; repeat (5) @(posedge clk);

        // frame 0: DELTA with one patch, long COPY
        pulse_started(1'b1);
        patch(17'd0, 10'h111);
        repeat (20) @(posedge clk);
        pulse_done;                       // frame 0 done; cp_fd=1, copy continues

        // frame 1: DELTA ch=0, announced while frame 0 COPY runs; its done is
        // consumed by frame 0's PH_COPY (the suspected bug).
        while (u_dut.cp_i < NB/2) @(posedge clk);
        pulse_started(1'b1);
        repeat (10) @(posedge clk);
        pulse_done;

        // wait for frame 0 commit / frame 1 COPY start
        @(posedge swap_done);
        repeat (2) @(posedge clk);
        base1 = u_dut.dst_base;         // frame 1 target buffer
        $display("TB: frame0 committed cp_i=%0d phase=%0d pend=%0d base1=%0d",
                 u_dut.cp_i, u_dut.phase, u_dut.pend_v, base1);
        // frame 2 announced during frame 1 COPY; its patches must not be
        // merged into frame 1's window.
        pulse_started(1'b1);
        patch(17'd5, 10'h222);
        patch(17'd10, 10'h333);
        pulse_done;

        wait (commit_no == 16'd1);      // frame 1 committed
        repeat (20) @(posedge clk);
        $display("TB: frame1 committed base=%0d cp_i=%0d phase=%0d",
                 base1, u_dut.cp_i, u_dut.phase);
        // frame 1 must equal frame 0's buffer (ch=0): block0=0x111, others 0
        for (i = 0; i < NB; i = i + 1) begin
            if (i == 0) begin
                if (mem[base1 + i] !== 16'h111) begin
                    errors = errors + 1;
                    $display("IXBUF-CH0-ERR i=%0d got=%04h want=0111", i, mem[base1+i]);
                end
            end else if (mem[base1 + i] !== 16'h0000) begin
                errors = errors + 1;
                if (errors <= 8)
                    $display("IXBUF-CH0-ERR i=%0d got=%04h want=0000", i, mem[base1+i]);
            end
        end

        // ---- scenario C: the pending frame's done arrives in the SWAP cycle ----
        // Start from a quiescent state: frame 2 (announced in scenario A) must have
        // been committed on its own (commit 2).
        t = 0;
        while (commit_no !== 16'd2 && t < 20000) begin @(posedge clk); t = t + 1; end
        if (commit_no !== 16'd2) begin
            errors = errors + 1;
            $display("IXBUF-CH0-ERR scenarioC: frame2 never committed (phase=%0d cp_i=%0d cp_fd=%0d)",
                     u_dut.phase, u_dut.cp_i, u_dut.cp_fd);
        end else begin
            // frame 3 (DELTA, one patch) in READY; frame 4 (ch=0) is announced during
            // frame 3's COPY; frame 4's done is driven exactly on the edge that runs
            // PH_SWAP.  It must be inherited by frame 4's COPY (cp_fd=1), otherwise
            // frame 4's COPY waits for a done that never comes.
            pulse_started(1'b1);
            patch(17'd7, 10'h2aa);
            repeat (20) @(posedge clk);
            pulse_done;                                   // frame 3 done, COPY continues
            pulse_started(1'b1);                          // frame 4 pending
            #1;                                           // announce edge's NBAs have landed
            if (u_dut.pend_v !== 1'b1 || u_dut.phase !== 3'd1) begin
                errors = errors + 1;
                $display("IXBUF-CH0-ERR scenarioC: frame4 not pending (phase=%0d pend=%0d)",
                         u_dut.phase, u_dut.pend_v);
            end
            wait (u_dut.phase == 3'd4);                   // DRAIN -> SWAP has taken effect
            frame_done <= 1'b1;                           // sampled by the SWAP-cycle edge
            @(posedge clk); frame_done <= 1'b0;
            t = 0;                                           // commits 0..2 are f0..f2
            while (commit_no !== 16'd4 && t < 20000) begin @(posedge clk); t = t + 1; end
            if (commit_no !== 16'd4) begin
                errors = errors + 1;
                $display("IXBUF-CH0-ERR scenarioC: frame4 never committed (phase=%0d cp_i=%0d cp_fd=%0d)",
                         u_dut.phase, u_dut.cp_i, u_dut.cp_fd);
            end else begin
                repeat (20) @(posedge clk);
                basec = u_dut.act_base;                   // frame 4's buffer
                // frame 4 == frame 3 (ch=0): inherited content, no extras
                for (i = 0; i < NB; i = i + 1) begin
                    if (i == 0)       expw = 16'h111;
                    else if (i == 5)  expw = 16'h222;
                    else if (i == 7)  expw = 16'h2aa;
                    else if (i == 10) expw = 16'h333;
                    else              expw = 16'h0000;
                    if (mem[basec + i] !== expw) begin
                        errors = errors + 1;
                        if (errors <= 12)
                            $display("IXBUF-CH0-ERR scenarioC i=%0d got=%04h want=%04h",
                                     i, mem[basec + i], expw);
                    end
                end
            end
        end
        if (errors == 0) $display("=== TB-IXBUF-CH0: PASS ===");
        else             $display("=== TB-IXBUF-CH0: FAIL errors=%0d ===", errors);
        $finish;
    end
endmodule
