"""End-to-end check: dataset bytes -> real cme_ingest -> real seq_recovery_ctrl -> Part 3 book.
usage: run_integ.py [--instr 501] [--limit N] [case ...]"""
import csv, glob, os, subprocess, sys, json
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, f"{ROOT}/model")
from book_model import *  # noqa

CASES = f"{ROOT}/data/cme/cases"
SIM = os.environ.get("P3_SIM", f"{ROOT}/sim") + "/integ"
VVP = f"{ROOT}/sim/tb_integ.vvp"
os.makedirs(SIM, exist_ok=True)


def plan(case, lane):
    rows = [r for r in csv.DictReader(open(f"{CASES}/{case}/schedule.csv")) if r["feed"] == lane]
    with open(f"{SIM}/{case}_{lane}.plan", "w") as f:
        for r in rows:
            f.write(f"{r['earliest_start_cycle']} {r['mem_word_offset']} {r['byte_count']}\n")


def run_case(case, instr):
    plan(case, "A"); plan(case, "B")
    out = f"{SIM}/{case}_{instr}.out"
    args = ["vvp", "-n", VVP, f"+MEM_A={CASES}/{case}/feed_a.mem", f"+MEM_B={CASES}/{case}/feed_b.mem",
            f"+PLAN_A={SIM}/{case}_A.plan", f"+PLAN_B={SIM}/{case}_B.plan", f"+OUT={out}", f"+INSTR={instr}"]
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=300)
    except subprocess.TimeoutExpired:
        return False, "simulation hung", {}
    if r.returncode or not os.path.exists(out):
        return False, f"sim failed: {r.stderr[-200:]}", {}
    lines = open(out).read().splitlines()
    evs = [l.split() for l in lines if l.startswith("E ")]
    meta = {}
    for l in lines:
        if l.startswith("M "):
            meta = dict(kv.split("=") for kv in l.split()[1:])
    sc = Scenario(sec_id=instr)
    for _, w, last in evs:
        sc.E(event_from_word(int(w, 16), int(last)))
    kv = [l for l in lines if l.startswith("K ")][0]
    sc.K(int(kv.split()[1]))
    sc.D(0); sc.F(0)
    got = [l for l in lines if l.startswith(("D ", "F "))]
    msgs = []
    if got != sc.expect:
        msgs.append(f"book mismatch\n   RTL   {got}\n   MODEL {sc.expect}")
    # the events Part 2 handed over must be exactly Part 1's expected stream while no gap occurred
    exp = [(int(r["tdata_hex"], 16), int(r["tlast"]))
           for r in csv.DictReader(open(f"{CASES}/{case}/expected.csv"))]
    deliv = [(int(w, 16), int(last)) for _, w, last in evs]
    # Part 1 emits in arrival order; Part 2 re-sorts packets inside the wait window, so a
    # reordered case is delivered in sequence order (stable by seq, like the controller does).
    exp_sorted = sorted(exp, key=lambda e: e[0] & 0xFFFFFFFF)
    meta["stream_equal"] = int(deliv == exp or deliv == exp_sorted)
    meta["deliv"], meta["exp"] = len(deliv), len(exp)
    if int(meta.get("recoveries", 0)) == 0 and not meta["stream_equal"]:
        msgs.append(f"no recovery, but delivered stream != expected ({len(deliv)} vs {len(exp)} events)")
    if int(meta.get("timeout", 0)):
        msgs.append("did not go quiet")
    return not msgs, "\n".join(msgs), meta


if __name__ == "__main__":
    a = sys.argv[1:]
    instr = 501
    if "--instr" in a:
        i = a.index("--instr"); instr = int(a[i + 1]); del a[i:i + 2]
    limit = None
    if "--limit" in a:
        i = a.index("--limit"); limit = int(a[i + 1]); del a[i:i + 2]
    cases = a or sorted(os.path.basename(p) for p in glob.glob(f"{CASES}/*"))
    if limit:
        cases = cases[:limit]
    ok = bad = rec = 0
    stalls = 0
    for c in cases:
        good, msg, meta = run_case(c, instr)
        if good:
            ok += 1
        else:
            bad += 1
            print(f"FAIL {c}: {msg}", flush=True)
        rec += int(int(meta.get("recoveries", 0)) > 0)
        stalls += int(meta.get("stall_cycles", 0))
    print(f"instr {instr}: {ok} passed, {bad} failed over {len(cases)} cases "
          f"({rec} had a gap -> recovery with no Part 4; engine back-pressure cycles total {stalls})")
    sys.exit(1 if bad else 0)
