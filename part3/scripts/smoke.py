import csv, subprocess, sys
sys.path.insert(0, 'model')
from book_model import *
case = sys.argv[1]; instr = int(sys.argv[2])
rows = list(csv.DictReader(open(f'data/cme/cases/{case}/expected.csv')))
sc = Scenario(sec_id=instr)
for i, r in enumerate(rows):
    sc.E(event_from_word(int(r['tdata_hex'], 16), int(r['tlast'])))
    sc.D(i)
sc.F(len(rows))
sc.write('sim/smoke.cmd', 'sim/smoke.exp')
subprocess.run(['vvp', '-n', 'sim/tb_default.vvp', '+SCRIPT=sim/smoke.cmd', '+OUT=sim/smoke.out', f'+INSTR={instr}'], check=True)
got = open('sim/smoke.out').read().split('\n'); exp = open('sim/smoke.exp').read().split('\n')
print('lines got/exp', len(got), len(exp), 'MATCH' if got == exp else 'MISMATCH')
if got != exp:
    for g, e in zip(got, exp):
        if g != e: print('GOT', g); print('EXP', e); break
else:
    print('\n'.join(got[:5]))
