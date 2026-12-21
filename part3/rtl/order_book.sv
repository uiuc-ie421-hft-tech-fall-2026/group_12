`timescale 1ns/1ps

// order_book : one order-level (MBO) book for ONE instrument.  This is the
// "IBook" of the project plan: Part 3 instantiates it twice (active book and
// recovery book, see order_book_engine.sv).
//
// Inputs
//   * ev_*    : 256-bit Part 1 / Part 2 event words (cme_ingest format).
//   * snap_*  : snapshot records (one live order each), loaded between a
//               ctl BEGIN(S) and a ctl END(S).
//   * ctl_*   : BEGIN clears the book and arms the "drop seq <= S" filter,
//               END stamps last_seq = S.
// Outputs
//   * top_bids / top_asks : best TOPN levels, each {count, qty, price}.
//   * last_seq            : sequence number of the last event applied.
//
// Event semantics (action 1/2/3 = Add/Change/Delete, 0 = No Book Update)
//   Add    new OrderID -> insert order, add to its price level.
//          existing OrderID -> treated as a Change (counted in cnt_dup_add).
//   Change known OrderID -> new side/price/qty (same price: quantity delta in
//          place; different price: remove from old level, add to new level).
//          unknown OrderID -> ignored (cnt_unknown).
//   Delete known OrderID -> removed using the STORED side/price/qty, so the
//          price field of a Delete event is not trusted.
//          unknown OrderID -> ignored (cnt_unknown).
//   Events whose SecurityID differs from cfg_security_id are skipped (when
//   cfg_filter_en) but still advance last_seq.
module order_book #(
    parameter int LEVELS     = 32,    // price levels kept per side
    parameter int TOPN       = 5,     // levels exported on top_bids/top_asks
    parameter int AW         = 12,    // 2**AW live orders
    parameter int BW         = 10,    // 2**BW hash buckets
    parameter int PW         = 64,
    parameter int QW         = 40,
    parameter int CW         = 16,
    parameter bit DROP_STALE = 1'b1   // after BEGIN(S) discard events with seq <= S
) (
    input  logic                       clk,
    input  logic                       rst_n,

    input  logic [31:0]                cfg_security_id,
    input  logic                       cfg_filter_en,

    // control: ctl_op 0 = BEGIN snapshot (clear), 1 = END snapshot
    input  logic                       ctl_valid,
    output logic                       ctl_ready,
    input  logic                       ctl_op,
    input  logic [31:0]                ctl_seq,

    // snapshot record = one live order (loaded like an Add)
    input  logic                       snap_valid,
    output logic                       snap_ready,
    input  logic [63:0]                snap_oid,
    input  logic                       snap_side,    // 0 bid, 1 ask
    input  logic [PW-1:0]              snap_price,
    input  logic [31:0]                snap_qty,
    input  logic [31:0]                snap_instr,

    // event stream
    input  logic                       ev_valid,
    output logic                       ev_ready,
    input  logic [255:0]               ev_data,
    input  logic                       ev_last,

    input  logic                       seq_invalidate, // clears last_seq_valid

    // status
    output logic                       busy,
    output logic [31:0]                last_seq,
    output logic                       last_seq_valid,
    output logic                       pkt_complete,   // last applied event had TLAST

    // top of book
    output logic [7:0]                 top_bid_n,
    output logic [7:0]                 top_ask_n,
    output logic [TOPN*(PW+QW+CW)-1:0] top_bids,
    output logic [TOPN*(PW+QW+CW)-1:0] top_asks,
    output logic [15:0]                bid_levels,
    output logic [15:0]                ask_levels,
    output logic [AW:0]                order_count,

    // sticky flags (cleared by BEGIN) and counters
    output logic                       flag_lvl_ovf,   // a price level did not fit
    output logic                       flag_lvl_err,   // op on a level that does not exist
    output logic                       flag_tbl_full,  // order table full, Add dropped
    output logic [31:0]                cnt_unknown,
    output logic [31:0]                cnt_dup_add,
    output logic [31:0]                cnt_stale
);
    // ------------------------------------------------------------ event word
    wire [31:0]    i_seq   = ev_data[31:0];
    wire [31:0]    i_instr = ev_data[79:48];
    wire [63:0]    i_oid   = ev_data[143:80];
    wire [PW-1:0]  i_price = ev_data[144 +: PW];
    wire [31:0]    i_qty   = ev_data[239:208];
    wire [2:0]     i_act   = ev_data[242:240];
    wire           i_side  = ev_data[243];

    localparam logic [2:0] ACT_ADD = 3'd1;
    localparam logic [2:0] ACT_CHG = 3'd2;
    localparam logic [2:0] ACT_DEL = 3'd3;

    localparam logic [1:0] T_LOOKUP = 2'd0;
    localparam logic [1:0] T_INSERT = 2'd1;
    localparam logic [1:0] T_UPDATE = 2'd2;
    localparam logic [1:0] T_REMOVE = 2'd3;

    typedef enum logic [4:0] {
        S_IDLE, S_CLR, S_CTLEND, S_DEC,
        S_LKP, S_LKPW,
        S_INS, S_INSW, S_ADDLV,
        S_DELLV, S_DELTB, S_DELTBW,
        S_MOD, S_MODSAME, S_MODDEL, S_MODADD,
        S_UPD, S_UPDW, S_DONE
    } state_t;
    state_t state;

    // --------------------------------------------------------- latched event
    logic [31:0]   e_seq, e_instr, e_qty;
    logic [63:0]   e_oid;
    logic [PW-1:0] e_price;
    logic [2:0]    e_act;
    logic          e_side, e_last, e_snap;

    logic          o_side;           // stored values of a found order
    logic [PW-1:0] o_price;
    logic [31:0]   o_qty;

    logic          ctl_op_q;
    logic [31:0]   ctl_seq_q, snap_seq_q;
    logic          stale_armed;

    // --------------------------------------------------------- order table
    logic          tb_cmd_valid, tb_cmd_ready;
    logic [1:0]    tb_cmd;
    logic          tb_rsp_valid, tb_rsp_found, tb_rsp_full, tb_rsp_side;
    logic [PW-1:0] tb_rsp_price;
    logic [31:0]   tb_rsp_qty;
    logic          clr_all;

    order_table #(.AW(AW), .BW(BW), .PW(PW)) u_table (
        .clk(clk), .rst_n(rst_n), .clear(clr_all),
        .cmd_valid(tb_cmd_valid), .cmd_ready(tb_cmd_ready), .cmd(tb_cmd),
        .key(e_oid), .in_side(e_side), .in_price(e_price), .in_qty(e_qty),
        .rsp_valid(tb_rsp_valid), .rsp_found(tb_rsp_found), .rsp_full(tb_rsp_full),
        .rsp_side(tb_rsp_side), .rsp_price(tb_rsp_price), .rsp_qty(tb_rsp_qty),
        .live_count(order_count)
    );

    // ------------------------------------------------------- price levels
    logic          lv_valid, lv_side;
    logic [PW-1:0] lv_price;
    logic [QW-1:0] lv_dqty;
    logic [CW-1:0] lv_dcnt;

    wire [QW-1:0] e_qty_x = {{(QW-32){1'b0}}, e_qty};
    wire [QW-1:0] o_qty_x = {{(QW-32){1'b0}}, o_qty};

    always_comb begin
        lv_valid = 1'b0;
        lv_side  = e_side;
        lv_price = e_price;
        lv_dqty  = e_qty_x;
        lv_dcnt  = CW'(1);
        case (state)
            S_ADDLV: begin
                lv_valid = 1'b1;
            end
            S_DELLV, S_MODDEL: begin
                lv_valid = 1'b1;
                lv_side  = o_side;
                lv_price = o_price;
                lv_dqty  = -o_qty_x;
                lv_dcnt  = {CW{1'b1}};
            end
            S_MODSAME: begin
                lv_valid = 1'b1;
                lv_dqty  = e_qty_x - o_qty_x;
                lv_dcnt  = '0;
            end
            S_MODADD: begin
                lv_valid = 1'b1;
            end
            default: ;
        endcase
    end

    logic                  bid_ovf, bid_err, ask_ovf, ask_err;

    book_side #(.IS_BID(1'b1), .LEVELS(LEVELS), .TOPN(TOPN), .PW(PW), .QW(QW), .CW(CW)) u_bids (
        .clk(clk), .rst_n(rst_n), .clear(clr_all),
        .op_valid(lv_valid && !lv_side), .op_price(lv_price), .op_dqty(lv_dqty), .op_dcnt(lv_dcnt),
        .top_flat(top_bids), .top_n(top_bid_n), .n_levels(bid_levels),
        .ovf_flag(bid_ovf), .err_flag(bid_err)
    );

    book_side #(.IS_BID(1'b0), .LEVELS(LEVELS), .TOPN(TOPN), .PW(PW), .QW(QW), .CW(CW)) u_asks (
        .clk(clk), .rst_n(rst_n), .clear(clr_all),
        .op_valid(lv_valid && lv_side), .op_price(lv_price), .op_dqty(lv_dqty), .op_dcnt(lv_dcnt),
        .top_flat(top_asks), .top_n(top_ask_n), .n_levels(ask_levels),
        .ovf_flag(ask_ovf), .err_flag(ask_err)
    );

    assign flag_lvl_ovf = bid_ovf | ask_ovf;
    assign flag_lvl_err = bid_err | ask_err;

    // --------------------------------------------------- table command mux
    always_comb begin
        tb_cmd_valid = 1'b0;
        tb_cmd       = T_LOOKUP;
        case (state)
            S_LKP:   begin tb_cmd_valid = 1'b1; tb_cmd = T_LOOKUP; end
            S_INS:   begin tb_cmd_valid = 1'b1; tb_cmd = T_INSERT; end
            S_DELTB: begin tb_cmd_valid = 1'b1; tb_cmd = T_REMOVE; end
            S_UPD:   begin tb_cmd_valid = 1'b1; tb_cmd = T_UPDATE; end
            default: ;
        endcase
    end

    // ------------------------------------------------------- handshakes
    wire idle = (state == S_IDLE);
    assign ctl_ready  = idle;
    assign snap_ready = idle && !ctl_valid;
    assign ev_ready   = idle && !ctl_valid && !snap_valid;
    assign busy       = !idle;
    assign clr_all    = (state == S_CLR);

    // stale: seq <= snapshot seq (wrap-safe signed distance)
    wire stale = !e_snap && stale_armed && ($signed(e_seq - snap_seq_q) <= 0);
    wire filtered = cfg_filter_en && (e_instr != cfg_security_id);
    wire same_slot = (o_side == e_side) && (o_price == e_price);

    // -------------------------------------------------------------- FSM
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state          <= S_IDLE;
            last_seq       <= '0;
            last_seq_valid <= 1'b0;
            pkt_complete   <= 1'b0;
            stale_armed    <= 1'b0;
            snap_seq_q     <= '0;
            flag_tbl_full  <= 1'b0;
            cnt_unknown    <= '0;
            cnt_dup_add    <= '0;
            cnt_stale      <= '0;
        end else begin
            if (seq_invalidate && idle) last_seq_valid <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (ctl_valid) begin
                        ctl_op_q  <= ctl_op;
                        ctl_seq_q <= ctl_seq;
                        state     <= ctl_op ? S_CTLEND : S_CLR;
                    end else if (snap_valid) begin
                        e_seq   <= snap_seq_q;
                        e_instr <= snap_instr;
                        e_oid   <= snap_oid;
                        e_price <= snap_price;
                        e_qty   <= snap_qty;
                        e_act   <= ACT_ADD;
                        e_side  <= snap_side;
                        e_last  <= 1'b0;
                        e_snap  <= 1'b1;
                        state   <= S_DEC;
                    end else if (ev_valid) begin
                        e_seq   <= i_seq;
                        e_instr <= i_instr;
                        e_oid   <= i_oid;
                        e_price <= i_price;
                        e_qty   <= i_qty;
                        e_act   <= i_act;
                        e_side  <= i_side;
                        e_last  <= ev_last;
                        e_snap  <= 1'b0;
                        state   <= S_DEC;
                    end
                end

                S_CLR: begin   // clr_all is high this cycle
                    snap_seq_q     <= ctl_seq_q;
                    stale_armed    <= DROP_STALE;
                    last_seq_valid <= 1'b0;
                    pkt_complete   <= 1'b0;
                    flag_tbl_full  <= 1'b0;
                    cnt_unknown    <= '0;
                    cnt_dup_add    <= '0;
                    cnt_stale      <= '0;
                    state          <= S_IDLE;
                end

                S_CTLEND: begin
                    last_seq       <= ctl_seq_q;
                    last_seq_valid <= 1'b1;
                    pkt_complete   <= 1'b1;
                    state          <= S_IDLE;
                end

                S_DEC: begin
                    if (stale) begin
                        cnt_stale <= cnt_stale + 1'b1;
                        state     <= S_IDLE;
                    end else begin
                        if (!e_snap && stale_armed) stale_armed <= 1'b0;
                        if (e_act == 3'd0 || e_act > ACT_DEL || filtered)
                            state <= e_snap ? S_IDLE : S_DONE;
                        else
                            state <= S_LKP;
                    end
                end

                S_LKP:  if (tb_cmd_ready) state <= S_LKPW;

                S_LKPW: begin
                    if (tb_rsp_valid) begin
                        o_side  <= tb_rsp_side;
                        o_price <= tb_rsp_price;
                        o_qty   <= tb_rsp_qty;
                        case (e_act)
                            ACT_ADD: begin
                                if (tb_rsp_found) begin
                                    cnt_dup_add <= cnt_dup_add + 1'b1;
                                    state       <= S_MOD;
                                end else begin
                                    state <= S_INS;
                                end
                            end
                            ACT_CHG: begin
                                if (tb_rsp_found) state <= S_MOD;
                                else begin
                                    cnt_unknown <= cnt_unknown + 1'b1;
                                    state       <= e_snap ? S_IDLE : S_DONE;
                                end
                            end
                            default: begin   // ACT_DEL
                                if (tb_rsp_found) state <= S_DELLV;
                                else begin
                                    cnt_unknown <= cnt_unknown + 1'b1;
                                    state       <= e_snap ? S_IDLE : S_DONE;
                                end
                            end
                        endcase
                    end
                end

                // ---- new order: table first, then the price level
                S_INS:  if (tb_cmd_ready) state <= S_INSW;
                S_INSW: begin
                    if (tb_rsp_valid) begin
                        if (tb_rsp_full) begin
                            flag_tbl_full <= 1'b1;
                            state         <= e_snap ? S_IDLE : S_DONE;
                        end else begin
                            state <= S_ADDLV;
                        end
                    end
                end
                S_ADDLV: state <= e_snap ? S_IDLE : S_DONE;

                // ---- delete: level first (stored values), then the table
                S_DELLV:  state <= S_DELTB;
                S_DELTB:  if (tb_cmd_ready) state <= S_DELTBW;
                S_DELTBW: if (tb_rsp_valid) state <= e_snap ? S_IDLE : S_DONE;

                // ---- modify an existing order
                S_MOD:     state <= same_slot ? S_MODSAME : S_MODDEL;
                S_MODSAME: state <= S_UPD;
                S_MODDEL:  state <= S_MODADD;
                S_MODADD:  state <= S_UPD;
                S_UPD:     if (tb_cmd_ready) state <= S_UPDW;
                S_UPDW:    if (tb_rsp_valid) state <= e_snap ? S_IDLE : S_DONE;

                S_DONE: begin
                    last_seq       <= e_seq;
                    last_seq_valid <= 1'b1;
                    pkt_complete   <= e_last;
                    state          <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
