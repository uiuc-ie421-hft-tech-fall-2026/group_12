# Part 3 — Order Book Engine (Active Book, Recovery Book, Top-N Output)

SystemVerilog, written to drop into the same Vivado project as Parts 1 and 2
(`cme_ingest`, `seq_recovery_ctrl`).  Verified in simulation against a Python
reference model on all 311 cases of the CME MDP3 dataset plus directed, random,
snapshot-property and full-recovery tests (see "Verification").

## What is in the box

| File | What it is |
| --- | --- |
| `rtl/hft_top_book.sv` | **Drop-in top**: your unchanged `hft_top` + the engine on `m_axis_active_*` |
| `rtl/order_book_engine.sv` | **Part 3 engine.** Two `order_book` instances, active/recovery roles, atomic switch, Top-N output mux |
| `rtl/order_book.sv` | **One book** (the plan's `IBook`), instantiated twice. Event FSM, snapshot load, stale-event filter |
| `rtl/order_table.sv` | OrderID -> {side, price, qty} chained hash table in block RAM |
| `rtl/book_side.sv` | One side of the price-level book: sorted registers, 1-clock insert/delete/modify |
| `tb/tb_engine.sv` | Script-driven testbench (reads a command file, writes a dump file) |
| `model/book_model.py` | Python reference model (book, engine, scenario builder) |
| `scripts/run_tests.py` | Regression: builds scripts + expected output from the model, runs `vvp`, diffs |

## How it fits into the design

```
 cme_ingest --> seq_recovery_ctrl --m_axis_active_*--> [ ACTIVE book ] --> top-N out
   (Part 1)        (Part 2)                                  ^
                       |                                     | swap roles (switch_req)
                       +--m_axis_fifo_*--> Part 4 replayer --> [ RECOVERY book ]
                                           Part 4 snapshot  -->
```

* **Active book** applies the in-sequence events Part 2 forwards (`m_axis_active_*`).
* **Recovery book** is rebuilt by Part 4: `BEGIN(S)`, snapshot orders, `END(S)`,
  then the buffered FIFO events (`m_axis_fifo_*`) are replayed.
* **Switch**: Part 4 pulses `switch_req` once the recovery book has caught up.
  The engine drains both books, flips one flop (`active_book_id`) and pulses
  `switch_done`.  The old active book becomes the next recovery book.

## Event semantics (what the book does with the 256-bit Part 1 event)

| Event | Known OrderID | Unknown OrderID |
| --- | --- | --- |
| Add (1) | treated as Change (`cnt_dup_add`++) | insert order, add to its price level |
| Change (2) | new side/price/qty: same price = quantity delta in place, different price = move between levels | ignored (`cnt_unknown`++) |
| Delete (3) | removed using the **stored** side/price/qty (the event's price is not trusted) | ignored (`cnt_unknown`++) |
| No Book Update (0), unknown action code, other SecurityID | no book change, but `last_seq` still advances | same |

Books are **per instrument**: `cfg_security_id` selects the instrument and
`cfg_filter_en` skips all other SecurityIDs.  The dataset has 3 instruments
(501/502/503) — instantiate one engine per instrument (or change
`cfg_security_id`).  Keep `cfg_*` static while running.

Prices are signed 64-bit PRICE9 mantissas and are compared signed (negative
prices sort correctly).  Bids are best = highest, asks best = lowest.

`last_seq` is the sequence number of the last event applied (`pkt_complete`
says that event carried TLAST).  Part 4 can use it for "caught up to seq X".

## Top-N output

`top_bids` / `top_asks` hold `TOPN` levels (default 5), **level 0 = best, in the
least significant bits**.  Each level is `{count[15:0], qty[39:0], price[63:0]}`
(`LW` = 120 bits).  `top_bid_n` / `top_ask_n` say how many are valid (rest are 0).
`bid_levels` / `ask_levels` give the total number of levels in the book.

```systemverilog
logic [119:0] best_bid = top_bids[0 +: 120];
logic signed [63:0] best_bid_px  = best_bid[63:0];
logic [39:0]        best_bid_qty = best_bid[103:64];
logic [15:0]        best_bid_cnt = best_bid[119:104];
```

`top_valid` = recovery/active book has a valid `last_seq` **and** `book_valid_in`
(wire Part 2's `book_valid` here).

## Ports of `order_book_engine`

| Group | Signals | Connects to |
| --- | --- | --- |
| clock/reset | `aclk`, `aresetn` | |
| config | `cfg_security_id[31:0]`, `cfg_filter_en` | constants |
| active stream | `s_axis_active_tdata[255:0]`, `_tvalid`, `_tlast`, `_tready` | Part 2 `m_axis_active_*` |
| recovery control | `rec_ctl_valid/ready`, `rec_ctl_op` (0 BEGIN, 1 END), `rec_ctl_seq[31:0]` | Part 4 |
| snapshot records | `rec_snap_valid/ready`, `rec_snap_oid[63:0]`, `rec_snap_side`, `rec_snap_price[63:0]`, `rec_snap_qty[31:0]`, `rec_snap_instr[31:0]` | Part 4 SnapshotSource |
| replay stream | `s_axis_replay_tdata/tvalid/tlast/tready` | Part 4 Replayer (from `m_axis_fifo_*`) |
| switch | `switch_req` (1-cycle pulse), `switch_done`, `switch_reject` | Part 4 Switcher |
| validity | `book_valid_in`, `top_view_recovery` (debug: show recovery book on the output) | Part 2 `book_valid`, 0 |
| status | `busy`, `active_book_id`, `active_last_seq/_seq_valid`, `recovery_last_seq/_seq_valid` | Part 4 |
| top of book | `top_valid`, `top_bid_n`, `top_ask_n`, `top_bids`, `top_asks`, `bid_levels`, `ask_levels`, `order_count` | your output / strategy |
| flags | `flag_lvl_ovf`, `flag_lvl_err`, `flag_tbl_full`, `cnt_unknown`, `cnt_dup_add`, `cnt_stale` | debug |

### The snapshot protocol agreed with Part 4

Nothing in the dataset defines a snapshot format, so this is the contract
Part 3 implements (tell Avantika):

1. `rec_ctl` handshake with `op=0, seq=S` — clears the recovery book, arms the
   "drop events with seq <= S" filter.
2. One `rec_snap` handshake per **live order** at sequence S (any order; the
   result does not depend on the order of records).
3. `rec_ctl` handshake with `op=1, seq=S` — marks the book loaded (`last_seq = S`).
4. Replay the FIFO on `s_axis_replay_*` in order.  Events with `seq <= S` are
   discarded **by the book itself** (wrap-safe signed compare), so the
   replayer may feed the FIFO from its start; if it already skips them that is
   fine too (boundary: S dropped, S+1 applied).
5. When caught up, pulse `switch_req`.  `switch_done` comes back once both books
   are idle.  `switch_reject` pulses instead if step 3 never happened.

While `switch_req` is pending the engine holds `tready` low on every input, so
no event can arrive mid-swap.

## Connecting it to Parts 1 and 2 (no edits to their files)

Use **`rtl/hft_top_book.sv`**.  It instantiates your `hft_top` unchanged and plugs
`order_book_engine` into the `m_axis_active_*` stream.  A wrapper is needed because, inside
`hft_top`, `m_axis_active_tready` is an *input* port: the engine's `tready` can only be
connected from outside it.

```
 hft_top_book
   +-- hft_top (yours, unchanged) --- m_axis_active_* ---> order_book_engine --> Top-N
   |      cme_ingest -> seq_recovery_ctrl                        ^
   |                                                             +-- book_valid (from Part 2)
   +-- m_axis_fifo_*, enter_recovery, gap_*, recovery_done, resume_seq: passed through for Part 4
```

Its ports are every `hft_top` port except `m_axis_active_*` (now internal), plus
`cfg_security_id` / `cfg_filter_en`, the Part 4 hooks (`rec_ctl_*`, `rec_snap_*`,
`s_axis_replay_*`, `switch_*`) and the Top-N outputs.  Until Part 4 exists, tie off
`rec_ctl_valid=0, rec_snap_valid=0, s_axis_replay_tvalid=0, switch_req=0`.

In Vivado add all five files in `rtl/` as design sources and make `hft_top_book` the top
(your existing `tb_hft_top.sv` still targets `hft_top`, which has not changed).  This
design has hundreds of wide ports, so use out-of-context synthesis for utilization and
timing.

**Ordering Part 4 must follow** (it matches how `seq_recovery_ctrl` behaves): replay the
FIFO into the recovery book, pulse `switch_req`, wait for `switch_done`, and only then pulse
`recovery_done` with `resume_seq` = (last replayed sequence) + 1.  Switch only at a
packet boundary (after an event with `tlast`).  `seq_recovery_ctrl` also expects
`m_axis_fifo_tready` to be high in the cycle before `recovery_done`.

## Parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `LEVELS` | 32 | price levels kept per side. The dataset needs 20 per side per instrument |
| `TOPN` | 5 | levels on the output |
| `AW` | 12 | `2**AW` live orders (dataset peak: 3,851 across all 3 instruments) |
| `BW` | 10 | `2**BW` hash buckets |
| `QW` / `CW` | 40 / 16 | width of the per-level total quantity / order count |
| `DROP_STALE` | 1 | after `BEGIN(S)` drop events with `seq <= S` |

**Capacity policy.** If a new price level does not fit in `LEVELS`, the worst
level is evicted (or the new one is dropped if it is worse than all stored
levels) and the sticky `flag_lvl_ovf` sets; later removals on a level that was
evicted set `flag_lvl_err`.  If the order table is full an Add is dropped and
`flag_tbl_full` sets.  With the default sizes none of these flags set on any
dataset case, so the book is exact.  Flags clear on `BEGIN`.

**Timing.** One event takes roughly 8-14 clocks (hash lookup + level update);
the level update itself is a single clock.  The input `ready` handshake
back-pressures Part 2 while an event is in flight.

## Verification

Everything below was run with Icarus Verilog 12 (`iverilog -g2012`); the RTL is also
lint-clean in Verilator 5 (`-Wall`) and synthesises without errors in Yosys.
**Vivado / xsim was not available**, so nothing here has been through your toolchain
(see "Before you hand this in").

Run it yourself:

```
python3 scripts/generate.py data/cme --seeds 96      # the dataset (311 cases)
python3 scripts/run_tests.py                         # all suites
python3 scripts/run_tests.py directed property       # or pick suites
P3_QUICK=1 python3 scripts/run_tests.py             # faster, fewer random seeds
python3 scripts/mutate.py                           # mutation test (see below)
```

Every test builds a command script **and** the expected Top-N output from the Python
model in lock step, runs the RTL, and diffs the two line by line.

| Suite | What it checks | Result (default config) |
| --- | --- | --- |
| `dataset` | all 311 cases, every instrument present (501/502/503), an absent instrument (999) and the filter switched off; Top-N dumped after **every event** | 509 / 509 |
| `directed` | ordering, aggregation, change/delete/unknown/duplicate orders, price moves, negative prices, delete-uses-stored-values, stale filter, overflow / table-full flags, a tiny config (4 levels, 16 orders) | 20 / 20 |
| `random` | random event streams with heavy hash collisions, level overflow and table-full on tiny configs | 120 / 120 |
| `property` | **the key property from the plan**: load a snapshot at S, apply events > S, and the book equals the one built by applying everything from the start; 4 sources x 7 snapshot points x 2 modes, compared event by event | 60 / 60 |
| `recovery` | full flow gap -> snapshot -> replay (events <= S discarded, > S applied) -> atomic switch, twice per stream; switch rejected without a snapshot; switch issued while an event is still in flight; books independent | 7 / 7 |
| `handshake` | random idle gaps on every interface (back-pressure) | 7 / 7 |
| **Total** | | **723 / 723** |

The lean profile (below) passes the same suites: 721 / 721 (the one test that needs a
64-bit price is skipped there).

**Mutation test.**  `scripts/mutate.py` breaks the RTL on purpose in 14 ways (asks
sorted backwards, unsigned bid compare, level count not decremented, change delta
reversed, delete trusting the event price, stale filter off by one, END not stamping
`last_seq`, hash unlink / free list / insert bugs, old active book not invalidated, switch
not waiting for the book to drain, ...) and checks the tests fail.  **14 / 14 are caught.**
Two of them survived the first version of the tests; that exposed two gaps (no test
asked for a second switch right after a switch, none requested a switch while an event
was still being processed) and tests for both were added.

## Integration test (real Part 1 + Part 2 -> Part 3)

`integ/tb_integ.sv` + `integ/run_integ.py` push the dataset's UDP bytes through your
real `cme_ingest` and `seq_recovery_ctrl` (via `hft_top_book`) into the book, following
each case's `schedule.csv`, and check that (a) the book's final Top-N, `last_seq`, flags and
order count equal the Python model fed with the events Part 2 actually delivered, and
(b) with no gap, Part 2 delivered exactly Part 1's expected stream (sorted by sequence for
the reorder cases, which Part 2 is supposed to re-sort).  Part 4 is absent, so cases
with a real gap just stay in recovery; the book must still match what it was given.

```
mkdir integ/real     # copy YOUR cme_ingest.sv, seq_recovery_ctrl.sv, p2_fifo.sv, hft_top.sv here
iverilog -g2012 -o sim/tb_integ.vvp integ/tb_integ.sv integ/real/*.sv rtl/*.sv
python3 integ/run_integ.py --instr 501        # all 311 cases; --instr 502 / 503 for the others
```

Results: **933 / 933** end-to-end runs pass with your real four files (all 311 cases x instruments 501, 502 and 503).  99 of the
311 cases contain a real gap, so Part 2 enters recovery there; the book still matched.

## Resources and the `LEVELS` trade-off

Numbers are from **Yosys 0.33 `synth_xilinx` for 7-series**, not from Vivado.  Yosys packs
LUTs less tightly than Vivado, so read them as upper bounds and check the real figure in
Vivado.  Target `xc7s50` has about 32,600 LUTs, 65,200 FFs and 75 BRAM36.

| Configuration | LUTs | FFs | BRAM |
| --- | --- | --- | --- |
| default (`LEVELS=32`, 64-bit price, 40-bit qty) | ~59,600 | ~19,400 | 42 RAMB36 + 2 RAMB18 |
| lean (`LEVELS=20 PW=48 QW=32 CW=12`) | ~33,000 | ~11,200 | 38 RAMB36 + 2 RAMB18 |

**The default configuration does not fit the xc7s50, and the lean one only just does,
leaving nothing for Parts 1 and 2.**  The cost is the price-level registers: there are
four of them (bids and asks in each of the two books), each with a comparator per level.
Approximate LUTs for the whole engine at the lean widths:

| `LEVELS` | 8 | 12 | 16 | 20 |
| --- | --- | --- | --- | --- |
| LUTs | ~22k | ~24k | ~29k | ~33k |

The dataset needs up to 20 levels per side, so with fewer levels the sticky
`flag_lvl_ovf` sets on the stress and random cases and Top-N is only exact while the
book stays within `LEVELS`.  Top-N stays exact until the first
eviction; after that it can be wrong once the best levels are deleted and a level that
was dropped would have moved up.  Pick the smallest `LEVELS` your demo data needs; for the
class demo `LEVELS=8` to `12` with the lean widths is a sensible compromise.  Lean widths
use `PW=48`: prices are PRICE9 integers (x1e9) and the largest price in the dataset
(123.46) needs 38 signed bits, so 48 leaves room; the default 64 is the full wire width.

To use the lean widths, set the parameters on the instance:

```systemverilog
order_book_engine #(.LEVELS(20), .PW(48), .QW(32), .CW(12)) u_book ( ... );
```

(The Python model reads `P3_LEVELS`, `P3_QW`, `P3_CW` to match; see `scripts/run_tests.py`.)

## Before you hand this in

* **Not run in Vivado.**  Simulation was in Icarus/Verilator.  The testbench reads
  command files with `$fscanf`, which xsim supports, but file paths may need changing
  (use absolute paths or `+SCRIPT=` / `+OUT=` plusargs).  Please add the RTL to the
  project, run synthesis, and check timing and utilisation yourself.
* **The handoff with the real Part 4 is untested.**  The engine has been checked against your real
  `cme_ingest`, `seq_recovery_ctrl`, `p2_fifo` and `hft_top` (see "Integration test"), but
  Part 4 does not exist yet, so the live gap -> snapshot -> replay -> switch ->
  `recovery_done` sequence has only been tested on the engine's own ports.
* **The snapshot protocol is my own proposal** (the dataset does not define one).
  Agree it with the Part 4 owner: `BEGIN(S)`, then one record per live order, then
  `END(S)`, then replay FIFO events, then `switch_req`.
* **One engine per SecurityID.**  Each `order_book_engine` tracks the instrument set on
  `cfg_security_id`; for 501, 502 and 503 at the same time you need three engines (and
  area to match) or a time-multiplexed design.
* The plan text says `IBook` class; this is written in SystemVerilog, as one
  `order_book` module instantiated twice, to match Parts 1 and 2.
