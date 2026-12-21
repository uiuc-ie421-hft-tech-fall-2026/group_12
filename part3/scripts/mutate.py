#!/usr/bin/env python3
"""Mutation check: inject one deliberate bug at a time into a COPY of the RTL
and confirm the regression notices.  A mutant that survives means a test gap."""
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# (name, file, old, new, suites that should catch it)
MUTANTS = [
    ("asks sorted the wrong way", "book_side.sv",
     "$signed(r_px) < $signed(op_price)", "$signed(r_px) > $signed(op_price)", ["directed"]),
    ("bids compared unsigned", "book_side.sv",
     "($signed(r_px) > $signed(op_price))", "(r_px > op_price)", ["directed"]),
    ("level count not decremented", "order_book.sv",
     "lv_dcnt  = {CW{1'b1}};", "lv_dcnt  = '0;", ["directed"]),
    ("change quantity delta reversed", "order_book.sv",
     "lv_dqty  = e_qty_x - o_qty_x;", "lv_dqty  = o_qty_x - e_qty_x;", ["directed"]),
    ("delete trusts event price", "order_book.sv",
     "                lv_side  = o_side;\n                lv_price = o_price;\n                lv_dqty  = -o_qty_x;\n                lv_dcnt  = {CW{1'b1}};",
     "                lv_side  = (state == S_DELLV) ? e_side : o_side;\n                lv_price = (state == S_DELLV) ? e_price : o_price;\n                lv_dqty  = -o_qty_x;\n                lv_dcnt  = {CW{1'b1}};", ["directed"]),
    ("stale boundary off by one (seq == S applied)", "order_book.sv",
     "($signed(e_seq - snap_seq_q) <= 0)", "($signed(e_seq - snap_seq_q) < 0)", ["property"]),
    ("snapshot END does not stamp last_seq", "order_book.sv",
     "last_seq       <= ctl_seq_q;", "last_seq       <= last_seq;", ["property", "recovery"]),
    ("hash chain unlink loses successor", "order_table.sv",
     "                    nxt_we    = 1'b1;\n                    nxt_waddr = pred_q;\n                    nxt_wdata = found_nxt;",
     "                    nxt_we    = 1'b0;\n                    nxt_waddr = pred_q;\n                    nxt_wdata = found_nxt;", ["random"]),
    ("free list link broken", "order_table.sv",
     "nxt_wdata = {free_valid, free_head};", "nxt_wdata = {1'b0, free_head};", ["random"]),
    ("hash insert forgets old chain head", "order_table.sv",
     "nxt_wdata  = {head_present_q, head_saved_q};", "nxt_wdata  = {1'b0, head_saved_q};", ["random"]),
    ("old active book stays 'valid' after switch", "order_book_engine.sv",
     "b_seq_inv[act] <= 1'b1;", "b_seq_inv[act] <= 1'b0;", ["recovery"]),
    ("switch does not wait for books to drain", "order_book_engine.sv",
     "end else if (sw_pending && !b_busy[0] && !b_busy[1]) begin", "end else if (sw_pending) begin", ["recovery", "handshake"]),
    ("shared level adder subtracts instead of adds", "book_side.sv",
     "wire [QW-1:0] new_qty  = m_qty + op_dqty;", "wire [QW-1:0] new_qty  = m_qty - op_dqty;", ["directed"]),
    ("unknown change creates the order", "order_book.sv",
     "                                if (tb_rsp_found) state <= S_MOD;\n                                else begin",
     "                                if (tb_rsp_found) state <= S_MOD;\n                                else if (1'b1) begin state <= S_INS; end else begin", ["directed"]),
]


def run_one(n):
    name, fname, old, new, suites = MUTANTS[n]
    work = f"/tmp/claude-0/s/867404944337/scratchpad/mut{n}"
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work + "/sim")
    shutil.copytree(f"{ROOT}/rtl", work + "/rtl")
    src = open(f"{work}/rtl/{fname}").read()
    if old not in src:
        return n, "PATTERN-NOT-FOUND", name, fname, suites
    open(f"{work}/rtl/{fname}", "w").write(src.replace(old, new, 1))
    env = dict(os.environ, P3_RTL=work + "/rtl", P3_SIM=work + "/sim", P3_QUICK="1", P3_SIM_TIMEOUT="30", P3_FAILFAST="1")
    r = subprocess.run([sys.executable, "-I", f"{ROOT}/scripts/run_tests.py", *suites],
                       capture_output=True, text=True, env=env)
    shutil.rmtree(work, ignore_errors=True)
    return n, ("CAUGHT" if r.returncode else "SURVIVED"), name, fname, suites


def main():
    from concurrent.futures import ThreadPoolExecutor
    ids = [int(a) for a in sys.argv[1:]] or list(range(len(MUTANTS)))
    survivors = []
    with ThreadPoolExecutor(max_workers=2) as ex:
        for n, status, name, fname, suites in ex.map(run_one, ids):
            print(f"[{n:2d}] {status:8s} {name}  ({fname}; ran {','.join(suites)})", flush=True)
            if status != "CAUGHT":
                survivors.append(name)
    print(f"\n{len(ids) - len(survivors)} of {len(ids)} mutants caught", flush=True)
    if survivors:
        print("SURVIVORS:", survivors, flush=True)
        sys.exit(1)


if __name__ == "__main__":
    main()
