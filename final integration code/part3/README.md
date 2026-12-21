# Part 3: Order Book Engine

Part 3 of the FPGA order book recovery project. It is a SystemVerilog block that
maintains an order-level book for one instrument from the CME MDP 3.0 event stream.
Two copies of one book module (`order_book`, called `IBook` in the project plan) run as an
active book and a recovery book. The active book applies the in-order events from Part 2 and
drives the Top-N output. The recovery book is rebuilt from a snapshot and the replayed FIFO
events (Part 4), and a switch then exchanges the two roles.

```
 cme_ingest --> seq_recovery_ctrl --m_axis_active_*--> [ active book ] --> Top-N output
  (Part 1)         (Part 2)                                  ^
                       |                                     | roles swap on switch_req
                       +--m_axis_fifo_*--> Part 4 --------> [ recovery book ]
                                           snapshot + replay
```

## Files

| Path | Contents |
| --- | --- |
| `rtl/order_book_engine.sv` | Top level of Part 3: two `order_book` instances, role selection, switch, Top-N output mux |
| `rtl/order_book.sv` | One book (`IBook`): event FSM, snapshot load, stale-event filter |
| `rtl/order_table.sv` | OrderID to {side, price, qty} chained hash table in block RAM |
| `rtl/book_side.sv` | One side of the price-level book: sorted registers, one-clock insert, delete and modify |
| `rtl/hft_top_book.sv` | Wrapper that instantiates `hft_top` and connects the engine to its `m_axis_active_*` stream |
| `tb/tb_engine.sv` | Testbench driven by a command file; writes a dump file |
| `model/book_model.py` | Python reference model of the book and engine, and the test scenario builder |
| `scripts/run_tests.py` | Regression runner: builds command files and expected output from the model, runs `vvp`, compares |
| `scripts/mutate.py` | Mutation test: injects RTL bugs and checks that the tests fail |
| `scripts/generate.py`, `scripts/verify.py` | CME MDP 3.0 dataset generator and verifier used to create `data/cme` |
| `integ/tb_integ.sv`, `integ/run_integ.py` | End-to-end test through the Part 1 and Part 2 RTL into the book |
| `scripts/smoke.py`, `scripts/synth.ys`, `scripts/synth_lean.ys` | Helper scripts: single-case check, Yosys synthesis scripts |
| `sim/` | Logs of the final regression, mutation and integration runs |

## Event handling

Each input word is the 256-bit event produced by Part 1: sequence number in bits [31:0],
SecurityID [79:48], OrderID [143:80], signed PRICE9 price [207:144], quantity [239:208], action
[242:240], side [243] (0 bid, 1 ask).

| Event | OrderID known | OrderID unknown |
| --- | --- | --- |
| Add (1) | treated as a Change, `cnt_dup_add` incremented | order inserted and added to its price level |
| Change (2) | same price: quantity updated in place; different price: order moves between levels | ignored, `cnt_unknown` incremented |
| Delete (3) | removed using the side, price and quantity stored in the order table; the event's price is not used | ignored, `cnt_unknown` incremented |
| No Book Update (0), action code above 3, other SecurityID | no change to the book | no change to the book |

A book handles one instrument. `cfg_security_id` selects it and `cfg_filter_en` skips events for
other SecurityIDs. The dataset contains three instruments (501, 502, 503), so tracking all of them
takes one engine per instrument.

Prices are signed and compared as signed values, so negative prices sort correctly. Bids are
sorted with the highest price first and asks with the lowest price first.

`last_seq` is the sequence number of the last event the book handled, including no-op events and
events for other instruments. Events dropped by the stale filter do not change it.

## Active and recovery books

Loading the recovery book takes three steps on the `rec_ctl` and `rec_snap` ports:

1. `rec_ctl` with `op = 0` (BEGIN) and `seq = S`: clears the recovery book and arms the filter that drops
   events with sequence number at or below S.
2. One `rec_snap` transfer per live order at sequence S (OrderID, side, price, quantity, instrument).
   The order of the records does not matter.
3. `rec_ctl` with `op = 1` (END) and `seq = S`: marks the book as loaded and sets `last_seq` to S.

Events then arrive on `s_axis_replay_*`. Any event with a sequence number at or below S is dropped
by the book (wrap-safe signed comparison), so S is dropped and S+1 is applied whether or not the
replay source has already skipped the older events. The filter disarms on the first event after S.

The switch is requested with a one-cycle `switch_req` pulse:

- If the recovery book has not been loaded (no END), `switch_reject` pulses and nothing changes.
- Otherwise the engine holds `tready` low on all inputs, waits until both books are idle, flips the
  role flop (`active_book_id`) and pulses `switch_done`. The old active book is marked invalid, so
  it cannot be switched back in without a new snapshot.

`seq_recovery_ctrl` returns to forwarding to the active book when it receives `recovery_done` (it
latches the pulse and applies it at a packet boundary), so the switch has to have completed before
`recovery_done` is pulsed.

## Top-N output

`top_bids` and `top_asks` each hold `TOPN` levels (default 5), best level first in the least
significant bits. A level is `{count[15:0], qty[39:0], price[63:0]}`, 120 bits with the default
widths. `top_bid_n` and `top_ask_n` give the number of valid levels (the rest are zero), and
`bid_levels` and `ask_levels` give the total number of levels in the book.

```systemverilog
logic [119:0]       best_bid     = top_bids[0 +: 120];
logic signed [63:0] best_bid_px  = best_bid[63:0];
logic [39:0]        best_bid_qty = best_bid[103:64];
logic [15:0]        best_bid_cnt = best_bid[119:104];
```

The output shows the active book, or the recovery book when `top_view_recovery` is 1.
`top_valid` is high when the displayed book has a valid `last_seq` and, for the active book,
`book_valid_in` (connected to Part 2's `book_valid`) is high.

## Ports of `order_book_engine`

| Group | Signals | Connected to |
| --- | --- | --- |
| Clock, reset | `aclk`, `aresetn` | |
| Configuration | `cfg_security_id[31:0]`, `cfg_filter_en` | constants |
| Active stream | `s_axis_active_tdata[255:0]`, `_tvalid`, `_tlast`, `_tready` | Part 2 `m_axis_active_*` |
| Recovery control | `rec_ctl_valid`, `rec_ctl_ready`, `rec_ctl_op`, `rec_ctl_seq[31:0]` | Part 4 |
| Snapshot records | `rec_snap_valid`, `rec_snap_ready`, `rec_snap_oid[63:0]`, `rec_snap_side`, `rec_snap_price[PW-1:0]`, `rec_snap_qty[31:0]`, `rec_snap_instr[31:0]` | Part 4 |
| Replay stream | `s_axis_replay_tdata[255:0]`, `_tvalid`, `_tlast`, `_tready` | Part 4, from `m_axis_fifo_*` |
| Switch | `switch_req`, `switch_done`, `switch_reject` | Part 4 |
| Validity and view | `book_valid_in`, `top_view_recovery` | Part 2 `book_valid`, debug input |
| Status | `busy`, `active_book_id`, `active_last_seq`, `active_seq_valid`, `recovery_last_seq`, `recovery_seq_valid` | |
| Top of book | `top_valid`, `top_bid_n`, `top_ask_n`, `top_bids`, `top_asks`, `bid_levels`, `ask_levels`, `order_count` | output |
| Flags and counters | `flag_lvl_ovf`, `flag_lvl_err`, `flag_tbl_full`, `cnt_unknown`, `cnt_dup_add`, `cnt_stale` | debug |

### Connection to Parts 1 and 2

`rtl/hft_top_book.sv` instantiates `hft_top` unchanged and connects `order_book_engine` to the
`m_axis_active_*` stream. A wrapper is used because `m_axis_active_tready` is an input port of
`hft_top`, so the engine's `tready` has to be connected from outside it. The wrapper exposes
every `hft_top` port except `m_axis_active_*`, plus the engine's configuration, Part 4,
Top-N and status ports. `book_valid` from `hft_top` drives `book_valid_in`.

## Parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `LEVELS` | 32 | Price levels kept per side |
| `TOPN` | 5 | Levels on the Top-N output |
| `AW` | 12 | Order table holds `2**AW` live orders |
| `BW` | 10 | `2**BW` hash buckets |
| `PW` | 64 | Price width in bits |
| `QW`, `CW` | 40, 16 | Width of the per-level total quantity and order count |
| `DROP_STALE` | 1 | After BEGIN(S), drop events with sequence number at or below S |

Across the dataset, no fixture has more than 20 price levels on a side for one instrument, and the
largest number of live orders for one instrument is 1,296 (instrument 502).

Capacity policy: if a new price level does not fit in `LEVELS`, the worst level is evicted (or the
new level is dropped if it is worse than all stored levels) and the sticky flag `flag_lvl_ovf` is
set. A later removal on a level that was evicted sets `flag_lvl_err`. If the order table is full, an
Add is dropped and `flag_tbl_full` is set. The flags clear on BEGIN. With the default parameters
none of the flags is set on any dataset fixture.

## Timing

The engine processes one event at a time. Measured in simulation on the dataset with events offered back to back (clocks
from accepting one event to accepting the next):

| Event | Clocks (min / median / max) |
| --- | --- |
| Add of a new order | 11 / 12 / 16 |
| Change | 12 / 12 / 15 |
| Delete | 12 / 12 / 16 |
| Change or Delete of an unknown order | 6 / 6 / 8 |
| Event for another SecurityID | 3 / 3 / 3 |

The level update itself takes one clock.

## Verification

All results are from simulation. Tests were run with Icarus Verilog 12 (`iverilog -g2012`, `vvp`);
`verilator --lint-only` (5.020, default warnings) reports nothing for `order_book_engine` or for
`hft_top_book` with the Part 1 and Part 2 files. With `-Wall` it reports unused-signal and unused-parameter
warnings. The Python model in `model/book_model.py`
produces the expected output for every test, and each test compares the RTL's Top-N output with it.

| Suite | What it checks | Passed |
| --- | --- | --- |
| `dataset` | All 311 fixtures for every instrument they contain, plus an absent instrument (999) and filter-off runs; Top-N compared after every event | 509 / 509 |
| `directed` | Level ordering, aggregation, change, delete, unknown and duplicate orders, price moves, negative prices, delete using stored values, stale filter, overflow and table-full flags, a small configuration (4 levels, 16 orders) | 20 / 20 |
| `random` | Random event streams on small configurations: hash collisions, level overflow, full table | 120 / 120 |
| `property` | Snapshot at S plus events after S gives the same book as applying every event from the start. 4 event streams, up to 7 snapshot points each, and the stale events discarded either by the testbench or by the book; compared event by event, plus 4 full runs | 60 / 60 |
| `recovery` | Gap, snapshot, replay, switch (twice per stream); switch rejected without a snapshot; switch requested while an event is in flight; two independent books | 7 / 7 |
| `handshake` | Random idle gaps on every interface | 7 / 7 |
| Total | | 723 / 723 |

The same suites pass with a smaller configuration (`LEVELS=20`, `PW=48`, `QW=32`, `CW=12`): 721 / 721.
Two of the 723 default tests are not run in that configuration, including the extreme-price test,
which needs the full 64-bit price.

Mutation test: `scripts/mutate.py` injects 14 RTL bugs one at a time (asks sorted in the wrong
direction, unsigned bid comparison, level count not decremented, change delta reversed, delete
using the event's price, stale filter off by one, END not setting `last_seq`, hash unlink, free
list and insert errors, old active book not invalidated, switch not waiting for the books to drain,
unknown change creating an order, level adder subtracting). The tests detect all 14.

Integration test: `integ/tb_integ.sv` feeds the dataset's UDP bytes, following each fixture's
`schedule.csv`, through `cme_ingest`, `seq_recovery_ctrl` and `p2_fifo` (via `hft_top_book`) into
the engine with no Part 4 attached. It checks that the final Top-N, `last_seq`, flags and order count
equal the model fed with the events Part 2 delivered, and that, when no gap occurs, the delivered
stream equals the expected stream from Part 1 (in sequence order for the reorder fixtures). All 311
fixtures for instruments 501, 502 and 503 pass (933 / 933). In 99 of the 311 fixtures Part 2 enters
recovery; with no Part 4 the book keeps what it was delivered, and it matched the model.

### Running the tests

Run the commands from the folder that contains `rtl/`, `tb/`, `model/` and `scripts/`. They need
Python 3 and Icarus Verilog.

```
python3 scripts/generate.py data/cme --seeds 96      # create the dataset (311 fixtures)
python3 scripts/run_tests.py                         # all suites
python3 scripts/run_tests.py directed property       # selected suites
P3_QUICK=1 python3 scripts/run_tests.py              # fewer random seeds
P3_LEAN=1 P3_LEVELS=20 P3_QW=32 P3_CW=12 P3_SIM=sim_lean python3 scripts/run_tests.py   # smaller configuration
python3 scripts/mutate.py                            # mutation test
```

The integration test needs the Part 1 and Part 2 sources. Copy `cme_ingest.sv`,
`seq_recovery_ctrl.sv`, `p2_fifo.sv` and `hft_top.sv` into `integ/real/`, then:

```
iverilog -g2012 -o sim/tb_integ.vvp integ/tb_integ.sv integ/real/*.sv rtl/*.sv
python3 integ/run_integ.py --instr 501               # also --instr 502 and --instr 503
```

## Limitations

- One engine tracks one SecurityID.
- The test suites in this folder do not include Part 4. The recovery sequence (BEGIN, snapshot records,
  END, replay, switch) is tested on the engine's own ports by the `recovery` and `property` suites.
- No synthesis, timing or utilization results are included here.
- After a price level has been evicted (`flag_lvl_ovf` set), Top-N can be wrong once the best levels
  are deleted and an evicted level would have moved up.
