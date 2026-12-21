`timescale 1ns/1ps

// OrderID -> {side, price, qty} table for the order-level (MBO) book.
//
// Separate-chaining hash table built from block RAMs:
//   head_mem  [bucket]  -> index of first node in the chain (+ head_valid flop)
//   key_mem   [node]    -> 64-bit OrderID
//   pay_mem   [node]    -> {side, price, qty}
//   nxt_mem   [node]    -> {valid, next node}   (also links the free list)
// Nodes come from a bump allocator first (alloc_cnt) and from a LIFO free list
// after deletes, so capacity is exactly 2**AW live orders and clearing the
// whole table takes one cycle (clear head_valid, alloc_cnt, free list).
//
// Commands (one at a time, handshake: cmd_valid when cmd_ready):
//   LOOKUP  key            -> rsp_found (+ stored side/price/qty)
//   INSERT  payload        -> adds the key of the LAST lookup (must have missed)
//   UPDATE  payload        -> rewrites the node found by the LAST lookup
//   REMOVE                 -> deletes the node found by the LAST lookup
// INSERT/UPDATE/REMOVE rely on the context saved by the preceding LOOKUP.
module order_table #(
    parameter int AW = 12,   // node index bits  -> 2**AW live orders
    parameter int BW = 10,   // bucket index bits -> 2**BW hash buckets
    parameter int PW = 64
) (
    input  logic          clk,
    input  logic          rst_n,
    input  logic          clear,

    input  logic          cmd_valid,
    output logic          cmd_ready,
    input  logic [1:0]    cmd,
    input  logic [63:0]   key,
    input  logic          in_side,
    input  logic [PW-1:0] in_price,
    input  logic [31:0]   in_qty,

    output logic          rsp_valid,   // one-cycle pulse when a command finishes
    output logic          rsp_found,
    output logic          rsp_full,    // INSERT failed: no free node
    output logic          rsp_side,
    output logic [PW-1:0] rsp_price,
    output logic [31:0]   rsp_qty,
    output logic [AW:0]   live_count
);
    localparam int NODES   = 1 << AW;
    localparam int BUCKETS = 1 << BW;
    localparam int PAYW    = 1 + PW + 32;

    localparam logic [1:0] CMD_LOOKUP = 2'd0;
    localparam logic [1:0] CMD_INSERT = 2'd1;
    localparam logic [1:0] CMD_UPDATE = 2'd2;
    localparam logic [1:0] CMD_REMOVE = 2'd3;

    typedef enum logic [3:0] {
        S_IDLE, S_LK_HEAD, S_LK_NODE, S_INS_A0, S_INS_A1, S_INS_WR,
        S_UPD, S_RM_UNLINK, S_RM_FREE, S_RSP
    } state_t;
    state_t state;

    function automatic logic [BW-1:0] hash_key(input logic [63:0] k);
        logic [BW-1:0]  h;
        logic [127:0]   kk;
        begin
            kk = {64'd0, k};
            h  = '0;
            for (int i = 0; i < 64; i += BW) h = h ^ kk[i +: BW];
            hash_key = h;
        end
    endfunction

    // ---------------------------------------------------------------- state
    logic [63:0]     key_q;
    logic [BW-1:0]   h_q;
    logic [PAYW-1:0] pay_q, pay_found_q;
    logic            found_q, full_q;
    logic [AW-1:0]   cur_q, found_idx, pred_q, new_idx, head_saved_q;
    logic [AW:0]     found_nxt;
    logic            pred_is_head, head_present_q;

    logic [AW:0]     alloc_cnt;
    logic [AW-1:0]   free_head;
    logic            free_valid;

    logic [BUCKETS-1:0] head_valid;

    // ------------------------------------------------------------- memories
    logic [AW-1:0]   head_mem [0:BUCKETS-1];
    logic [63:0]     key_mem  [0:NODES-1];
    logic [PAYW-1:0] pay_mem  [0:NODES-1];
    logic [AW:0]     nxt_mem  [0:NODES-1];

    logic [AW-1:0]   rd_head;
    logic [63:0]     rd_key;
    logic [PAYW-1:0] rd_pay;
    logic [AW:0]     rd_nxt;

    logic [BW-1:0]   head_raddr;
    logic [AW-1:0]   node_raddr;

    logic            head_we, key_we, pay_we, nxt_we;
    logic [BW-1:0]   head_waddr;
    logic [AW-1:0]   head_wdata;
    logic [AW-1:0]   pay_waddr, nxt_waddr;
    logic [PAYW-1:0] pay_wdata;
    logic [AW:0]     nxt_wdata;

    // synchronous (registered) reads, read-first on address collisions
    always_ff @(posedge clk) begin
        rd_head <= head_mem[head_raddr];
        rd_key  <= key_mem[node_raddr];
        rd_pay  <= pay_mem[node_raddr];
        rd_nxt  <= nxt_mem[node_raddr];
    end

    always_ff @(posedge clk) if (head_we) head_mem[head_waddr] <= head_wdata;
    always_ff @(posedge clk) if (key_we)  key_mem[new_idx]     <= key_q;
    always_ff @(posedge clk) if (pay_we)  pay_mem[pay_waddr]   <= pay_wdata;
    always_ff @(posedge clk) if (nxt_we)  nxt_mem[nxt_waddr]   <= nxt_wdata;

    // read addresses / write controls decoded from the state
    always_comb begin
        head_we    = 1'b0;
        head_waddr = h_q;
        head_wdata = new_idx;
        key_we     = 1'b0;
        pay_we     = 1'b0;
        pay_waddr  = new_idx;
        pay_wdata  = pay_q;
        nxt_we     = 1'b0;
        nxt_waddr  = new_idx;
        nxt_wdata  = {head_present_q, head_saved_q};
        node_raddr = '0;
        head_raddr = (state == S_IDLE) ? hash_key(key) : h_q;

        case (state)
            S_LK_HEAD: node_raddr = rd_head;
            S_LK_NODE: node_raddr = rd_nxt[AW-1:0];
            S_INS_A0:  node_raddr = free_head;
            S_INS_WR: begin
                head_we = 1'b1;
                key_we  = 1'b1;
                pay_we  = 1'b1;
                nxt_we  = 1'b1;
            end
            S_UPD: begin
                pay_we    = 1'b1;
                pay_waddr = found_idx;
            end
            S_RM_UNLINK: begin
                if (pred_is_head) begin
                    if (found_nxt[AW]) begin
                        head_we    = 1'b1;
                        head_waddr = h_q;
                        head_wdata = found_nxt[AW-1:0];
                    end
                end else begin
                    nxt_we    = 1'b1;
                    nxt_waddr = pred_q;
                    nxt_wdata = found_nxt;
                end
            end
            S_RM_FREE: begin
                nxt_we    = 1'b1;
                nxt_waddr = found_idx;
                nxt_wdata = {free_valid, free_head};
            end
            default: ;
        endcase
    end

    // ------------------------------------------------------------------ FSM
    always_ff @(posedge clk) begin
        if (!rst_n || clear) begin
            state      <= S_IDLE;
            head_valid <= '0;
            alloc_cnt  <= '0;
            free_valid <= 1'b0;
            live_count <= '0;
            found_q    <= 1'b0;
            full_q     <= 1'b0;
        end else begin
            case (state)
                S_IDLE: begin
                    if (cmd_valid) begin
                        case (cmd)
                            CMD_LOOKUP: begin
                                key_q <= key;
                                h_q   <= hash_key(key);
                                state <= S_LK_HEAD;
                            end
                            CMD_INSERT: begin
                                pay_q  <= {in_side, in_price, in_qty};
                                full_q <= 1'b0;
                                state  <= S_INS_A0;
                            end
                            CMD_UPDATE: begin
                                pay_q <= {in_side, in_price, in_qty};
                                state <= S_UPD;
                            end
                            default: state <= S_RM_UNLINK; // CMD_REMOVE
                        endcase
                    end
                end

                S_LK_HEAD: begin
                    pred_is_head   <= 1'b1;
                    found_q        <= 1'b0;
                    full_q         <= 1'b0;
                    head_present_q <= head_valid[h_q];
                    if (head_valid[h_q]) begin
                        head_saved_q <= rd_head;
                        cur_q        <= rd_head;
                        state        <= S_LK_NODE;
                    end else begin
                        state <= S_RSP;
                    end
                end

                S_LK_NODE: begin
                    if (rd_key == key_q) begin
                        found_q     <= 1'b1;
                        found_idx   <= cur_q;
                        found_nxt   <= rd_nxt;
                        pay_found_q <= rd_pay;
                        state       <= S_RSP;
                    end else if (rd_nxt[AW]) begin
                        pred_q       <= cur_q;
                        pred_is_head <= 1'b0;
                        cur_q        <= rd_nxt[AW-1:0];
                    end else begin
                        state <= S_RSP;
                    end
                end

                S_INS_A0: begin
                    if (free_valid) begin
                        new_idx <= free_head;
                        state   <= S_INS_A1;
                    end else if (!alloc_cnt[AW]) begin
                        new_idx   <= alloc_cnt[AW-1:0];
                        alloc_cnt <= alloc_cnt + 1'b1;
                        state     <= S_INS_WR;
                    end else begin
                        full_q <= 1'b1;
                        state  <= S_RSP;
                    end
                end

                S_INS_A1: begin
                    free_head  <= rd_nxt[AW-1:0];
                    free_valid <= rd_nxt[AW];
                    state      <= S_INS_WR;
                end

                S_INS_WR: begin
                    head_valid[h_q] <= 1'b1;
                    live_count      <= live_count + 1'b1;
                    state           <= S_RSP;
                end

                S_UPD: state <= S_RSP;

                S_RM_UNLINK: begin
                    if (pred_is_head && !found_nxt[AW])
                        head_valid[h_q] <= 1'b0;
                    state <= S_RM_FREE;
                end

                S_RM_FREE: begin
                    free_head  <= found_idx;
                    free_valid <= 1'b1;
                    live_count <= live_count - 1'b1;
                    state      <= S_RSP;
                end

                default: state <= S_IDLE; // S_RSP
            endcase
        end
    end

    assign cmd_ready = (state == S_IDLE);
    assign rsp_valid = (state == S_RSP);
    assign rsp_found = found_q;
    assign rsp_full  = full_q;
    assign rsp_side  = pay_found_q[PAYW-1];
    assign rsp_price = pay_found_q[32 +: PW];
    assign rsp_qty   = pay_found_q[31:0];
endmodule
