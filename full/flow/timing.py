"""Summarize the complete ICsprout55 matrix and fail on missing or failed checks."""
import argparse
import csv
from pathlib import Path
import re

DIR = Path(__file__).resolve().parents[1] / 'build/ics55'
BLOCKS = ('ds_bf_round', 'ds_dot8', 'ds_quant', 'ds_swiglu',
          'ds_stream_dma', 'ds_axi_bridge', 'ds_axi_stream')


def read_case(block, corner, period):
    text = (DIR / f'{block}-{corner}-{period}.log').read_text()
    if re.search(r'Warning:|Error:|unconstrained|\[(?:ERROR|WARNING)\b', text, re.I):
        raise ValueError(f'{block}: inspect STA diagnostics')
    paths = re.findall(r'Path Type: (max|min)', text)
    slacks = re.findall(r'^\s*(-?[0-9.]+) +slack \((MET|VIOLATED)\)', text, re.M)
    if paths != ['max', 'min'] or len(slacks) != 2:
        raise ValueError(f'{block}: missing setup/hold reports')
    setup, hold = [float(pair[0]) for pair in slacks]
    totals = re.findall(r'^tns (max|min)\s+([-\d.]+)\s*$', text, re.M)
    if [kind for kind, _ in totals] != ['max', 'min']:
        raise ValueError(f'{block}: missing setup or hold TNS')
    tns, hold_tns = (float(value) for _, value in totals)
    power = re.search(r'^Total +(.+)$', text, re.M)[1].split()
    stat = (DIR / f'{block}.check').read_text()
    area = float(re.search(r'Chip area for module .*: ([\d.]+)', stat)[1])
    passed = all(label == 'MET' for _, label in slacks) and min(setup, hold, tns, hold_tns) >= 0
    return dict(block=block, corner=corner, MHz=1000 // period, setup_ns=setup,
                hold_ns=hold, setup_tns_ns=tns, hold_tns_ns=hold_tns, cell_area=area,
                leakage_W=power[2], total_W=power[3],
                status='PASS' if passed else 'FAIL')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require', type=int, choices=(100, 250, 500), default=100)
    parser.add_argument('--dense', action='store_true', help='require all 32-lane dense macro cases')
    args = parser.parse_args()
    blocks = BLOCKS + (('ds_dense',) if args.dense else ())
    rows = [read_case(block, corner, period) for block in blocks
            for corner in ('ss', 'tt', 'ff') for period in (10, 4, 2)]
    with (DIR / 'timing.csv').open('w') as f:
        writer = csv.DictWriter(f, fieldnames=rows[0], lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)
    for mhz in (100, 250, 500):
        cases = [r for r in rows if r['MHz'] == mhz]
        failures = [r for r in cases if r['status'] != 'PASS']
        print(f'{mhz} MHz: {len(cases)-len(failures)}/{len(cases)} block corners passed')
        for r in failures:
            print('FAIL', r['block'], r['corner'], 'setup', r['setup_ns'], 'hold', r['hold_ns'])
    if any(r['status'] != 'PASS' and r['MHz'] <= args.require for r in rows):
        raise SystemExit(f'ICsprout55 pre-layout timing failed at or below {args.require} MHz')


if __name__ == '__main__':
    main()
