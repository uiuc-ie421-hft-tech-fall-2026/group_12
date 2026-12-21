`timescale 1ns/1ps

// Script-driven testbench for order_book_engine (and thereby order_book).
//
//   vvp sim +SCRIPT=cmds.txt +OUT=dut.txt [+INSTR=501] [+FILTER=1] [+GAP=3]
//
// Command file (one command per line, values hex unless noted):
//   E <data256> <last>                       event -> ACTIVE book
//   R <data256> <last>                       event -> RECOVERY book (replay)
//   B <seq>                                  snapshot BEGIN(seq) on recovery book
//   O <oid> <side> <price64> <qty> <instr>   snapshot record on recovery book
//   N <seq>                                  snapshot END(seq)
//   W                                        switch roles (prints "W done"/"W reject")
//   V <0|1>                                  1 = top-N view shows the recovery book
//   K <0|1>                                  book_valid_in
//   D <tag>                                  dump top-N of the viewed book
//   F <tag>                                  dump flags/counters of the viewed book
module tb_engine;
    parameter int LEVELS     = 32;
    parameter int TOPN       = 5;
    parameter int AW         = 12;
    parameter int BW         = 10;
    parameter int PW         = 64;
    parameter int QW         = 40;
    parameter int CW         = 16;
    parameter bit DROP_STALE = 1'b1;

    localparam int LW = PW + QW + CW;
    localparam int TW = TOPN * LW;

    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic aresetn = 1'b0;

    logic [31:0]  cfg_security_id = 32'd501;
    logic         cfg_filter_en   = 1'b1;

    logic [255:0] act_data = '0;
    logic         act_valid = 1'b0, act_last = 1'b0;
    wire          act_ready;

    logic         ctl_valid = 1'b0, ctl_op = 1'b0;
    wire          ctl_ready;
    logic [31:0]  ctl_seq = '0;

    logic         snap_valid = 1'b0, snap_side = 1'b0;
    wire          snap_ready;
    logic [63:0]  snap_oid = '0;
    logic [PW-1:0] snap_price = '0;
    logic [31:0]  snap_qty = '0, snap_instr = '0;

    logic [255:0] rep_data = '0;
    logic         rep_valid = 1'b0, rep_last = 1'b0;
    wire          rep_ready;

    logic         switch_req = 1'b0;
    wire          switch_done, switch_reject;
    logic         book_valid_in = 1'b1;
    logic         view_rec = 1'b0;

    wire          busy, active_book_id;
    wire [31:0]   active_last_seq, recovery_last_seq;
    wire          active_seq_valid, recovery_seq_valid;
    wire          top_valid;
    wire [7:0]    top_bid_n, top_ask_n;
    wire [TW-1:0] top_bids, top_asks;
    wire [15:0]   bid_levels, ask_levels;
    wire [AW:0]   order_count;
    wire          flag_lvl_ovf, flag_lvl_err, flag_tbl_full;
    wire [31:0]   cnt_unknown, cnt_dup_add, cnt_stale;

    order_book_engine #(
        .LEVELS(LEVELS), .TOPN(TOPN), .AW(AW), .BW(BW),
        .PW(PW), .QW(QW), .CW(CW), .DROP_STALE(DROP_STALE)
    ) dut (
        .aclk(clk), .aresetn(aresetn),
        .cfg_security_id(cfg_security_id), .cfg_filter_en(cfg_filter_en),
        .s_axis_active_tdata(act_data), .s_axis_active_tvalid(act_valid),
        .s_axis_active_tlast(act_last), .s_axis_active_tready(act_ready),
        .rec_ctl_valid(ctl_valid), .rec_ctl_ready(ctl_ready),
        .rec_ctl_op(ctl_op), .rec_ctl_seq(ctl_seq),
        .rec_snap_valid(snap_valid), .rec_snap_ready(snap_ready),
        .rec_snap_oid(snap_oid), .rec_snap_side(snap_side), .rec_snap_price(snap_price),
        .rec_snap_qty(snap_qty), .rec_snap_instr(snap_instr),
        .s_axis_replay_tdata(rep_data), .s_axis_replay_tvalid(rep_valid),
        .s_axis_replay_tlast(rep_last), .s_axis_replay_tready(rep_ready),
        .switch_req(switch_req), .switch_done(switch_done), .switch_reject(switch_reject),
        .book_valid_in(book_valid_in), .top_view_recovery(view_rec),
        .busy(busy), .active_book_id(active_book_id),
        .active_last_seq(active_last_seq), .active_seq_valid(active_seq_valid),
        .recovery_last_seq(recovery_last_seq), .recovery_seq_valid(recovery_seq_valid),
        .top_valid(top_valid), .top_bid_n(top_bid_n), .top_ask_n(top_ask_n),
        .top_bids(top_bids), .top_asks(top_asks),
        .bid_levels(bid_levels), .ask_levels(ask_levels), .order_count(order_count),
        .flag_lvl_ovf(flag_lvl_ovf), .flag_lvl_err(flag_lvl_err), .flag_tbl_full(flag_tbl_full),
        .cnt_unknown(cnt_unknown), .cnt_dup_add(cnt_dup_add), .cnt_stale(cnt_stale)
    );

    integer fi, fo;
    integer gap_max = 0;
    integer cycles = 0;
    always @(posedge clk) cycles <= cycles + 1;

    task automatic idle_gap;
        integer n;
        begin
            n = (gap_max > 0) ? $urandom_range(0, gap_max) : 0;
            repeat (n) @(posedge clk);
            #1;
        end
    endtask

    task automatic send_active(input [255:0] d, input l);
        begin
            idle_gap;
            act_data = d; act_last = l; act_valid = 1'b1;
            do @(posedge clk); while (!act_ready);
            #1 act_valid = 1'b0;
        end
    endtask

    task automatic send_replay(input [255:0] d, input l);
        begin
            idle_gap;
            rep_data = d; rep_last = l; rep_valid = 1'b1;
            do @(posedge clk); while (!rep_ready);
            #1 rep_valid = 1'b0;
        end
    endtask

    task automatic send_ctl(input op, input [31:0] s);
        begin
            idle_gap;
            ctl_op = op; ctl_seq = s; ctl_valid = 1'b1;
            do @(posedge clk); while (!ctl_ready);
            #1 ctl_valid = 1'b0;
        end
    endtask

    task automatic send_snap(input [63:0] oid, input side, input [PW-1:0] px,
                             input [31:0] q, input [31:0] ins);
        begin
            idle_gap;
            snap_oid = oid; snap_side = side; snap_price = px; snap_qty = q; snap_instr = ins;
            snap_valid = 1'b1;
            do @(posedge clk); while (!snap_ready);
            #1 snap_valid = 1'b0;
        end
    endtask

    task automatic wait_idle;
        begin
            while (busy) begin @(posedge clk); #1; end
            repeat (2) begin @(posedge clk); #1; end
        end
    endtask

    task automatic do_switch;
        integer guard;
        begin
            idle_gap;
            switch_req = 1'b1;
            @(posedge clk); #1;
            switch_req = 1'b0;
            guard = 0;
            while (!switch_done && !switch_reject && guard < 100000) begin
                @(posedge clk); #1; guard = guard + 1;
            end
            if (switch_done)        $fwrite(fo, "W done\n");
            else if (switch_reject) $fwrite(fo, "W reject\n");
            else begin $fwrite(fo, "W TIMEOUT\n"); end
            wait_idle;
        end
    endtask

    task automatic do_dump(input integer tag);
        integer i;
        logic [LW-1:0] lvl;
        logic signed [63:0] ls;
        logic lv;
        begin
            wait_idle;
            lv = view_rec ? recovery_seq_valid : active_seq_valid;
            ls = view_rec ? $signed({32'd0, recovery_last_seq}) : $signed({32'd0, active_last_seq});
            if (!lv) ls = -64'sd1;
            $fwrite(fo, "D %0d %0d %0d %0d %0d", tag, top_valid, ls, top_bid_n, top_ask_n);
            for (i = 0; i < top_bid_n; i = i + 1) begin
                lvl = top_bids[i*LW +: LW];
                $fwrite(fo, " %0d %0d %0d", $signed(lvl[PW-1:0]), lvl[PW +: QW], lvl[PW+QW +: CW]);
            end
            for (i = 0; i < top_ask_n; i = i + 1) begin
                lvl = top_asks[i*LW +: LW];
                $fwrite(fo, " %0d %0d %0d", $signed(lvl[PW-1:0]), lvl[PW +: QW], lvl[PW+QW +: CW]);
            end
            $fwrite(fo, "\n");
        end
    endtask

    task automatic do_flags(input integer tag);
        begin
            wait_idle;
            $fwrite(fo, "F %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d\n", tag,
                    flag_lvl_ovf, flag_lvl_err, flag_tbl_full, cnt_unknown, cnt_dup_add,
                    cnt_stale, order_count, bid_levels, ask_levels);
        end
    endtask

    // ------------------------------------------------------------ main loop
    string script_name, out_name;
    reg [8*8-1:0]  cmd;
    reg [255:0]    w;
    reg [63:0]     oid, px;
    reg [31:0]     q32, ins, sq;
    integer        ok, last_i, side_i, tag_i, v_i;
    integer        ninstr, nfilter, ngap;

    initial begin
        if (!$value$plusargs("SCRIPT=%s", script_name)) begin
            $display("TB: missing +SCRIPT"); $finish;
        end
        if (!$value$plusargs("OUT=%s", out_name)) begin
            $display("TB: missing +OUT"); $finish;
        end
        if ($value$plusargs("INSTR=%d", ninstr))   cfg_security_id = ninstr;
        if ($value$plusargs("FILTER=%d", nfilter)) cfg_filter_en   = nfilter[0];
        if ($value$plusargs("GAP=%d", ngap))       gap_max = ngap;

        fi = $fopen(script_name, "r");
        fo = $fopen(out_name, "w");
        if (fi == 0 || fo == 0) begin
            $display("TB: cannot open files"); $finish;
        end

        repeat (5) @(posedge clk);
        #1 aresetn = 1'b1;
        repeat (2) @(posedge clk);
        #1;

        while (!$feof(fi)) begin
            ok = $fscanf(fi, "%s", cmd);
            if (ok == 1) begin
                case (cmd)
                    "E": begin ok = $fscanf(fi, "%h %d", w, last_i);  send_active(w, last_i[0]); end
                    "R": begin ok = $fscanf(fi, "%h %d", w, last_i);  send_replay(w, last_i[0]); end
                    "B": begin ok = $fscanf(fi, "%h", sq);            send_ctl(1'b0, sq); end
                    "N": begin ok = $fscanf(fi, "%h", sq);            send_ctl(1'b1, sq); end
                    "O": begin
                        ok = $fscanf(fi, "%h %d %h %h %h", oid, side_i, px, q32, ins);
                        send_snap(oid, side_i[0], px[PW-1:0], q32, ins);
                    end
                    "W": do_switch;
                    "V": begin ok = $fscanf(fi, "%d", v_i); view_rec = v_i[0]; end
                    "K": begin ok = $fscanf(fi, "%d", v_i); book_valid_in = v_i[0]; end
                    "D": begin ok = $fscanf(fi, "%d", tag_i); do_dump(tag_i); end
                    "F": begin ok = $fscanf(fi, "%d", tag_i); do_flags(tag_i); end
                    default: $display("TB: unknown command %0s", cmd);
                endcase
            end
        end
        wait_idle;
        $fclose(fo);
        $display("TB done, %0d cycles", cycles);
        $finish;
    end

    // watchdog
    initial begin
        #2000000000;
        $display("TB: WATCHDOG timeout");
        $finish;
    end
endmodule
