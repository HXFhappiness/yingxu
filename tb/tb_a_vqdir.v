// tb_a_vqdir.v — L1: YXVQ directory parser test (P7-f f1)
//
// Reads the first 512 B of a mk_vqdisk image, writes it into yx_a_vqdir, and
// checks magic/version/entry size/n_entries plus every entry field through the
// combinational read port. Then corrupts the magic and checks that the parser
// raises err=1 with ready still asserted (no hang).
//
// Expected numeric fields are for the exact image built by run_sim.ps1:
//   vp_720_5f.yxv2 (297989 B, 583 sectors, start 3000001)
//   vp_720_2f.yxv2 (156388 B, 306 sectors, start 3000584)
//   vp_320x180_2f.yxv2 (40548 B, 80 sectors, start 3000890)
`timescale 1ns / 1ps

module tb_a_vqdir;
    reg clk = 1'b0;
    always #10 clk = ~clk;              // 50 MHz

    reg rst = 1'b1;

    reg  [7:0] img [0:511];
    reg  [7:0] sec [0:511];
    integer f, n, i;
    reg [255:0] path;

    reg        wr_en   = 1'b0;
    reg [8:0]  wr_addr = 9'd0;
    reg [7:0]  wr_data = 8'd0;
    reg        rd_en   = 1'b0;
    reg [8:0]  rd_addr = 9'd0;
    wire [7:0] rd_data;
    wire ready, magic_ok;
    wire [7:0] ver, ent_size;
    wire [3:0] n_entries;
    wire [1:0] err_code;

    yx_a_vqdir u_dir (
        .clk(clk), .rst(rst),
        .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data), .parse(1'b0),
        .rd_en(rd_en), .rd_addr(rd_addr), .rd_data(rd_data),
        .ready(ready), .magic_ok(magic_ok), .ver(ver),
        .n_entries(n_entries), .ent_size(ent_size), .err_code(err_code)
    );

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

    task wr_sector;
        integer k;
        begin
            for (k = 0; k < 512; k = k + 1) begin
                @(posedge clk);
                wr_en   <= 1'b1;
                wr_addr <= k[8:0];
                wr_data <= sec[k];
            end
            @(posedge clk);
            wr_en <= 1'b0;
        end
    endtask

    reg [31:0] v32;
    reg [15:0] v16;
    integer rb_i, rb_bad;
    reg [7:0] rb_v;

    // BRAM read: one-cycle latency; sample after the clock edge.
    task rd_byte;
        input  [8:0] a;
        output [7:0] d;
        begin
            @(negedge clk);
            rd_en   = 1'b1;
            rd_addr = a;
            @(posedge clk);
            #1 d = rd_data;
            @(negedge clk);
            rd_en   = 1'b0;
        end
    endtask

    task check_entry;
        input [3:0] idx;
        input [31:0] exp_start;
        input [15:0] exp_cnt;
        input [31:0] exp_len;
        input [15:0] exp_flags;
        reg [7:0] rb;
        begin
            // name non-zero and printable
            rd_byte(9'd32 + {idx, 5'b0}, rb);
            chk((rb >= 8'h20) && (rb <= 8'h7E), "entry name[0] printable");
            // start u32
            rd_byte(9'd32 + {idx, 5'b0} + 9'd16, rb); v32[7:0]   = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd17, rb); v32[15:8]  = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd18, rb); v32[23:16] = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd19, rb); v32[31:24] = rb;
            chk(v32 === exp_start, "entry start_sector");
            rd_byte(9'd32 + {idx, 5'b0} + 9'd20, rb); v16[7:0]  = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd21, rb); v16[15:8] = rb;
            chk(v16 === exp_cnt, "entry sector_count = ceil(len/512)");
            rd_byte(9'd32 + {idx, 5'b0} + 9'd22, rb); v16[7:0]  = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd23, rb); v16[15:8] = rb;
            chk(v16 === exp_flags, "entry flags (F3 loop/next)");
            rd_byte(9'd32 + {idx, 5'b0} + 9'd24, rb); v32[7:0]   = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd25, rb); v32[15:8]  = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd26, rb); v32[23:16] = rb;
            rd_byte(9'd32 + {idx, 5'b0} + 9'd27, rb); v32[31:24] = rb;
            chk(v32 === exp_len, "entry byte_len");
        end
    endtask

    initial begin
        $display("=== tb_a_vqdir: L1 YXVQ directory parser ===");
        if (!$value$plusargs("DISK=%s", path)) path = "out/vqdisk_test.img";
        f = $fopen(path, "rb");
        if (f == 0) begin $display("TB-ERR: cannot open %0s", path); $finish; end
        n = $fread(img, f);
        $fclose(f);
        if (n < 512) begin $display("TB-ERR: image too short n=%0d", n); $finish; end
        for (i = 0; i < 512; i = i + 1) sec[i] = img[i];
        $display("TB: image=%0s first512 magic=%c%c%c%c n=%0d ent=%0d",
                 path, sec[0], sec[1], sec[2], sec[3], sec[5], sec[6]);

        rst = 1'b1;
        repeat (5) @(posedge clk);
        rst = 1'b0;
        repeat (2) @(posedge clk);

        wr_sector;
        // parse scans the 7-byte header from the BRAM (1-cycle read each)
        repeat (30) @(posedge clk);
        chk(ready === 1'b1, "ready after 512 B");
        chk(magic_ok === 1'b1, "magic YXVQ ok");
        chk(ver === 8'd1, "version == 1");
        chk(ent_size === 8'd32, "entry size == 32");
        chk(n_entries === 4'd3, "n_entries == 3");
        chk(err_code === 2'd0, "err_code == 0");

        check_entry(4'd0, 32'd3_000_001, 16'd583, 32'd297_989, 16'd1);
        check_entry(4'd1, 32'd3_000_584, 16'd306, 32'd156_388, 16'd2);
        check_entry(4'd2, 32'd3_000_890, 16'd80,  32'd40_548,  16'd0);

        // ---- full 512 B readback from the BRAM: byte-for-byte ----
        rb_bad = 0;
        for (rb_i = 0; rb_i < 512; rb_i = rb_i + 1) begin
            rd_byte(rb_i[8:0], rb_v);
            if (rb_v !== sec[rb_i]) begin
                rb_bad = rb_bad + 1;
                if (rb_bad < 6)
                    $display("  RB-MISMATCH addr=%0d got=%02h exp=%02h",
                             rb_i, rb_v, sec[rb_i]);
            end
        end
        chk(rb_bad === 0, "512 B readback byte-exact");

        // ---- bad magic: rewrite the sector with 'X' at offset 0 ----
        sec[0] = 8'h58;   // 'X'
        wr_sector;
        repeat (30) @(posedge clk);
        chk(ready === 1'b1, "ready still asserts on bad magic (no hang)");
        chk(magic_ok === 1'b0, "bad magic reported");
        chk(err_code === 2'd1, "err_code == 1 (magic)");
        chk(n_entries === 4'd0, "bad magic -> n_entries 0");

        $display("");
        $display("GATE-AVQDIR checks=%0d errs=%0d(want 0:%s)",
                 checks, errs, (errs == 0) ? "OK" : "BAD");
        $display("=== TB-SUMMARY: %s ===", (errs == 0) ? "ALL PASS" : "FAIL");
        $finish;
    end

    initial begin
        #2_000_000;
        $display("WATCHDOG: dir parser did not finish");
        $display("=== TB-SUMMARY: FAIL (watchdog) ===");
        $finish;
    end
endmodule