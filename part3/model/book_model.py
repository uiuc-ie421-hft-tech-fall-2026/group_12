#!/usr/bin/env python3
"""Reference model for the Part 3 order book (order_book / order_book_engine).

Three layers:

  BookModel    one order-level book, behaviourally identical to order_book.sv
               (same Add/Change/Delete rules, same capacity/eviction policy,
               same stale-event filter, same last_seq rule).
  EngineModel  two BookModels + active/recovery roles + switch, identical to
               order_book_engine.sv.
  Scenario     builds a testbench command script AND the expected output file
               in lock step, by running every command through an EngineModel.

Event word layout (cme_ingest / README "Part 1 output contract"):
  [31:0] seq  [79:48] SecurityID  [143:80] OrderID  [207:144] price (signed)
  [239:208] qty  [242:240] action (0 none,1 add,2 change,3 delete)
  [243] side (0 bid,1 ask)  [244] SOP
"""
from __future__ import annotations

import os

DEF_LEVELS = int(os.environ.get("P3_LEVELS", 32))
DEF_QW = int(os.environ.get("P3_QW", 40))
DEF_CW = int(os.environ.get("P3_CW", 16))

M32 = (1 << 32) - 1
M64 = (1 << 64) - 1


def s64(x: int) -> int:
    x &= M64
    return x - (1 << 64) if x >> 63 else x


def s32(x: int) -> int:
    x &= M32
    return x - (1 << 32) if x >> 31 else x


def make_word(seq, instr, oid, price, qty, action, side, sop=0) -> int:
    w = seq & M32
    w |= (instr & M32) << 48
    w |= (oid & M64) << 80
    w |= (price & M64) << 144
    w |= (qty & M32) << 208
    w |= (action & 7) << 240
    w |= (side & 1) << 243
    w |= (sop & 1) << 244
    return w


def parse_word(w: int) -> dict:
    return dict(
        seq=w & M32,
        instr=(w >> 48) & M32,
        oid=(w >> 80) & M64,
        price=s64(w >> 144),
        qty=(w >> 208) & M32,
        action=(w >> 240) & 7,
        side=(w >> 243) & 1,
    )


def make_event(seq, instr, oid, price, qty, action, side, last=1, sop=0) -> dict:
    ev = parse_word(make_word(seq, instr, oid, price, qty, action, side, sop))
    ev["word"] = make_word(seq, instr, oid, price, qty, action, side, sop)
    ev["last"] = last
    return ev


def event_from_word(w: int, last: int) -> dict:
    ev = parse_word(w)
    ev["word"] = w
    ev["last"] = last
    return ev


# ============================================================== one side
class Side:
    def __init__(self, is_bid, levels, qw, cw):
        self.is_bid, self.levels = is_bid, levels
        self.qmask, self.cmask = (1 << qw) - 1, (1 << cw) - 1
        self.reset()

    def reset(self):
        self.lv = []          # [price, qty, count], best first
        self.ovf = False
        self.err = False

    def _better(self, a, b):  # is price a strictly better than b
        return a > b if self.is_bid else a < b

    def op(self, price, dq, dc):
        """dq: quantity delta (any int, taken mod 2**QW), dc: +1 / -1 / 0."""
        for i, (p, q, c) in enumerate(self.lv):
            if p == price:
                c2 = (c + dc) & self.cmask
                if c2 == 0:
                    del self.lv[i]
                else:
                    self.lv[i] = [p, (q + dq) & self.qmask, c2]
                return
        if dc > 0:
            pos = sum(1 for p, _, _ in self.lv if self._better(p, price))
            if pos >= self.levels:           # worse than every stored level
                self.ovf = True
                return
            if len(self.lv) == self.levels:  # evict the worst level
                self.ovf = True
                self.lv.pop()
            self.lv.insert(pos, [price, dq & self.qmask, dc & self.cmask])
        else:
            self.err = True


# ============================================================== one book
class BookModel:
    def __init__(self, sec_id=501, filter_en=True, levels=DEF_LEVELS, topn=5, nodes=4096,
                 qw=DEF_QW, cw=DEF_CW, drop_stale=True):
        self.sec_id, self.filter_en = sec_id, filter_en
        self.levels, self.topn, self.nodes = levels, topn, nodes
        self.qw, self.cw, self.drop_stale = qw, cw, drop_stale
        self.bid = Side(True, levels, qw, cw)
        self.ask = Side(False, levels, qw, cw)
        self.orders = {}
        self.last_seq, self.last_valid, self.pkt_complete = 0, False, False
        self.snap_seq, self.stale_armed = 0, False
        self.tbl_full = False
        self.cnt_unknown = self.cnt_dup = self.cnt_stale = 0

    # ---- control
    def begin(self, seq):
        self.bid.reset()
        self.ask.reset()
        self.orders = {}
        self.snap_seq = seq & M32
        self.stale_armed = self.drop_stale
        self.last_valid = False
        self.pkt_complete = False
        self.tbl_full = False
        self.cnt_unknown = self.cnt_dup = self.cnt_stale = 0

    def end(self, seq):
        self.last_seq, self.last_valid, self.pkt_complete = seq & M32, True, True

    def invalidate(self):
        self.last_valid = False

    def snap_record(self, oid, side, price, qty, instr):
        self._apply(dict(seq=self.snap_seq, instr=instr, oid=oid, price=price, qty=qty,
                         action=1, side=side, last=0), snap=True)

    # ---- events
    def event(self, ev):
        self._apply(ev, snap=False)

    def _side(self, s):
        return self.ask if s else self.bid

    def _apply(self, ev, snap):
        if not snap:
            if self.stale_armed and s32((ev["seq"] - self.snap_seq) & M32) <= 0:
                self.cnt_stale += 1
                return
            if self.stale_armed:
                self.stale_armed = False
        act = ev["action"]
        filtered = self.filter_en and ev["instr"] != self.sec_id
        if act == 0 or act > 3 or filtered:
            self._done(ev, snap)
            return
        oid, es, ep, eq = ev["oid"], ev["side"], ev["price"], ev["qty"]
        found = oid in self.orders
        if found:
            os_, op_, oq = self.orders[oid]
        qm = (1 << self.qw) - 1
        if act == 1 and not found:
            if len(self.orders) >= self.nodes:
                self.tbl_full = True
                self._done(ev, snap)
                return
            self.orders[oid] = (es, ep, eq)
            self._side(es).op(ep, eq, +1)
        elif act == 3:
            if not found:
                self.cnt_unknown += 1
            else:
                self._side(os_).op(op_, -oq, -1)
                del self.orders[oid]
        else:  # change, or add of a known order
            if not found:
                self.cnt_unknown += 1
            else:
                if act == 1:
                    self.cnt_dup += 1
                if os_ == es and op_ == ep:
                    self._side(es).op(ep, (eq - oq) & qm, 0)
                else:
                    self._side(os_).op(op_, -oq, -1)
                    self._side(es).op(ep, eq, +1)
                self.orders[oid] = (es, ep, eq)
        self._done(ev, snap)

    def _done(self, ev, snap):
        if not snap:
            self.last_seq, self.last_valid = ev["seq"] & M32, True
            self.pkt_complete = bool(ev["last"])

    # ---- views
    def top(self):
        b = [tuple(x) for x in self.bid.lv[: self.topn]]
        a = [tuple(x) for x in self.ask.lv[: self.topn]]
        return b, a

    def snapshot(self):
        """All live orders as (oid, side, price, qty); plus nothing else."""
        return [(oid, s, p, q) for oid, (s, p, q) in self.orders.items()]

    def flags(self):
        return dict(ovf=int(self.bid.ovf or self.ask.ovf), err=int(self.bid.err or self.ask.err),
                    full=int(self.tbl_full), unknown=self.cnt_unknown, dup=self.cnt_dup,
                    stale=self.cnt_stale, orders=len(self.orders),
                    bl=len(self.bid.lv), al=len(self.ask.lv))

    def ideal_levels(self):
        """Brute force levels straight from the order dict (for cross-checks)."""
        agg = {}
        for s, p, q in self.orders.values():
            e = agg.setdefault((s, p), [0, 0])
            e[0] += q
            e[1] += 1
        bids = sorted(((p, v[0], v[1]) for (s, p), v in agg.items() if s == 0), key=lambda t: -t[0])
        asks = sorted(((p, v[0], v[1]) for (s, p), v in agg.items() if s == 1), key=lambda t: t[0])
        return bids, asks


# ============================================================== engine
class EngineModel:
    def __init__(self, **kw):
        self.books = [BookModel(**kw), BookModel(**kw)]
        self.act = 0
        self.view_rec = False
        self.book_valid_in = True

    @property
    def rec(self):
        return 1 - self.act

    def viewed(self):
        return self.books[self.rec if self.view_rec else self.act]

    def switch(self):
        if not self.books[self.rec].last_valid:
            return False
        old = self.act
        self.act = 1 - self.act
        self.books[old].invalidate()
        return True


# ============================================================== scenario
def fmt_levels(lv):
    return "".join(f" {p} {q} {c}" for p, q, c in lv)


class Scenario:
    """Collects script lines and the expected output lines in lock step."""

    def __init__(self, **model_kw):
        self.m = EngineModel(**model_kw)
        self.script, self.expect = [], []

    # drivers ---------------------------------------------------------------
    def E(self, ev):
        self.script.append(f"E {ev['word']:064x} {ev['last']}")
        self.m.books[self.m.act].event(ev)

    def R(self, ev):
        self.script.append(f"R {ev['word']:064x} {ev['last']}")
        self.m.books[self.m.rec].event(ev)

    def B(self, seq):
        self.script.append(f"B {seq & M32:x}")
        self.m.books[self.m.rec].begin(seq)

    def O(self, oid, side, price, qty, instr):
        self.script.append(f"O {oid:x} {side} {price & M64:x} {qty:x} {instr:x}")
        self.m.books[self.m.rec].snap_record(oid, side, price, qty, instr)

    def N(self, seq):
        self.script.append(f"N {seq & M32:x}")
        self.m.books[self.m.rec].end(seq)

    def load_snapshot(self, seq, orders, instr, rng=None):
        orders = list(orders)
        if rng is not None:
            rng.shuffle(orders)
        self.B(seq)
        for oid, s, p, q in orders:
            self.O(oid, s, p, q, instr)
        self.N(seq)

    def W(self):
        self.script.append("W")
        ok = self.m.switch()
        self.expect.append("W done" if ok else "W reject")

    def V(self, v):
        self.script.append(f"V {int(v)}")
        self.m.view_rec = bool(v)

    def K(self, v):
        self.script.append(f"K {int(v)}")
        self.m.book_valid_in = bool(v)

    def D(self, tag):
        self.script.append(f"D {tag}")
        b = self.m.viewed()
        tv = int(b.last_valid and (self.m.view_rec or self.m.book_valid_in))
        bids, asks = b.top()
        self.expect.append(
            f"D {tag} {tv} {b.last_seq if b.last_valid else -1} {len(bids)} {len(asks)}"
            + fmt_levels(bids) + fmt_levels(asks))

    def F(self, tag):
        self.script.append(f"F {tag}")
        f = self.m.viewed().flags()
        self.expect.append(
            f"F {tag} {f['ovf']} {f['err']} {f['full']} {f['unknown']} {f['dup']} "
            f"{f['stale']} {f['orders']} {f['bl']} {f['al']}")

    # output ----------------------------------------------------------------
    def write(self, script_path, expect_path):
        with open(script_path, "w") as f:
            f.write("\n".join(self.script) + "\n")
        with open(expect_path, "w") as f:
            f.write("\n".join(self.expect) + ("\n" if self.expect else ""))
