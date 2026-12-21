# Recovering an Order Book After Market Data Packet Loss

We built an FPGA system that maintains a live order book from two redundant CME-style feeds and recovers it when market data packets are lost.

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

In one Vivado test, both feeds miss packet 101. We load snapshot 101, replay packet 102, and resume at packet 103.

[SystemVerilog implementation](final%20integration%20code/) · [Final report](final%20report/ie421_grp12_recovering_an_order_book_after_market_data_packet_loss.pdf)
