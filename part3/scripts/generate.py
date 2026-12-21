#!/usr/bin/env python3
"""Generate deterministic CME MDP 3.0 v13 Part 1 simulation vectors."""
import argparse
import csv
import json
import random
import struct
from dataclasses import dataclass, replace
from pathlib import Path

BASE = 1_760_000_000_000_000_000
NULL_QTY = 0x7fff_ffff
NULL_U64 = 0xffff_ffff_ffff_ffff
NULL_PRICE = 0x7fff_ffff_ffff_ffff

@dataclass(frozen=True)
class Order:
    oid: int = 0x1000000000000001
    priority: int = 234
    price: int = 123_450_000_000
    qty: int = 10
    instrument: int = 501
    action: int = 0
    side: int = 0

def sbe(template, block_len, body, version=13):
    return struct.pack('<5H', 10 + len(body), block_len, template, 1, version) + body

def root(seq, flags):
    return struct.pack('<QB2x', BASE + seq * 100 - 50, flags)

def mbo(seq, orders, flags=0x84, version=13):
    body = b''.join(struct.pack('<QQqiiBB6x', x.oid, x.priority, x.price,
                                x.qty, x.instrument, x.action, 48 + x.side) for x in orders)
    return sbe(47, 11, root(seq, flags) + struct.pack('<HB', 40, len(orders)) + body, version)

def combined(seq, levels, orders, flags=0x84):
    # levels=(representative order, report sequence, price level, aggregate size, count)
    mbp = b''.join(struct.pack('<qiiIiBBBi1x', x.price, agg, x.instrument,
                              rpt, count, level, x.action, 48 + x.side, NULL_QTY)
                   for x, rpt, level, agg, count in levels)
    mbo_group = b''.join(struct.pack('<QQiBB2x', x.oid, x.priority, x.qty, ref, x.action)
                         for x, ref in orders)
    return sbe(46, 11, root(seq, flags) + struct.pack('<HB', 32, len(levels)) + mbp
               + struct.pack('<H5xB', 24, len(orders)) + mbo_group)

@dataclass(frozen=True)
class Packet:
    seq: int
    wire: bytes
    orders: tuple
    valid: bool = True

def packet(seq, *messages, orders=()):
    return Packet(seq, struct.pack('<IQ', seq, BASE + seq * 100) + b''.join(messages), tuple(orders))

def update(seq, *orders, flags=0x84, version=13):
    return packet(seq, mbo(seq, orders, flags, version), orders=orders)

def patch(p, offset, fmt, value):
    wire = bytearray(p.wire)
    struct.pack_into('<' + fmt, wire, offset, value)
    return replace(p, wire=bytes(wire), valid=False)

def row(seq, x, i, n):
    if x is None:
        instrument = oid = price = qty = action = side = 0
    else:
        instrument, oid, price = x.instrument, x.oid, x.price
        qty = 0 if x.action == 2 else x.qty
        action, side = x.action + 1, x.side
    # CME's PRICE9 mantissa is preserved exactly. Channel ID is the fixed project value 0.
    data = (seq | ((instrument & 0xffffffff) << 48) | (oid << 80)
            | ((price & (2**64 - 1)) << 144) | (qty << 208)
            | (action << 240) | (side << 243) | ((i == 0) << 244))
    return [seq, instrument, oid, price, qty, action, side, int(i == 0), int(i == n - 1),
            f'{data:064x}']

def csv_write(path, headers, rows):
    with path.open('w', newline='') as f:
        w = csv.writer(f)
        w.writerow(headers)
        w.writerows(rows)

def write_mem(path, words, width):
    path.write_text(''.join(f'{x:0{width}x}\n' for x in words), encoding='ascii')

def emit(base, name, category, desc, events, *, together=False, ready=(), alternate=False):
    case = base / 'cases' / name
    case.mkdir(parents=True)
    words = {'A': [], 'B': []}
    limits = {'A': 0, 'B': 0}
    schedule = []
    accepted = {}
    finish = 0
    for index, (feed, p) in enumerate(events):
        start = 8 if together else finish + 5
        assert start >= limits[feed]
        offset = len(words[feed])
        words[feed].extend(x | (0x100 if i == len(p.wire) - 1 else 0)
                           for i, x in enumerate(p.wire))
        limits[feed] = start + len(p.wire)
        finish = max(finish, limits[feed])
        schedule.append([start, feed, offset, len(p.wire), p.seq, int(p.valid)])
        if p.valid:
            accepted.setdefault(p.seq, p.orders)
    for feed, data in words.items():
        write_mem(case / f'feed_{feed.lower()}.mem', data, 3)
        (case / f'feed_{feed.lower()}.bin').write_bytes(bytes(x & 255 for x in data))
    csv_write(case / 'schedule.csv', ['earliest_start_cycle','feed','mem_word_offset',
                                     'byte_count','packet_seq','accepted_fixture'], schedule)
    csv_write(case / 'output_ready_stalls.csv', ['first_cycle','cycle_count'], ready)
    rows = []
    for seq, orders in accepted.items():
        expanded = orders or (None,)
        rows.extend(row(seq, x, i, len(expanded)) for i, x in enumerate(expanded))
    csv_write(case / 'expected.csv', ['packet_seq','instrument_id','order_id','price_1e9',
                                      'qty','action','side','sop','tlast','tdata_hex'], rows)
    write_mem(case / 'expected.mem', ((r[8] << 256) | int(r[9], 16) for r in rows), 65)
    info = {'case': name, 'category': category, 'description': desc,
            'rx_datagrams': len(events), 'feed_a_words': len(words['A']), 'feed_b_words': len(words['B']),
            'expected_words': len(rows), 'expected_packets': len(accepted),
            'comparison': 'per_packet_or_arrival_order' if alternate else 'strict_order',
            'expected_packet_seq_arrival_order': list(accepted) if len(accepted) <= 128 else None}
    seqs = sorted(accepted)
    info['missing_ranges_between_received'] = [
        [x+1,y-1] for x,y in zip(seqs,seqs[1:]) if y > x+1
    ]
    (case / 'case.json').write_text(json.dumps(info, indent=2) + '\n')
    return info

def generate(base, seed_count):
    out = []
    def add(name, cat, desc, events, **kw):
        out.append(emit(base, name, cat, desc, events, **kw))
    x = Order()
    y = replace(x, oid=x.oid+1, side=1, price=123_460_000_000)
    change = replace(x, qty=6, action=1)
    delete = replace(x, qty=NULL_QTY, action=2)
    a, b, c = update(100, x), update(101, change), update(102, delete)
    add('001_basic_add_change_delete','normal','One order: add, change, delete.', [('A',a),('A',b),('A',c)])
    add('002_bid_and_ask_same_group','normal','Two entries in one SBE message.', [('A',update(100,x,y))])
    add('003_two_sbe_messages_one_packet','normal','Two SBE roots share one packet seq.', [('A',packet(100,mbo(100,[x],4),mbo(100,[y]),orders=[x,y]))])
    z = replace(x, oid=x.oid+3, instrument=502, price=-37_630_123_457)
    add('004_multi_instrument_negative_price','normal','Second instrument with signed PRICE9.', [('A',update(100,x,z))])
    cmb = combined(100, [(x,1,1,x.qty,1),(y,2,1,y.qty,1)], [(y,2),(x,1)])
    add('005_template46_reverse_references','normal','Two 1-based MBP references in reverse order.', [('A',packet(100,cmb,orders=[y,x]))])
    mbp = combined(101, [(x,2,1,x.qty,1)], [])
    add('006_mbp_only_keeps_packet_seq','normal','MBP-only Template 46 produces project NO_BOOK_UPDATE.', [('A',a),('A',packet(101,mbp)),('A',c)])
    add('007_template47_then_46_same_packet','normal','MBO-only then MBP-only within one CME event.', [('A',packet(100,mbo(100,[x],0),combined(100,[(x,1,1,x.qty,1)],[]),orders=[x]))])
    add('008_event_spans_packets','normal','MatchEventIndicator end bit and packet TLAST differ.', [('A',update(100,x,flags=0)),('A',packet(101,mbp))])
    add('009_full_width_order_id','normal','Order ID exceeds signed 64-bit range.', [('A',update(100,replace(x,oid=0xf123456789abcdef)))])
    add('010_max_35_entries_single_message','normal','35 entries in 1436 payload bytes.', [('A',update(100,*(replace(x,oid=x.oid+i,priority=x.priority+i) for i in range(35))))])
    add('011_large_packet_seq','normal','Packet sequence uses its high bit.', [('A',update(0xd1234567,x))])
    add('012_heartbeat_parser','normal','Standalone v13 AdminHeartbeat12, project NO_BOOK_UPDATE policy.', [('A',packet(100,sbe(12,0,b'')))])
    add('020_a_wins_then_b_duplicate','ab','A completes first.', [('A',a),('B',a)])
    add('021_b_wins_then_a_duplicate','ab','B completes first.', [('B',a),('A',a)])
    add('022_simultaneous_duplicate','ab','Both copies offered in same cycle; only one output.', [('A',a),('B',a)],together=True)
    add('023_duplicate_within_feed','ab','Duplicate on A itself.', [('A',a),('A',a),('A',b)])
    add('024_a_missing_b_fills','ab','Only B carries 101.', [('A',a),('B',b),('A',c)])
    add('025_b_missing_a_fills','ab','Only A carries 101.', [('B',a),('A',b),('B',c)])
    add('026_both_drop_single','ab','Part 2 sees 100 then 102; 101 is absent.', [('A',a),('B',a),('A',c),('B',c)])
    add('027_both_drop_burst','ab','103–109 absent on both feeds.', [('A',a),('A',b),('A',c),('B',update(110,y))])
    add('028_late_b_fills_gap','reorder','102 is complete before 101; agreed policy governs packet order.', [('A',a),('A',c),('B',b)],alternate=True)
    add('029_late_a_fills_gap','reorder','Mirror of late B case.', [('B',a),('B',c),('A',b)],alternate=True)
    add('030_delayed_duplicate','ab','Already accepted 100 returns after 101 and 102.', [('A',a),('B',b),('A',c),('B',a)])
    add('031_stall_single_output','flow','Hold Part 2 TREADY low during first packet delivery.', [('A',a)],ready=[(0,100)])
    add('032_stall_multi_output','flow','Multi-record packet with output stalls.', [('A',update(100,x,y,z))],ready=[(0,200),(201,31)])
    add('033_bad_copy_good_backup','reject','Truncated first copy must not take seq from valid B.', [('A',replace(a,wire=a.wire[:-1],valid=False)),('B',a),('B',b)])
    add('034_good_copy_bad_backup','reject','A accepted before malformed B copy.', [('A',a),('B',replace(a,wire=a.wire[:-1],valid=False))])
    for name, p in [
        ('message_size_zero', patch(a,12,'H',0)),
        ('message_size_under_header', patch(a,12,'H',9)),
        ('message_size_beyond_datagram', patch(a,12,'H',0xffff)),
        ('root_block_length_short', patch(a,14,'H',10)),
        ('root_block_length_overrun', patch(a,14,'H',0xffff)),
        ('wrong_schema_id', patch(a,18,'H',99)),
        ('group_block_length_short', patch(a,33,'H',39)),
        ('group_block_length_overrun', patch(a,33,'H',0xffff)),
        ('group_count_overrun', patch(a,35,'B',2)),
        ('group_count_zero_with_bytes_remaining', patch(a,35,'B',0)),
        ('invalid_order_action', patch(a,68,'B',255)),
        ('invalid_order_side', patch(a,69,'B',ord('?'))),
        ('negative_active_quantity', patch(a,60,'i',-1)),
        ('null_active_price', patch(a,52,'q',NULL_PRICE)),
        ('bad_mbp_reference', patch(packet(100,cmb,orders=[y,x]),128,'B',3)),
        ('trailing_partial_header', replace(a,wire=a.wire+b'\x01',valid=False)),
    ]:
        add('reject_'+name,'reject','Project strict validation: drop entire malformed datagram.', [('A',p),('B',a),('B',b)])
        add('reject_only_'+name,'reject','Malformed datagram with no valid backup; no output.', [('A',p)])
    double = packet(100,mbo(100,[x],4),mbo(100,[y]),orders=[x,y])
    add('reject_second_message_atomic','reject','Truncated second message must not leak first update.',[
        ('A',replace(double,wire=double.wire[:-1],valid=False)),('B',double)])
    add('reject_only_second_message_atomic','reject','No output even though the first message is complete.',
        [('A',replace(double,wire=double.wire[:-1],valid=False))])
    for n in range(1,len(a.wire)):
        p = replace(a,wire=a.wire[:n],valid=False)
        add(f'truncate_at_{n:03}','truncate',f'Early TLAST after {n} of {len(a.wire)} bytes; valid backup follows.', [('A',p),('B',a)])
        add(f'truncate_only_at_{n:03}','truncate',f'Early TLAST after {n} bytes; no valid copy.', [('A',p)])
    # Unknown but structurally framed message: synthetic template, exercises MsgSize skip.
    unknown = sbe(0x7ffe,4,b'\x12\x34\x56\x78')
    add('future_unknown_only','compat','Unknown template can be skipped using MsgSize.', [('A',packet(100,unknown))])
    add('future_unknown_before_known','compat','Skipping unknown message must preserve following MBO.', [('A',packet(100,unknown,mbo(100,[x]),orders=[x]))])
    add('older_schema_v12_mbo','compat','Template 47 wire layout is unchanged in SBE v12.', [('A',update(100,x,version=12))])
    for seed in range(seed_count + 1):
        stress = seed == seed_count
        rng = random.Random(seed)
        trace = []
        live = {}
        oid = 0x1000000000000000
        for i in range(4096 if stress else 48):
            orders = []
            for _ in range(rng.randint(1,6 if stress else 4)):
                if live and rng.random() < 0.55:
                    key = rng.choice(list(live))
                    old = live[key]
                    if rng.random() < 0.34:
                        orders.append(replace(old,action=2,qty=NULL_QTY))
                        del live[key]
                    else:
                        new = replace(old,action=1,qty=rng.randint(1,150))
                        live[key] = new
                        orders.append(new)
                else:
                    oid += 1
                    side = rng.randrange(2)
                    price = (100_000 + side*1000 + rng.randrange(0,100,5))*1_000_000
                    new = Order(oid, oid & 0xffffffff, price, rng.randint(1,150), rng.choice((501,502,503)),0,side)
                    live[oid] = new
                    orders.append(new)
            p = update(10_000+i,*orders)
            feeds = [feed for feed in 'AB' if rng.random() >= 0.22]
            rng.shuffle(feeds)
            trace.extend((f,p) for f in feeds)
            if feeds and rng.random() < 0.16:
                trace.append((rng.choice('AB'),p))
        add('stress_4096_packets' if stress else f'random_seed_{seed:03}', 'stress' if stress else 'random',
            f'Seed {seed}: reproducible book updates, independent feed drops, duplicates.',trace)
    rows = [[r[k] for k in ('case','category','rx_datagrams','feed_a_words','feed_b_words','expected_packets',
                           'expected_words','comparison','description')] for r in out]
    csv_write(base/'index.csv',['case','category','rx_datagrams','feed_a_words','feed_b_words','expected_packets',
                                'expected_words','comparison','description'], rows)
    totals = {k:sum(r[k] for r in out) for k in ('rx_datagrams','feed_a_words','feed_b_words','expected_packets','expected_words')}
    totals['cases'] = len(out)
    (base/'summary.json').write_text(json.dumps(totals,indent=2)+'\n')
    print(json.dumps(totals))

if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('output',type=Path,help='new or empty output directory')
    cli.add_argument('--seeds',type=int,default=96)
    args = cli.parse_args()
    if args.output.exists() and any(args.output.iterdir()):
        cli.error('output directory must be new or empty')
    generate(args.output,args.seeds)
