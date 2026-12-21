`timescale 1ns/1ps
// hft_top_book - Parts 1 + 2 + 3 in one module, WITHOUT editing any Part 1/2 file.
//
// It instantiates your unchanged hft_top and plugs order_book_engine into the
// m_axis_active_* stream.  Inside hft_top, m_axis_active_tready is an *input*
// port, so the engine's tready can only be connected from outside it - hence
// this wrapper rather than an edit of hft_top.sv.
//
// Ports = every hft_top port except m_axis_active_*  (those are now internal)
//       + the Part 3 ports (config, Part 4 snapshot/replay/switch hooks, Top-N).
// Part 4 hooks that are not built yet can be tied off:
//   rec_ctl_valid=0, rec_snap_valid=0, s_axis_replay_tvalid=0, switch_req=0.
module hft_top_book #(
    // hft_top parameters
    parameter int MAX_PACKET_BYTES = 1472,
    parameter int DEDUP_INDEX_BITS = 10,
    parameter int FIFO_DEPTH       = 512,
    parameter int CNT_W            = 32,
    // order_book_engine parameters (see README for the area trade-off)
    parameter int LEVELS           = 32,
    parameter int TOPN             = 5,
    parameter int AW               = 12,
    parameter int BW               = 10,
    parameter int PW               = 64,
    parameter int QW               = 40,
    parameter int CW               = 16
) (
    input  logic             aclk,
    input  logic             aresetn,

    // ---------------- Part 1: CME UDP payloads, one byte per transfer
    input  logic [7:0]       s_axis_a_tdata,
    input  logic             s_axis_a_tvalid,
    input  logic             s_axis_a_tlast,
    output logic             s_axis_a_tready,
    input  logic [7:0]       s_axis_b_tdata,
    input  logic             s_axis_b_tvalid,
    input  logic             s_axis_b_tlast,
    output logic             s_axis_b_tready,

    // ---------------- Part 2 -> Part 4 (unchanged from hft_top)
    output logic [255:0]     m_axis_fifo_tdata,
    output logic             m_axis_fifo_tvalid,
    output logic             m_axis_fifo_tlast,
    input  logic             m_axis_fifo_tready,
    output logic             enter_recovery,
    output logic [31:0]      gap_first_seq,
    output logic [31:0]      gap_last_seq,
    input  logic             recovery_done,
    input  logic [31:0]      resume_seq,

    input  logic [CNT_W-1:0] cfg_wait_window,
    input  logic             cfg_kill_on_suspect,
    output logic             book_valid,
    output logic             kill_quotes,

    output logic [CNT_W-1:0] stat_pkts_active,
    output logic [CNT_W-1:0] stat_drop_old,
    output logic [CNT_W-1:0] stat_gap_suspects,
    output logic [CNT_W-1:0] stat_reorder_resolved,
    output logic [CNT_W-1:0] stat_recoveries,
    output logic [CNT_W-1:0] stat_late_fill,
    output logic [CNT_W-1:0] stat_wait_cycles,
    output logic [CNT_W-1:0] stat_invalid_cycles,
    output logic [CNT_W-1:0] stat_fifo_full_cycles,
    output logic [CNT_W-1:0] stat_input_stall_cycles,
    output logic [2:0]       dbg_state,

    // ---------------- Part 3: which instrument this engine tracks
    input  logic [31:0]      cfg_security_id,
    input  logic             cfg_filter_en,

    // ---------------- Part 4 hooks into the recovery book
    input  logic             rec_ctl_valid,
    output logic             rec_ctl_ready,
    input  logic             rec_ctl_op,          // 0 BEGIN(S), 1 END(S)
    input  logic [31:0]      rec_ctl_seq,
    input  logic             rec_snap_valid,
    output logic             rec_snap_ready,
    input  logic [63:0]      rec_snap_oid,
    input  logic             rec_snap_side,
    input  logic [PW-1:0]    rec_snap_price,
    input  logic [31:0]      rec_snap_qty,
    input  logic [31:0]      rec_snap_instr,
    input  logic [255:0]     s_axis_replay_tdata,
    input  logic             s_axis_replay_tvalid,
    input  logic             s_axis_replay_tlast,
    output logic             s_axis_replay_tready,
    input  logic             switch_req,          // pulse; do recovery_done only AFTER switch_done
    output logic             switch_done,
    output logic             switch_reject,
    input  logic             top_view_recovery,   // 1 = show the recovery book (debug)

    // ---------------- Part 3 outputs
    output logic                       busy,
    output logic                       top_valid,
    output logic [7:0]                 top_bid_n,
    output logic [7:0]                 top_ask_n,
    output logic [TOPN*(PW+QW+CW)-1:0] top_bids,
    output logic [TOPN*(PW+QW+CW)-1:0] top_asks,
    output logic [15:0]                bid_levels,
    output logic [15:0]                ask_levels,
    output logic [AW:0]                order_count,
    output logic [31:0]                active_last_seq,
    output logic                       active_seq_valid,
    output logic                       flag_lvl_ovf,
    output logic                       flag_lvl_err,
    output logic                       flag_tbl_full,
    output logic [31:0]                cnt_unknown,
    output logic [31:0]                cnt_dup_add,
    output logic [31:0]                cnt_stale
);
    // Part 2 -> Part 3 stream (what used to be hft_top's m_axis_active_* ports)
    logic [255:0] act_tdata;
    logic         act_tvalid, act_tlast, act_tready;

    hft_top #(
        .MAX_PACKET_BYTES (MAX_PACKET_BYTES),
        .DEDUP_INDEX_BITS (DEDUP_INDEX_BITS),
        .FIFO_DEPTH       (FIFO_DEPTH),
        .CNT_W            (CNT_W)
    ) u_hft (
        .aclk (aclk), .aresetn (aresetn),
        .s_axis_a_tdata (s_axis_a_tdata), .s_axis_a_tvalid (s_axis_a_tvalid),
        .s_axis_a_tlast (s_axis_a_tlast), .s_axis_a_tready (s_axis_a_tready),
        .s_axis_b_tdata (s_axis_b_tdata), .s_axis_b_tvalid (s_axis_b_tvalid),
        .s_axis_b_tlast (s_axis_b_tlast), .s_axis_b_tready (s_axis_b_tready),
        .m_axis_active_tdata  (act_tdata),
        .m_axis_active_tvalid (act_tvalid),
        .m_axis_active_tlast  (act_tlast),
        .m_axis_active_tready (act_tready),
        .m_axis_fifo_tdata (m_axis_fifo_tdata), .m_axis_fifo_tvalid (m_axis_fifo_tvalid),
        .m_axis_fifo_tlast (m_axis_fifo_tlast), .m_axis_fifo_tready (m_axis_fifo_tready),
        .enter_recovery (enter_recovery), .gap_first_seq (gap_first_seq),
        .gap_last_seq (gap_last_seq), .recovery_done (recovery_done), .resume_seq (resume_seq),
        .cfg_wait_window (cfg_wait_window), .cfg_kill_on_suspect (cfg_kill_on_suspect),
        .book_valid (book_valid), .kill_quotes (kill_quotes),
        .stat_pkts_active (stat_pkts_active), .stat_drop_old (stat_drop_old),
        .stat_gap_suspects (stat_gap_suspects), .stat_reorder_resolved (stat_reorder_resolved),
        .stat_recoveries (stat_recoveries), .stat_late_fill (stat_late_fill),
        .stat_wait_cycles (stat_wait_cycles), .stat_invalid_cycles (stat_invalid_cycles),
        .stat_fifo_full_cycles (stat_fifo_full_cycles),
        .stat_input_stall_cycles (stat_input_stall_cycles),
        .dbg_state (dbg_state)
    );

    order_book_engine #(
        .LEVELS (LEVELS), .TOPN (TOPN), .AW (AW), .BW (BW),
        .PW (PW), .QW (QW), .CW (CW)
    ) u_book (
        .aclk (aclk), .aresetn (aresetn),
        .cfg_security_id (cfg_security_id), .cfg_filter_en (cfg_filter_en),
        .s_axis_active_tdata  (act_tdata),
        .s_axis_active_tvalid (act_tvalid),
        .s_axis_active_tlast  (act_tlast),
        .s_axis_active_tready (act_tready),
        .rec_ctl_valid (rec_ctl_valid), .rec_ctl_ready (rec_ctl_ready),
        .rec_ctl_op (rec_ctl_op), .rec_ctl_seq (rec_ctl_seq),
        .rec_snap_valid (rec_snap_valid), .rec_snap_ready (rec_snap_ready),
        .rec_snap_oid (rec_snap_oid), .rec_snap_side (rec_snap_side),
        .rec_snap_price (rec_snap_price), .rec_snap_qty (rec_snap_qty),
        .rec_snap_instr (rec_snap_instr),
        .s_axis_replay_tdata (s_axis_replay_tdata), .s_axis_replay_tvalid (s_axis_replay_tvalid),
        .s_axis_replay_tlast (s_axis_replay_tlast), .s_axis_replay_tready (s_axis_replay_tready),
        .switch_req (switch_req), .switch_done (switch_done), .switch_reject (switch_reject),
        .book_valid_in (book_valid), .top_view_recovery (top_view_recovery),
        .busy (busy), .active_book_id (), .active_last_seq (active_last_seq),
        .active_seq_valid (active_seq_valid),
        .recovery_last_seq (), .recovery_seq_valid (),
        .top_valid (top_valid), .top_bid_n (top_bid_n), .top_ask_n (top_ask_n),
        .top_bids (top_bids), .top_asks (top_asks),
        .bid_levels (bid_levels), .ask_levels (ask_levels), .order_count (order_count),
        .flag_lvl_ovf (flag_lvl_ovf), .flag_lvl_err (flag_lvl_err),
        .flag_tbl_full (flag_tbl_full),
        .cnt_unknown (cnt_unknown), .cnt_dup_add (cnt_dup_add), .cnt_stale (cnt_stale)
    );
endmodule
