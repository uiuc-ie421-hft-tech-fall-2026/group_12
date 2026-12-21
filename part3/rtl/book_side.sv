`timescale 1ns/1ps

// One side (bids or asks) of the aggregated price-level book.
//
// The book is kept as LEVELS registers sorted best-first (bids: highest price
// first, asks: lowest price first). Every operation completes in ONE clock:
// all levels compare against the operation price in parallel and shift
// themselves up/down in the same cycle.
//
//   op_dcnt = +1  add an order at op_price (creates the level if needed)
//   op_dcnt = -1  remove an order (level disappears when its count hits 0)
//   op_dcnt =  0  quantity-only change at an existing level
//   op_dqty       signed (two's complement, QW bits) change of level quantity
//
// Capacity policy: if a new level does not fit, the WORST level is evicted
// (or the new level is dropped if it is worse than everything stored) and the
// sticky ovf_flag is set. A remove/modify on a price that has no level sets
// err_flag. With LEVELS >= the real number of live price levels neither flag
// ever sets and the book is exact.
module book_side #(
    parameter bit IS_BID = 1'b1,
    parameter int LEVELS = 32,
    parameter int TOPN   = 5,
    parameter int PW     = 64,   // signed price width (PRICE9 mantissa)
    parameter int QW     = 40,   // aggregate quantity width
    parameter int CW     = 16    // order count width
) (
    input  logic                       clk,
    input  logic                       rst_n,
    input  logic                       clear,
    input  logic                       op_valid,
    input  logic [PW-1:0]              op_price,
    input  logic [QW-1:0]              op_dqty,
    input  logic [CW-1:0]              op_dcnt,
    // best TOPN levels, level 0 (best) in the LSBs, each = {count, qty, price}
    output logic [TOPN*(PW+QW+CW)-1:0] top_flat,
    output logic [7:0]                 top_n,
    output logic [15:0]                n_levels,
    output logic                       ovf_flag,
    output logic                       err_flag
);
    localparam int LW = PW + QW + CW;

    wire [LEVELS*PW-1:0] px_f;
    wire [LEVELS*QW-1:0] qt_f;
    wire [LEVELS*CW-1:0] ct_f;
    wire [LEVELS-1:0]    vld;
    wire [LEVELS-1:0]    match, better, delhit, del_pre, isins;

    wire any_match = |match;
    wire ins_fits  = |isins;
    wire dc_pos    = !op_dcnt[CW-1] && (|op_dcnt);

    // At most one level matches, so its qty/count are picked once (AND-OR) and
    // a single adder pair serves every level instead of one adder per level.
    logic [QW-1:0] m_qty;
    logic [CW-1:0] m_cnt;
    always_comb begin
        m_qty = '0;
        m_cnt = '0;
        for (int k = 0; k < LEVELS; k++) begin
            if (match[k]) begin
                m_qty = m_qty | qt_f[k*QW +: QW];
                m_cnt = m_cnt | ct_f[k*CW +: CW];
            end
        end
    end
    wire [QW-1:0] new_qty  = m_qty + op_dqty;
    wire [CW-1:0] new_cnt  = m_cnt + op_dcnt;
    wire          cnt_zero = (new_cnt == '0);

    wire do_del = op_valid && any_match && cnt_zero;
    wire do_mod = op_valid && any_match && !cnt_zero;
    wire do_ins = op_valid && !any_match && dc_pos && ins_fits;

    for (genvar i = 0; i < LEVELS; i++) begin : g_lvl
        logic [PW-1:0] r_px;
        logic [QW-1:0] r_qt;
        logic [CW-1:0] r_ct;
        logic          r_v;

        wire [PW-1:0] prev_px, next_px;
        wire [QW-1:0] prev_qt, next_qt;
        wire [CW-1:0] prev_ct, next_ct;
        wire          prev_v,  next_v;
        wire          prev_better;

        if (i > 0) begin : g_prev
            assign prev_px     = px_f[(i-1)*PW +: PW];
            assign prev_qt     = qt_f[(i-1)*QW +: QW];
            assign prev_ct     = ct_f[(i-1)*CW +: CW];
            assign prev_v      = vld[i-1];
            assign prev_better = better[i-1];
        end else begin : g_first
            assign prev_px     = '0;
            assign prev_qt     = '0;
            assign prev_ct     = '0;
            assign prev_v      = 1'b0;
            assign prev_better = 1'b1;
        end

        if (i < LEVELS-1) begin : g_next
            assign next_px = px_f[(i+1)*PW +: PW];
            assign next_qt = qt_f[(i+1)*QW +: QW];
            assign next_ct = ct_f[(i+1)*CW +: CW];
            assign next_v  = vld[i+1];
        end else begin : g_last
            assign next_px = '0;
            assign next_qt = '0;
            assign next_ct = '0;
            assign next_v  = 1'b0;
        end

        assign px_f[i*PW +: PW] = r_px;
        assign qt_f[i*QW +: QW] = r_qt;
        assign ct_f[i*CW +: CW] = r_ct;
        assign vld[i]           = r_v;

        assign match[i] = r_v && (r_px == op_price);
        if (IS_BID) begin : g_bid
            assign better[i] = r_v && ($signed(r_px) > $signed(op_price));
        end else begin : g_ask
            assign better[i] = r_v && ($signed(r_px) < $signed(op_price));
        end
        assign delhit[i] = match[i] && cnt_zero;
        assign isins[i]  = !better[i] && prev_better;

        assign del_pre[i] = |delhit[i:0];

        wire sel_up  = do_del && del_pre[i];                   // delete: shift this level up
        wire sel_dn  = do_ins && !better[i] && !isins[i];      // insert: shift this level down
        wire sel_new = do_ins && isins[i];                     // insert: new level goes here
        wire sel_mod = do_mod && match[i];                     // modify in place

        always_ff @(posedge clk) begin
            if (!rst_n || clear) begin
                r_v <= 1'b0;
            end else begin
                if (sel_up) begin
                    r_px <= next_px;
                    r_qt <= next_qt;
                    r_ct <= next_ct;
                    r_v  <= next_v;
                end else if (sel_dn) begin
                    r_px <= prev_px;
                    r_qt <= prev_qt;
                    r_ct <= prev_ct;
                    r_v  <= prev_v;
                end else if (sel_new) begin
                    r_px <= op_price;
                    r_qt <= op_dqty;
                    r_ct <= op_dcnt;
                    r_v  <= 1'b1;
                end else if (sel_mod) begin
                    r_qt <= new_qty;
                    r_ct <= new_cnt;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n || clear) begin
            ovf_flag <= 1'b0;
            err_flag <= 1'b0;
        end else if (op_valid && !any_match) begin
            if (dc_pos) begin
                if (!ins_fits || vld[LEVELS-1]) ovf_flag <= 1'b1;
            end else begin
                err_flag <= 1'b1;
            end
        end
    end

    always_comb begin
        top_flat = '0;
        top_n    = '0;
        n_levels = '0;
        for (int t = 0; t < TOPN; t++) begin
            if (vld[t]) begin
                top_flat[t*LW +: LW] = {ct_f[t*CW +: CW], qt_f[t*QW +: QW], px_f[t*PW +: PW]};
                top_n = top_n + 8'd1;
            end
        end
        for (int t = 0; t < LEVELS; t++) begin
            if (vld[t]) n_levels = n_levels + 16'd1;
        end
    end
endmodule
