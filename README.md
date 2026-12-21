# Recovering an Order Book After Market Data Packet Loss

We built a SystemVerilog FPGA design that maintains a live order book from two redundant CME-style market data feeds. If a missing packet arrives on the backup feed in time, we fill the gap and keep the book valid. If the gap persists, we rebuild the book from an external snapshot and buffered updates before resuming live output.

## Recovery flow

```mermaid
flowchart TD
    feeds["CME-style Feed A and Feed B"] --> ingest["Validate, decode, and deduplicate packets"]
    ingest --> gap{"Sequence gap?"}
    gap -->|No| active["Apply updates to the active book"]
    gap -->|Yes| buffer["Buffer later packets and wait for the missing packet"]
    buffer --> late{"Missing packet arrives before timeout?"}
    late -->|Yes| drain["Release the missing and buffered packets in order"]
    drain --> active
    late -->|No| request["Mark the book invalid and request an external snapshot"]
    request --> snapshot["Load snapshot at sequence S into the recovery book"]
    snapshot --> replay["Replay buffered updates newer than S in order"]
    replay --> ready{"Has replay caught up?"}
    ready -->|Yes| swap["Switch books and resume at the next sequence"]
    ready -->|Gap remains| invalid["Keep the book invalid"]
    active --> output["Publish valid Top-N bid and ask levels"]
    swap --> output
```

In one Vivado test, both feeds miss packet 101. We load a snapshot through sequence 101, replay buffered packet 102, and resume at packet 103.

## Implementation

| Part | Role |
| --- | --- |
| 1. Market data ingest | Validates CME-style UDP payloads, decodes order-level updates, and filters duplicate packets from feeds A and B. |
| 2. Sequencing | Tracks the next expected packet, buffers later packets in a FIFO, and requests recovery when the wait window expires. |
| 3. Order book | Maintains separate active and recovery books. The active book publishes the best N bid and ask price levels when valid. |
| 4. Snapshot and replay | Loads a snapshot at sequence `S`, skips buffered updates already covered by the snapshot, and replays newer updates in order. Once replay catches up, the recovery book becomes active. |

## Run the checks

Run the Python benchmark from the repository root. It checks 311 ingest fixtures and compares six full-system scenarios with the saved Vivado trace, including late backup packets, repeated recovery, and a snapshot that leaves a gap unresolved.

```sh
python3 cpu/benchmark.py
```

To run the RTL in Vivado, source `create_vivado_project.tcl` and run the `tb_hft_system` behavioral simulation. The testbench supplies the external snapshots.

[SystemVerilog implementation](final%20integration%20code/) · [Final report](final%20report/ie421_grp12_recovering_an_order_book_after_market_data_packet_loss.pdf)
