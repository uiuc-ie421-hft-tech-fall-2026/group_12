`timescale 1ns/1ps
// End-to-end test: dataset UDP bytes -> REAL cme_ingest -> REAL seq_recovery_ctrl ->
// Part 3 engine (through hft_top_book).  Part 4 is absent (fifo ready held high,
// recovery_done never pulsed).  Writes every event the engine accepted from Part 2
// ("E word last") and the final Top-N, for the Python model to check.

// Drives one feed lane from a .mem file following the dataset's schedule.
module lane_drv #(parameter string TAG = "A") (
    input  logic       clk,
    input  logic       rst_n,
    input  logic       ready,
    output logic [7:0] data,
    output logic       valid,
    output logic       last,
    output logic       done
);
    logic [8:0] mem [0:262143];
    integer start_c [0:4095], off_c [0:4095], len_c [0:4095];
    integer n, i, j, cyc, fp, rc, st, of, ln;
    string  memf, planf, k1, k2;
    initial begin
        valid = 0; data = 0; last = 0; done = 0; n = 0; cyc = 0;
        k1 = {"MEM_",  TAG, "=%s"};
        k2 = {"PLAN_", TAG, "=%s"};
        if (!$value$plusargs(k1, memf) || !$value$plusargs(k2, planf)) begin
            $display("lane %s: no plusargs", TAG); $finish;
        end
        fp = $fopen(planf, "r");
        while (!$feof(fp)) begin
            rc = $fscanf(fp, "%d %d %d\n", st, of, ln);
            if (rc == 3) begin start_c[n] = st; off_c[n] = of; len_c[n] = ln; n = n + 1; end
        end
        $fclose(fp);
        if (n > 0) $readmemh(memf, mem);
        wait (rst_n === 1'b1);
        @(posedge clk); #1;
        for (i = 0; i < n; i = i + 1) begin
            while (cyc < start_c[i]) begin @(posedge clk); #1; cyc = cyc + 1; end
            for (j = 0; j < len_c[i]; j = j + 1) begin
                data = mem[off_c[i] + j][7:0]; last = mem[off_c[i] + j][8]; valid = 1;
                do begin @(posedge clk); cyc = cyc + 1; end while (!ready);
                #1 valid = 0; last = 0;
            end
        end
        done = 1;
    end
endmodule

module tb_integ;
    parameter int LEVELS = 32, PW = 64, QW = 40, CW = 16, TOPN = 5, AW = 12, BW = 10;
    localparam int LW = PW + QW + CW;

    logic clk = 0, aresetn = 0;
    always #2.5 clk = ~clk;

    logic [7:0] a_d, b_d; logic a_v, a_l, a_r, b_v, b_l, b_r, a_done, b_done;
    lane_drv #(.TAG("A")) la (.clk(clk), .rst_n(aresetn), .ready(a_r), .data(a_d), .valid(a_v), .last(a_l), .done(a_done));
    lane_drv #(.TAG("B")) lb (.clk(clk), .rst_n(aresetn), .ready(b_r), .data(b_d), .valid(b_v), .last(b_l), .done(b_done));

    logic [255:0] fifo_d; logic fifo_v, fifo_l;
    logic enter_rec, book_valid, kill; logic [31:0] gap_f, gap_l;
    logic [31:0] cfg_sec = 32'd501; logic cfg_filt = 1'b1;
    logic busy, top_valid; logic [7:0] bid_n, ask_n;
    logic [TOPN*LW-1:0] top_bids, top_asks; logic [15:0] bl, al; logic [AW:0] ocnt;
    logic [31:0] last_seq; logic last_v;
    logic f_ovf, f_err, f_full; logic [31:0] c_unk, c_dup, c_stale;
    logic [31:0] st_pk, st_drop, st_susp, st_reord, st_rec, st_late, st_wait, st_inv, st_ffull, st_stall;
    logic [2:0] dbg;

    hft_top_book #(.LEVELS(LEVELS), .PW(PW), .QW(QW), .CW(CW), .TOPN(TOPN), .AW(AW), .BW(BW)) dut (
        .aclk(clk), .aresetn(aresetn),
        .s_axis_a_tdata(a_d), .s_axis_a_tvalid(a_v), .s_axis_a_tlast(a_l), .s_axis_a_tready(a_r),
        .s_axis_b_tdata(b_d), .s_axis_b_tvalid(b_v), .s_axis_b_tlast(b_l), .s_axis_b_tready(b_r),
        .m_axis_fifo_tdata(fifo_d), .m_axis_fifo_tvalid(fifo_v), .m_axis_fifo_tlast(fifo_l),
        .m_axis_fifo_tready(1'b1),
        .enter_recovery(enter_rec), .gap_first_seq(gap_f), .gap_last_seq(gap_l),
        .recovery_done(1'b0), .resume_seq(32'd0),
        .cfg_wait_window(32'd200), .cfg_kill_on_suspect(1'b0),
        .book_valid(book_valid), .kill_quotes(kill),
        .stat_pkts_active(st_pk), .stat_drop_old(st_drop), .stat_gap_suspects(st_susp),
        .stat_reorder_resolved(st_reord), .stat_recoveries(st_rec), .stat_late_fill(st_late),
        .stat_wait_cycles(st_wait), .stat_invalid_cycles(st_inv), .stat_fifo_full_cycles(st_ffull),
        .stat_input_stall_cycles(st_stall), .dbg_state(dbg),
        .cfg_security_id(cfg_sec), .cfg_filter_en(cfg_filt),
        .rec_ctl_valid(1'b0), .rec_ctl_ready(), .rec_ctl_op(1'b0), .rec_ctl_seq(32'd0),
        .rec_snap_valid(1'b0), .rec_snap_ready(), .rec_snap_oid(64'd0), .rec_snap_side(1'b0),
        .rec_snap_price('0), .rec_snap_qty(32'd0), .rec_snap_instr(32'd0),
        .s_axis_replay_tdata(256'd0), .s_axis_replay_tvalid(1'b0), .s_axis_replay_tlast(1'b0),
        .s_axis_replay_tready(),
        .switch_req(1'b0), .switch_done(), .switch_reject(), .top_view_recovery(1'b0),
        .busy(busy), .top_valid(top_valid), .top_bid_n(bid_n), .top_ask_n(ask_n),
        .top_bids(top_bids), .top_asks(top_asks), .bid_levels(bl), .ask_levels(al),
        .order_count(ocnt), .active_last_seq(last_seq), .active_seq_valid(last_v),
        .flag_lvl_ovf(f_ovf), .flag_lvl_err(f_err), .flag_tbl_full(f_full),
        .cnt_unknown(c_unk), .cnt_dup_add(c_dup), .cnt_stale(c_stale));

    // log every event the engine accepts from Part 2
    integer fo, n_ev = 0, n_rec = 0, stall_cycles = 0;
    always @(posedge clk) if (aresetn) begin
        if (dut.act_tvalid && dut.act_tready) begin
            $fwrite(fo, "E %064x %0d\n", dut.act_tdata, dut.act_tlast); n_ev = n_ev + 1;
        end
        if (enter_rec) n_rec = n_rec + 1;
        if (dut.act_tvalid && !dut.act_tready) stall_cycles = stall_cycles + 1;
    end

    // quiet detector: nothing moving for 3000 cycles after both lanes finished
    integer quiet = 0, total = 0;
    always @(posedge clk) if (aresetn) begin
        total = total + 1;
        if (a_done && b_done && !busy && !dut.act_tvalid && !a_v && !b_v) quiet = quiet + 1; else quiet = 0;
    end

    string outf;
    integer i;
    logic [LW-1:0] lvl; logic signed [63:0] ls;
    initial begin
        if (!$value$plusargs("OUT=%s", outf)) begin $display("need +OUT"); $finish; end
        void'($value$plusargs("INSTR=%d", cfg_sec));
        void'($value$plusargs("FILTER=%d", cfg_filt));
        fo = $fopen(outf, "w");
        repeat (5) @(posedge clk);
        #1 aresetn = 1;
        wait (quiet >= 3000 || total > 4000000);
        $fwrite(fo, "K %0d\n", book_valid);
        $fwrite(fo, "M recoveries=%0d wait_cycles=%0d stall_cycles=%0d input_stall=%0d events=%0d timeout=%0d\n",
                n_rec, st_wait, stall_cycles, st_stall, n_ev, (total > 4000000));
        ls = last_v ? $signed({32'd0, last_seq}) : -64'sd1;
        $fwrite(fo, "D 0 %0d %0d %0d %0d", top_valid, ls, bid_n, ask_n);
        for (i = 0; i < bid_n; i = i + 1) begin
            lvl = top_bids[i*LW +: LW];
            $fwrite(fo, " %0d %0d %0d", $signed(lvl[PW-1:0]), lvl[PW +: QW], lvl[PW+QW +: CW]);
        end
        for (i = 0; i < ask_n; i = i + 1) begin
            lvl = top_asks[i*LW +: LW];
            $fwrite(fo, " %0d %0d %0d", $signed(lvl[PW-1:0]), lvl[PW +: QW], lvl[PW+QW +: CW]);
        end
        $fwrite(fo, "\n");
        $fwrite(fo, "F 0 %0d %0d %0d %0d %0d %0d %0d %0d %0d\n", f_ovf, f_err, f_full, c_unk, c_dup, c_stale, ocnt, bl, al);
        $fclose(fo);
        $finish;
    end
endmodule
