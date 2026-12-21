#!/usr/bin/env python3
"""Part 3 regression.  Usage: run_tests.py [suite ...]   (default: all)

  dataset    golden Top-N test on every CME dataset case x every instrument
  directed   hand-written corner cases (ordering, price moves, dup/unknown ops, ...)
  random     random streams on a tiny config (collisions, level overflow, table full)
  property   snapshot(S) + events > S  ==  all events from the start
  recovery   full engine flow: gap -> snapshot -> replay -> atomic switch (x2)
  handshake  same streams with random idle gaps on every interface
"""
import csv
import glob
import os
import random
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "model"))
from book_model import *  # noqa: E402

RTLDIR = os.environ.get("P3_RTL", f"{ROOT}/rtl")
RTL = [f"{RTLDIR}/{f}" for f in ("book_side.sv", "order_table.sv", "order_book.sv", "order_book_engine.sv")]
TB = f"{ROOT}/tb/tb_engine.sv"
SIM = os.environ.get("P3_SIM", f"{ROOT}/sim")
QUICK = bool(os.environ.get("P3_QUICK"))
SIM_TIMEOUT = int(os.environ.get("P3_SIM_TIMEOUT", 180))
LEAN = bool(os.environ.get("P3_LEAN"))   # LEVELS=20 PW=48 QW=32 CW=12 (model reads P3_LEVELS/QW/CW)
DATA = f"{ROOT}/data/cme/cases"
os.makedirs(SIM, exist_ok=True)

_compiled = {}


def compile_tb(name="default", **params):
    """Compile the testbench once per parameter set; returns the .vvp path."""
    if name in _compiled:
        return _compiled[name]
    out = f"{SIM}/tb_{name}.vvp"
    if LEAN and name == "default":
        params = dict(LEVELS=20, PW=48, QW=32, CW=12, **params)
    cmd = ["iverilog", "-g2012", "-o", out]
    for k, v in params.items():
        cmd.append(f"-Ptb_engine.{k}={v}")
    cmd += [TB] + RTL
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        print(r.stdout, r.stderr)
        raise SystemExit("compile failed")
    _compiled[name] = out
    return out


def run(vvp, sc, tag, instr=501, gap=0, filt=1):
    """Run a Scenario on the RTL; return (ok, first_diff)."""
    cmd_f, exp_f, out_f = f"{SIM}/{tag}.cmd", f"{SIM}/{tag}.exp", f"{SIM}/{tag}.out"
    sc.write(cmd_f, exp_f)
    try:
        r = subprocess.run(["vvp", "-n", vvp, f"+SCRIPT={cmd_f}", f"+OUT={out_f}",
                            f"+INSTR={instr}", f"+FILTER={filt}", f"+GAP={gap}"],
                           capture_output=True, text=True, timeout=SIM_TIMEOUT)
    except subprocess.TimeoutExpired:
        return False, f"simulation hung (> {SIM_TIMEOUT}s)"
    if r.returncode or "TB done" not in r.stdout:
        return False, f"sim failed: {r.stdout[-300:]} {r.stderr[-300:]}"
    got = open(out_f).read().split("\n")
    exp = open(exp_f).read().split("\n")
    if got == exp:
        for ext in ("cmd", "exp", "out"):
            os.remove(f"{SIM}/{tag}.{ext}")
        return True, ""
    for i, (g, e) in enumerate(zip(got, exp)):
        if g != e:
            return False, f"line {i}: RTL  {g}\n           MODEL {e}"
    return False, f"length differs: RTL {len(got)} lines, MODEL {len(exp)} lines"


class Results:
    def __init__(self):
        self.ok = self.bad = 0
        self.fail = []

    def add(self, name, ok, msg=""):
        if ok:
            self.ok += 1
        else:
            self.bad += 1
            self.fail.append((name, msg))
            print(f"  FAIL {name}\n       {msg}", flush=True)
            if os.environ.get("P3_FAILFAST"):
                sys.exit(1)


# ---------------------------------------------------------------- helpers
def load_case(case):
    rows = list(csv.DictReader(open(f"{DATA}/{case}/expected.csv")))
    return [event_from_word(int(r["tdata_hex"], 16), int(r["tlast"])) for r in rows]


def stream_scenario(events, instr, dump_every=True, **kw):
    sc = Scenario(sec_id=instr, **kw)
    for i, ev in enumerate(events):
        sc.E(ev)
        if dump_every:
            sc.D(i)
    sc.D(len(events))
    sc.F(len(events))
    return sc


# ------------------------------------------------------------------ suites
def suite_dataset(res):
    vvp = compile_tb()
    cases = sorted(os.path.basename(p) for p in glob.glob(f"{DATA}/*"))
    t0, n = time.time(), 0
    for case in cases:
        events = load_case(case)
        instrs = sorted({e["instr"] for e in events if e["action"] != 0}) or [501]
        for ins in instrs:
            sc = stream_scenario(events, ins)
            ok, msg = run(vvp, sc, f"ds_{case}_{ins}", instr=ins)
            res.add(f"dataset/{case}/instr{ins}", ok, msg)
            n += 1
    # an instrument that never appears: every event must be skipped, book stays empty
    sc = stream_scenario(load_case("stress_4096_packets")[:400], 999)
    ok, msg = run(vvp, sc, "ds_absent_instr", instr=999)
    res.add("dataset/absent_instrument_999", ok, msg)
    # filter disabled on a single-instrument case
    sc = Scenario(sec_id=501, filter_en=False)
    for i, ev in enumerate(load_case("002_bid_and_ask_same_group")):
        sc.E(ev)
        sc.D(i)
    ok, msg = run(vvp, sc, "ds_nofilter", instr=501, filt=0)
    res.add("dataset/filter_disabled", ok, msg)
    print(f"  dataset: {n} (case, instrument) runs in {time.time()-t0:.0f}s")


def ev(seq, oid, side, price, qty, action, instr=501, last=1):
    return make_event(seq, instr, oid, price, qty, action, side, last)


def suite_directed(res):
    vvp = compile_tb()
    T = {}

    # ordering: bids descend, asks ascend, insert in the middle, equal prices aggregate
    e, s = [], 100
    for oid, side, px, q in [(1, 0, 100, 5), (2, 0, 102, 7), (3, 0, 101, 3), (4, 0, 101, 4),
                             (5, 1, 110, 2), (6, 1, 108, 9), (7, 1, 109, 1), (8, 1, 108, 1)]:
        e.append(ev(s, oid, side, px, q, 1)); s += 1
    T["ordering_and_aggregation"] = e

    # delete middle level / best level / last order of a level
    e = [ev(100, 1, 0, 100, 5, 1), ev(101, 2, 0, 101, 5, 1), ev(102, 3, 0, 102, 5, 1),
         ev(103, 2, 0, 101, 0, 3),            # remove middle level
         ev(104, 3, 0, 102, 0, 3),            # remove best level
         ev(105, 1, 0, 100, 0, 3)]            # remove last level -> empty
    T["delete_levels"] = e

    # change: qty only, qty to a different price (loses old level), side flip
    e = [ev(100, 1, 0, 100, 5, 1), ev(101, 2, 0, 100, 6, 1),
         ev(102, 1, 0, 100, 9, 2),            # same price, qty change
         ev(103, 2, 0, 105, 6, 2),            # price move to a new level
         ev(104, 1, 0, 105, 2, 2),            # price move onto an existing level
         ev(105, 2, 1, 120, 6, 2)]            # bid -> ask flip
    T["change_price_and_side"] = e

    # duplicate add (acts as change) and unknown change / delete
    e = [ev(100, 1, 0, 100, 5, 1), ev(101, 1, 0, 100, 8, 1), ev(102, 1, 0, 103, 4, 1),
         ev(103, 77, 0, 100, 1, 2), ev(104, 78, 0, 100, 0, 3), ev(105, 1, 0, 103, 0, 3)]
    T["dup_add_unknown_ops"] = e

    # negative prices sort below positive ones
    e = [ev(100, 1, 0, -50, 1, 1), ev(101, 2, 0, 10, 1, 1), ev(102, 3, 0, -10, 1, 1),
         ev(103, 4, 1, -5, 1, 1), ev(104, 5, 1, -50, 1, 1), ev(105, 6, 1, 7, 1, 1)]
    T["negative_prices"] = e

    # Delete must use the STORED side/price: wrong price and wrong side bit in the event
    e = [ev(100, 1, 0, 100, 5, 1), ev(101, 2, 1, 110, 7, 1), ev(102, 3, 0, 100, 4, 1),
         ev(103, 1, 0, 999, 0, 3),            # wrong price
         ev(104, 2, 0, 110, 0, 3),            # wrong side bit
         ev(105, 3, 1, 0, 0, 3)]              # wrong price AND side
    T["delete_uses_stored_values"] = e

    # no-book-update, other instrument, invalid action codes: only last_seq moves
    e = [ev(100, 1, 0, 100, 5, 1), ev(101, 0, 0, 0, 0, 0), ev(102, 9, 0, 100, 5, 1, instr=502),
         make_event(103, 501, 5, 5, 5, 5, 0), ev(104, 1, 0, 100, 5, 3)]
    T["skipped_events"] = e

    # extreme values: full 64-bit order ids, huge qty, max price, same oid hash neighbours
    big = 0xf123456789abcdef
    e = [ev(100, big, 0, 2**62, 0x7ffffffe, 1), ev(101, big ^ 1, 1, -2**62, 0x7ffffffe, 1),
         ev(102, 2**64 - 2, 0, 2**62, 0x7ffffffe, 1), ev(103, big, 0, 2**62, 0, 3)]
    T["extreme_values"] = e

    # sequence numbers around the 32-bit wrap, multi-event packets
    e = []
    for i, seq in enumerate([0xfffffffe, 0xfffffffe, 0xffffffff, 0, 0, 1]):
        e.append(ev(seq, 10 + i, i & 1, 100 + i, 1 + i, 1, last=int(i in (1, 2, 4, 5))))
    T["seq_wrap"] = e

    if LEAN:
        T.pop("extreme_values")      # needs the full 64-bit price
    for name, events in T.items():
        sc = stream_scenario(events, 501)
        ok, msg = run(vvp, sc, f"dir_{name}")
        res.add(f"directed/{name}", ok, msg)

    # brute-force cross check of the incremental level model for the directed streams
    for name, events in T.items():
        m = BookModel(sec_id=501)
        for e_ in events:
            m.event(e_)
        b, a = m.ideal_levels()
        mb, ma = m.top()
        ok = [tuple(x) for x in b[:5]] == mb and [tuple(x) for x in a[:5]] == ma
        res.add(f"directed/{name}/model_vs_bruteforce", ok, f"{b[:5]} vs {mb}")

    # small config: level overflow + table full + heavy hash collisions (4 buckets, 16 nodes)
    small = dict(LEVELS=4, TOPN=3, AW=4, BW=2)
    vsmall = compile_tb("small", **small)
    kw = dict(levels=4, topn=3, nodes=16, qw=40, cw=16)   # small TBs use the default RTL widths
    sc = Scenario(sec_id=501, **kw)
    s = 100
    for oid in range(1, 12):                       # 11 distinct bid prices -> overflow on 4 levels
        sc.E(ev(s, oid, 0, 100 + oid, 1, 1)); sc.D(s); s += 1
    for oid in range(1, 12):                       # deletes of evicted levels -> err flag
        sc.E(ev(s, oid, 0, 100 + oid, 0, 3)); sc.D(s); s += 1
    sc.F(s)
    ok, msg = run(vsmall, sc, "dir_small_overflow")
    res.add("directed/small_level_overflow", ok, msg)

    sc = Scenario(sec_id=501, **kw)
    s = 100
    for oid in range(1, 24):                       # 23 adds into 16 nodes -> table full
        sc.E(ev(s, oid, oid & 1, 100 + (oid % 3), 1, 1)); s += 1
    sc.D(s); sc.F(s)
    for oid in (3, 4, 5):                          # free three nodes
        sc.E(ev(s, oid, oid & 1, 100 + (oid % 3), 0, 3)); s += 1
    for oid in range(30, 34):                      # reuse freed nodes, then full again
        sc.E(ev(s, oid, 0, 101, 2, 1)); s += 1
    sc.D(s); sc.F(s)
    ok, msg = run(vsmall, sc, "dir_small_tablefull")
    res.add("directed/small_table_full_and_reuse", ok, msg)


def random_events(rng, n, ids, instr=501, prices=12, extra_instr=True):
    """Random Add/Change/Delete stream, deliberately including bad ops."""
    events, seq, live = [], 1000, {}
    i = 0
    while len(events) < n:
        npkt = rng.randint(1, 3)
        for k in range(npkt):
            r = rng.random()
            oid = rng.choice(ids)
            side = rng.randrange(2)
            px = 1000 + rng.randrange(prices) * 5 - (2000 if rng.random() < 0.1 else 0)
            q = rng.randint(1, 50)
            ins = instr if (not extra_instr or rng.random() > 0.08) else instr + 1
            if r < 0.40:
                act = 1
            elif r < 0.70:
                act = 2
            elif r < 0.95:
                act = 3
            else:
                act = rng.choice((0, 4, 7))
            events.append(make_event(seq, ins, oid, px, q if act != 3 else 0, act, side, int(k == npkt - 1)))
        seq += 1
    return events[:n]


def suite_random(res, seeds=40):
    seeds = 6 if QUICK else seeds
    # default size config
    vvp = compile_tb()
    for seed in range(seeds):
        rng = random.Random(seed)
        events = random_events(rng, 300, list(range(1, 60)), prices=15)
        sc = stream_scenario(events, 501)
        ok, msg = run(vvp, sc, f"rnd_def_{seed}")
        res.add(f"random/default/seed{seed}", ok, msg)
    # tiny config: collisions in 2 buckets, level overflow, table full
    for name, p, kw in [("tiny", dict(LEVELS=4, TOPN=3, AW=5, BW=1), dict(levels=4, topn=3, nodes=32, qw=40, cw=16)),
                        ("tiny2", dict(LEVELS=6, TOPN=6, AW=4, BW=2), dict(levels=6, topn=6, nodes=16, qw=40, cw=16))]:
        v = compile_tb(name, **p)
        for seed in range(seeds):
            rng = random.Random(1000 + seed)
            events = random_events(rng, 400, list(range(1, 50)), prices=20)
            sc = stream_scenario(events, 501, **kw)
            ok, msg = run(v, sc, f"rnd_{name}_{seed}")
            res.add(f"random/{name}/seed{seed}", ok, msg)


def snapshot_at(events, instr, S, **kw):
    """Model state after every event with seq <= S (S must be a packet boundary)."""
    m = BookModel(sec_id=instr, **kw)
    for e in events:
        if s32((e["seq"] - S) & M32) > 0:
            break
        m.event(e)
    return m


def suite_property(res):
    """Load snapshot at S then apply events > S == apply everything from the start.

    The recovery book is inspected through top_view_recovery (V 1), event by event.
    """
    vvp = compile_tb()
    sources = [("stress", load_case("stress_4096_packets"), 501),
               ("stress502", load_case("stress_4096_packets"), 502),
               ("random_seed_007", load_case("random_seed_007"), 501),
               ("random_seed_033", load_case("random_seed_033"), 503)]
    if QUICK:
        sources = sources[2:3]
    rng = random.Random(5)
    for name, events, instr in sources:
        events = events[:3000] if name.startswith("stress") else events
        seqs = sorted({e["seq"] for e in events})
        picks = sorted({seqs[0] - 1, seqs[0], seqs[len(seqs) // 4], seqs[len(seqs) // 2],
                        seqs[(3 * len(seqs)) // 4], seqs[-2], seqs[-1]})
        # full run: the reference the recovered book must match event by event
        full = Scenario(sec_id=instr)
        for i, e in enumerate(events):
            full.E(e)
            full.D(i)
        ok, msg = run(vvp, full, f"prop_{name}_full", instr=instr)
        res.add(f"property/{name}/full_run_vs_model", ok, msg)
        # model rows of the full run, keyed by event index
        full_rows = {int(l.split()[1]): l for l in full.expect if l.startswith("D ")}
        for S in picks:
            snap = snapshot_at(events, instr, S)
            tail = [(i, e) for i, e in enumerate(events) if s32((e["seq"] - S) & M32) > 0]
            for mode in ("tb_discards", "book_discards"):
                sc = Scenario(sec_id=instr)
                sc.load_snapshot(S, snap.snapshot(), instr, rng)
                sc.V(1)
                feed = tail if mode == "tb_discards" else list(enumerate(events))
                for i, e in feed:
                    sc.R(e)
                    if s32((e["seq"] - S) & M32) > 0:
                        sc.D(i)
                sc.F(-1)
                ok, msg = run(vvp, sc, f"prop_{name}_{S}_{mode}", instr=instr)
                # the recovered book must also equal the plain full run, row by row
                same = all(
                    ln.split(" ", 1)[1].split(" ", 1)[1] == full_rows[int(ln.split()[1])].split(" ", 1)[1].split(" ", 1)[1]
                    for ln in sc.expect if ln.startswith("D ")
                ) if ok else False
                res.add(f"property/{name}/S={S}/{mode}", ok and same, msg or "recovered rows differ from full-run rows")
        print(f"  property/{name}: {len(picks)} snapshot points x 2 modes")


def suite_recovery(res):
    """Gap -> snapshot -> replay -> switch, twice, through the full engine."""
    vvp = compile_tb()
    rng = random.Random(11)
    for name, events, instr in [("stress501", load_case("stress_4096_packets")[:4000], 501),
                                ("random_seed_021", load_case("random_seed_021"), 502),
                                ("stress503", load_case("stress_4096_packets")[:2500], 503)]:
        pk = []                                  # packets as lists of events
        for e in events:
            if not pk or pk[-1][-1]["seq"] != e["seq"] or pk[-1][-1]["last"]:
                pk.append([])
            pk[-1].append(e)
        n = len(pk)
        sc = Scenario(sec_id=instr)
        idx = [0]

        def feed_active(a, b):
            for p in pk[a:b]:
                for e in p:
                    sc.E(e)
                    sc.D(idx[0]); idx[0] += 1

        def feed_gap(a, b, fifo_from):
            """packets [a,b) were buffered while the book was invalid; recover with snapshot at the
            seq of packet b-1-lag and replay the whole FIFO (events <= S are discarded)."""
            S = pk[b - 1][-1]["seq"]
            snap = BookModel(sec_id=instr)
            for p in pk[:b]:
                for e in p:
                    snap.event(e)
            snap.last_seq = S
            sc.K(0)
            sc.load_snapshot(S, snap.snapshot(), instr, rng)
            for p in pk[fifo_from:b]:
                for e in p:
                    sc.R(e)                       # <= S: dropped by the book's own filter
            sc.V(1); sc.D(10_000_000 + a)          # recovery book view before the switch
            sc.V(0)
            sc.W()
            sc.K(1)
            sc.D(20_000_000 + a)                  # active view right after the switch
            sc.V(1); sc.D(30_000_000 + a)         # old active book must read invalid now
            sc.V(0)
            sc.W()                                # nothing loaded in the recovery book: rejected
            idx[0] += sum(len(p) for p in pk[a:b])

        g1, g2 = max(2, min(12, n // 8)), max(4, min(25, n // 5))
        a1, b1 = n // 5, n // 5 + g1
        a2, b2 = n // 2, n // 2 + g2
        assert b1 + 3 < a2 and b2 < n
        feed_active(0, a1)
        feed_gap(a1, b1, a1)
        feed_active(b1, a2)
        feed_gap(a2, b2, a2 - 3)                  # FIFO also holds a few already-applied packets
        feed_active(b2, n)
        sc.F(99)
        ok, msg = run(vvp, sc, f"rec_{name}", instr=instr)
        res.add(f"recovery/{name}/two_gaps", ok, msg)

    # switch before any snapshot is rejected; engine keeps working
    sc = Scenario(sec_id=501)
    sc.E(ev(100, 1, 0, 100, 5, 1)); sc.D(0)
    sc.W()                                         # rejected: recovery book never loaded
    sc.E(ev(101, 2, 1, 105, 5, 1)); sc.D(1)
    ok, msg = run(vvp, sc, "rec_reject")
    res.add("recovery/switch_rejected_without_snapshot", ok, msg)

    # switch requested right after an event is accepted (it is still being processed):
    # the switch must wait for it, and the old active book must end up invalid
    for kind in ("active", "replay"):
        sc = Scenario(sec_id=501)
        sc.E(ev(100, 1, 0, 100, 5, 1)); sc.E(ev(101, 2, 1, 105, 4, 1)); sc.D(0)
        sc.load_snapshot(101, sc.m.books[sc.m.act].snapshot(), 501)
        sc.V(1); sc.D(1); sc.V(0)                  # settle: recovery book is loaded
        for j in range(3):
            last = ev(102 + j, 10 + j, j & 1, 100 + 2 * j, 3 + j, 1)
            if kind == "active":
                sc.E(last)
            else:
                sc.R(last)
            if j == 2:
                sc.W()                             # no wait between the accepted event and the switch
        sc.V(1); sc.D(2); sc.V(0)                  # old active: must be invalid
        sc.D(3)
        sc.W()                                     # and cannot be switched back to
        sc.F(4)
        ok, msg = run(vvp, sc, f"rec_inflight_{kind}")
        res.add(f"recovery/switch_waits_for_inflight_{kind}", ok, msg)

    # books are independent: interleave an active stream and a recovery build
    ev_a = random_events(random.Random(3), 200, list(range(1, 40)), extra_instr=False)
    ev_r = random_events(random.Random(4), 200, list(range(50, 90)), extra_instr=False)
    sc = Scenario(sec_id=501)
    sc.B(0); sc.N(0)
    for i, (a, r) in enumerate(zip(ev_a, ev_r)):
        sc.E(a); sc.R(r)
        sc.V(0); sc.D(i)
        sc.V(1); sc.D(1000 + i)
    sc.V(0)
    ok, msg = run(vvp, sc, "rec_independent")
    res.add("recovery/books_are_independent", ok, msg)


def suite_handshake(res):
    vvp = compile_tb()
    for case in ("stress_4096_packets", "random_seed_012", "032_stall_multi_output"):
        events = load_case(case)[:1500]
        for gap in (1, 4):
            sc = stream_scenario(events, 501)
            ok, msg = run(vvp, sc, f"hs_{case}_{gap}", gap=gap)
            res.add(f"handshake/{case}/gap{gap}", ok, msg)
    # snapshot loading with random bubbles
    events = load_case("stress_4096_packets")[:1200]
    S = events[600]["seq"]
    snap = snapshot_at(events, 501, S)
    sc = Scenario(sec_id=501)
    sc.load_snapshot(S, snap.snapshot(), 501, random.Random(1))
    sc.V(1)
    for i, e in enumerate(events):
        sc.R(e)
        if s32((e["seq"] - S) & M32) > 0:
            sc.D(i)
    ok, msg = run(vvp, sc, "hs_snapshot", gap=3)
    res.add("handshake/snapshot_replay/gap3", ok, msg)


SUITES = dict(dataset=suite_dataset, directed=suite_directed, random=suite_random,
              property=suite_property, recovery=suite_recovery, handshake=suite_handshake)

if __name__ == "__main__":
    want = sys.argv[1:] or list(SUITES)
    total = Results()
    for s in want:
        t0 = time.time()
        r = Results()
        print(f"== {s}")
        SUITES[s](r)
        print(f"   {s}: {r.ok} passed, {r.bad} failed  ({time.time()-t0:.0f}s)")
        total.ok += r.ok
        total.bad += r.bad
    print(f"\nTOTAL: {total.ok} passed, {total.bad} failed")
    sys.exit(1 if total.bad else 0)
