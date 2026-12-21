#!/usr/bin/env python3
"""Check vector consistency and independently decode supported templates with CME XML."""
import argparse
import csv
import hashlib
import json
import struct
import xml.etree.ElementTree as ET
from pathlib import Path

FORMATS = {'uInt64':'Q','uInt64NULL':'Q','Int32':'i','Int32NULL':'i',
           'uInt32':'I','PRICENULL9':'q','MDUpdateAction':'B','MDEntryTypeBook':'c',
           'uInt8':'B','uInt8NULL':'B','OrderUpdateAction':'B','MatchEventIndicator':'B'}
HEADER = struct.Struct('<HHHHH')
SHA256 = 'f45ebadf65ccb1a2d416f00ee755480072ecff030970cc170a78540541d78d60'

def check(ok, reason):
    if not ok:
        raise ValueError(reason)

def fields(block, layout):
    return {f.attrib['name']:struct.unpack_from('<'+FORMATS[f.attrib['type']], block,
            int(f.attrib['offset']))[0] for f in layout if 'type' in f.attrib}

def group(data, offset, layout, types):
    dim = types[layout.attrib['dimensionType']]
    dimensions = {x.attrib['name']: x.attrib for x in dim}
    count_pos = int(dimensions['numInGroup'].get('offset',2))
    stride = struct.unpack_from('<H',data,offset)[0]
    check(stride == int(layout.attrib['blockLength']),'group stride')
    count = data[offset+count_pos]
    offset += count_pos+1
    end = offset + count*stride
    check(end <= len(data),'group count')
    return [fields(data[k:k+stride], layout) for k in range(offset,end,stride)],end

def normalize(src, level, action, template):
    check(action in (0,1,2),'action')
    side = level['MDEntryType']
    check(side in (b'0',b'1'),'side')
    oid = src['OrderID']
    price = level['MDEntryPx']
    qty = src['MDDisplayQty']
    check(oid != 2**64-1,'null order ID')
    check(action == 2 or price != 2**63-1,'null active price')
    check(action == 2 or 0 <= qty < 2**31-1,'active quantity')
    return (level['SecurityID'], oid, price, 0 if action==2 else qty, action+1, int(side))

def decode(wire, templates, types):
    seq, sending_time = struct.unpack_from('<IQ',wire)
    check(len(wire)>12,'no messages')
    pos = 12
    orders = []
    while pos < len(wire):
        size, block, tid, sid, version = HEADER.unpack_from(wire,pos)
        check(size>=10 and pos+size<=len(wire),'message size')
        check(sid==1 and version in (12,13),'schema')
        data = wire[pos+10:pos+size]
        check(block<=len(data),'root overrun')
        pos += size
        if tid in (12,46,47):
            node = templates[tid]
            check(block == int(node.attrib['blockLength']),'root block length')
            if tid == 12:
                check(not data,'heartbeat length')
                continue
            root_fields = fields(data[:block],node)
            check(root_fields['TransactTime']<=sending_time,'event time')
            groups = list(node.findall('group'))
            first,end = group(data,block,groups[0],types)
            if tid==47:
                orders.extend(normalize(x,x,x['MDUpdateAction'],tid) for x in first)
            else:
                second,end = group(data,end,groups[1],types)
                for order in second:
                    ref = order['ReferenceID']
                    check(1<=ref<=len(first),'reference')
                    orders.append(normalize(order,first[ref-1],order['OrderUpdateAction'],tid))
            check(end==len(data),'trailing bytes')
    return seq,orders

def read_csv(p):
    with p.open(newline='') as f:
        return list(csv.DictReader(f))

def verify_case(case, templates, types):
    info=json.loads((case/'case.json').read_text())
    mem={f:[int(line,16) for line in (case/f'feed_{f.lower()}.mem').read_text().splitlines()] for f in ('A','B')}
    offs={'A':0,'B':0}
    accepted={}
    count=0
    for feed in mem:
        check(bytes(x & 255 for x in mem[feed])==(case/f'feed_{feed.lower()}.bin').read_bytes(),'bin differs')
    for event in read_csv(case/'schedule.csv'):
        feed=event['feed']
        i,n=int(event['mem_word_offset']),int(event['byte_count'])
        check(i==offs[feed] and n>0,'schedule offsets')
        words=mem[feed][i:i+n]
        check(len(words)==n and [x>>8 for x in words]==[0]*(n-1)+[1],'input TLAST')
        offs[feed]+=n
        count+=1
        try:
            decoded=decode(bytes(x&255 for x in words),templates,types)
        except (ValueError,struct.error,IndexError) as exc:
            check(event['accepted_fixture']=='0',f'decoder rejected valid datagram: {exc}')
        else:
            check(event['accepted_fixture']=='1','decoder accepted malformed datagram')
            seq, orders=decoded
            check(seq==int(event['packet_seq']),'sequence mismatch')
            accepted.setdefault(seq,orders)
    check(offs=={f:len(a) for f,a in mem.items()},'unused bytes')
    check(count==info['rx_datagrams'] and len(accepted)==info['expected_packets'],'case counts')
    csv_rows=read_csv(case/'expected.csv')
    result=[int(x,16) for x in (case/'expected.mem').read_text().splitlines()]
    reference=[]
    for seq, orders in accepted.items():
        orders=orders or [(0,0,0,0,0,0)]
        for i,(instrument,oid,price,qty,action,side) in enumerate(orders):
            reference.append((seq,instrument,oid,price,qty,action,side,int(i==0),int(i+1==len(orders))))
    keys=('packet_seq','instrument_id','order_id','price_1e9','qty','action','side','sop','tlast')
    check(len(result)==len(csv_rows)==len(reference)==info['expected_words'],'expected length')
    for full,row,desired in zip(result,csv_rows,reference):
        check(tuple(int(row[k]) for k in keys)==desired,'decoded order differs from golden CSV')
        s,inst,oid,price,qty,act,side,sop,last=desired
        x=full & (2**256-1)
        check(int(row['tdata_hex'],16)==x,'golden mem / CSV mismatch')
        def read(low,width):
            return (x>>low)&((1<<width)-1)
        check((read(0,32),read(48,32),read(80,64),read(144,64),read(208,32),read(240,3),
               read(243,1),read(244,1),full>>256)==
              (s,inst&0xffffffff,oid,price&0xffffffffffffffff,qty,act,side,sop,last),'golden packing')
        check(read(32,16)==0 and read(245,11)==0,'unused bits')

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('dataset',type=Path)
    p.add_argument('schema_xml',type=Path,help='CME production templates_FixBinary.xml v13')
    a=p.parse_args()
    check(hashlib.sha256(a.schema_xml.read_bytes()).hexdigest()==SHA256,'schema SHA-256 mismatch')
    root=ET.parse(a.schema_xml).getroot()
    templates={int(node.attrib['id']):node for node in root if 'id' in node.attrib}
    types={node.attrib['name']:node for node in root.find('types')}
    count=0
    for case in sorted((a.dataset/'cases').iterdir()):
        try:
            verify_case(case,templates,types)
        except ValueError as exc:
            raise SystemExit(f'{case.name}: {exc}')
        count+=1
    print(f'PASS: {count} cases, CME XML layouts, malformed datagrams, input TLAST and golden output')
