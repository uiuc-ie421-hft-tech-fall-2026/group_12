`timescale 1ns/1ps

// order_book_engine : Part 3 top level = TWO order_book instances plus the
// active/recovery role logic.
//
//   Part 2 (seq_recovery_ctrl) --m_axis_active_*--> s_axis_active_*  --> ACTIVE book
//   Part 4 (snapshot + replayer) ---rec_ctl_*/rec_snap_*/s_axis_replay_*--> RECOVERY book
//   Part 4 (switcher)  ---------------switch_req-------------------> swap roles
//   top-of-book output <---------------------------------------------- ACTIVE book
//
// Roles are a single flop (active_book_id). A switch drains both books, flips
// the flop and pulses switch_done. The old active book becomes the recovery
// book for the next gap (its last_seq_valid is cleared; Part 4 starts the next
// recovery with ctl BEGIN, which wipes it).
//
// top_view_recovery is a debug/verification input that routes the RECOVERY
// book to the top-N output so its contents can be inspected before a switch.
module order_book_engine #(
    parameter int LEVELS     = 32,
    parameter int TOPN       = 5,
    parameter int AW         = 12,
    parameter int BW         = 10,
    parameter int PW         = 64,
    parameter int QW         = 40,
    parameter int CW         = 16,
    parameter bit DROP_STALE = 1'b1
) (
    input  logic                       aclk,
    input  logic                       aresetn,

    input  logic [31:0]                cfg_security_id,
    input  logic                       cfg_filter_en,

    // ---- active event stream (from Part 2 m_axis_active_*)
    input  logic [255:0]               s_axis_active_tdata,
    input  logic                       s_axis_active_tvalid,
    input  logic                       s_axis_active_tlast,
    output logic                       s_axis_active_tready,

    // ---- recovery book: control, snapshot records, replay events (Part 4)
    input  logic                       rec_ctl_valid,
    output logic                       rec_ctl_ready,
    input  logic                       rec_ctl_op,      // 0 BEGIN(S), 1 END(S)
    input  logic [31:0]                rec_ctl_seq,

    input  logic                       rec_snap_valid,
    output logic                       rec_snap_ready,
    input  logic [63:0]                rec_snap_oid,
    input  logic                       rec_snap_side,
    input  logic [PW-1:0]              rec_snap_price,
    input  logic [31:0]                rec_snap_qty,
    input  logic [31:0]                rec_snap_instr,

    input  logic [255:0]               s_axis_replay_tdata,
    input  logic                       s_axis_replay_tvalid,
    input  logic                       s_axis_replay_tlast,
    output logic                       s_axis_replay_tready,

    // ---- atomic switch
    input  logic                       switch_req,      // 1-cycle pulse
    output logic                       switch_done,     // 1-cycle pulse
    output logic                       switch_reject,   // recovery book not loaded

    // ---- validity from Part 2 and debug view select
    input  logic                       book_valid_in,
    input  logic                       top_view_recovery,

    // ---- status
    output logic                       busy,
    output logic                       active_book_id,
    output logic [31:0]                active_last_seq,
    output logic                       active_seq_valid,
    output logic [31:0]                recovery_last_seq,
    output logic                       recovery_seq_valid,

    // ---- top of book (active book, or recovery book when top_view_recovery)
    output logic                       top_valid,
    output logic [7:0]                 top_bid_n,
    output logic [7:0]                 top_ask_n,
    output logic [TOPN*(PW+QW+CW)-1:0] top_bids,
    output logic [TOPN*(PW+QW+CW)-1:0] top_asks,
    output logic [15:0]                bid_levels,
    output logic [15:0]                ask_levels,
    output logic [AW:0]                order_count,

    // flags/counters of the book that is currently on the top-N output
    output logic                       flag_lvl_ovf,
    output logic                       flag_lvl_err,
    output logic                       flag_tbl_full,
    output logic [31:0]                cnt_unknown,
    output logic [31:0]                cnt_dup_add,
    output logic [31:0]                cnt_stale
);
    localparam int LW = PW + QW + CW;
    localparam int TW = TOPN * LW;

    logic act;           // index of the active book
    logic sw_pending;

    // per-book wires (index = physical book 0/1)
    logic [1:0]   b_ev_valid, b_ev_ready, b_ev_last;
    logic [511:0] b_ev_data;
    logic [1:0]   b_ctl_valid, b_ctl_ready, b_snap_valid, b_snap_ready, b_busy;
    logic [1:0]   b_seq_inv, b_seq_valid, b_pkt_complete;
    logic [63:0]  b_last_seq;
    logic [15:0]  b_top_bid_n, b_top_ask_n;
    logic [2*TW-1:0] b_top_bids, b_top_asks;
    logic [31:0]  b_bid_levels, b_ask_levels;
    logic [2*(AW+1)-1:0] b_order_count;
    logic [1:0]   b_ovf, b_err, b_full;
    logic [63:0]  b_unknown, b_dup, b_stale;

    for (genvar b = 0; b < 2; b++) begin : g_book
        wire is_act = (act == b);

        assign b_ev_valid[b]  = !sw_pending && (is_act ? s_axis_active_tvalid : s_axis_replay_tvalid);
        assign b_ev_data[b*256 +: 256] = is_act ? s_axis_active_tdata : s_axis_replay_tdata;
        assign b_ev_last[b]   = is_act ? s_axis_active_tlast : s_axis_replay_tlast;

        // snapshot control only ever reaches the recovery (non-active) book
        assign b_ctl_valid[b]  = !is_act && !sw_pending && rec_ctl_valid;
        assign b_snap_valid[b] = !is_act && !sw_pending && rec_snap_valid;

        order_book #(
            .LEVELS(LEVELS), .TOPN(TOPN), .AW(AW), .BW(BW),
            .PW(PW), .QW(QW), .CW(CW), .DROP_STALE(DROP_STALE)
        ) u_book (
            .clk(aclk), .rst_n(aresetn),
            .cfg_security_id(cfg_security_id), .cfg_filter_en(cfg_filter_en),
            .ctl_valid(b_ctl_valid[b]), .ctl_ready(b_ctl_ready[b]),
            .ctl_op(rec_ctl_op), .ctl_seq(rec_ctl_seq),
            .snap_valid(b_snap_valid[b]), .snap_ready(b_snap_ready[b]),
            .snap_oid(rec_snap_oid), .snap_side(rec_snap_side), .snap_price(rec_snap_price),
            .snap_qty(rec_snap_qty), .snap_instr(rec_snap_instr),
            .ev_valid(b_ev_valid[b]), .ev_ready(b_ev_ready[b]),
            .ev_data(b_ev_data[b*256 +: 256]), .ev_last(b_ev_last[b]),
            .seq_invalidate(b_seq_inv[b]),
            .busy(b_busy[b]), .last_seq(b_last_seq[b*32 +: 32]),
            .last_seq_valid(b_seq_valid[b]), .pkt_complete(b_pkt_complete[b]),
            .top_bid_n(b_top_bid_n[b*8 +: 8]), .top_ask_n(b_top_ask_n[b*8 +: 8]),
            .top_bids(b_top_bids[b*TW +: TW]), .top_asks(b_top_asks[b*TW +: TW]),
            .bid_levels(b_bid_levels[b*16 +: 16]), .ask_levels(b_ask_levels[b*16 +: 16]),
            .order_count(b_order_count[b*(AW+1) +: (AW+1)]),
            .flag_lvl_ovf(b_ovf[b]), .flag_lvl_err(b_err[b]), .flag_tbl_full(b_full[b]),
            .cnt_unknown(b_unknown[b*32 +: 32]), .cnt_dup_add(b_dup[b*32 +: 32]),
            .cnt_stale(b_stale[b*32 +: 32])
        );
    end

    wire rec = ~act;

    assign s_axis_active_tready = !sw_pending && b_ev_ready[act];
    assign s_axis_replay_tready = !sw_pending && b_ev_ready[rec];
    assign rec_ctl_ready        = !sw_pending && b_ctl_ready[rec];
    assign rec_snap_ready       = !sw_pending && b_snap_ready[rec] && !rec_ctl_valid;

    // ---------------------------------------------------------------- switch
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            act           <= 1'b0;
            sw_pending    <= 1'b0;
            switch_done   <= 1'b0;
            switch_reject <= 1'b0;
            b_seq_inv     <= 2'b00;
        end else begin
            switch_done   <= 1'b0;
            switch_reject <= 1'b0;
            b_seq_inv     <= 2'b00;
            if (switch_req && !sw_pending) begin
                if (!b_seq_valid[rec]) switch_reject <= 1'b1;
                else                   sw_pending    <= 1'b1;
            end else if (sw_pending && !b_busy[0] && !b_busy[1]) begin
                act           <= ~act;
                sw_pending    <= 1'b0;
                switch_done   <= 1'b1;
                b_seq_inv[act] <= 1'b1;   // old active becomes the (stale) recovery book
            end
        end
    end

    // ---------------------------------------------------------------- outputs
    wire sel = top_view_recovery ? rec : act;

    assign busy               = b_busy[0] | b_busy[1] | sw_pending;
    assign active_book_id     = act;
    assign active_last_seq    = b_last_seq[act*32 +: 32];
    assign active_seq_valid   = b_seq_valid[act];
    assign recovery_last_seq  = b_last_seq[rec*32 +: 32];
    assign recovery_seq_valid = b_seq_valid[rec];

    assign top_valid     = b_seq_valid[sel] && (top_view_recovery || book_valid_in);
    assign top_bid_n     = b_top_bid_n[sel*8 +: 8];
    assign top_ask_n     = b_top_ask_n[sel*8 +: 8];
    assign top_bids      = b_top_bids[sel*TW +: TW];
    assign top_asks      = b_top_asks[sel*TW +: TW];
    assign bid_levels    = b_bid_levels[sel*16 +: 16];
    assign ask_levels    = b_ask_levels[sel*16 +: 16];
    assign order_count   = b_order_count[sel*(AW+1) +: (AW+1)];
    assign flag_lvl_ovf  = b_ovf[sel];
    assign flag_lvl_err  = b_err[sel];
    assign flag_tbl_full = b_full[sel];
    assign cnt_unknown   = b_unknown[sel*32 +: 32];
    assign cnt_dup_add   = b_dup[sel*32 +: 32];
    assign cnt_stale     = b_stale[sel*32 +: 32];
endmodule
