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
    constants = set((DIR / f'{block}.constant').read_text().splitlines())
    # OpenSTA 2.0.17 lists constant outputs and flip-flop data pins in
    # check_setup. Audit the latter in the actual netlist read by OpenSTA.
    netlist = (DIR / f'{block}.v').read_text()
    tied_data = {name + '/D' for name, body in re.findall(
        r'^\s*(?:E?DFFQX\w+_9TSVT)\s+(\w+)\s*\(([^;]+)\);', netlist, re.M)
        if re.search(r"\.D\(1'b[01]\)", body)}
    tied = constants | tied_data
    warning = re.search(r'Warning: There (?:are|is) (\d+) unconstrained endpoints?\.\n((?:  [^\n]+\n)+)', text)
    if warning:
        pins = set(warning[2].split())
        if len(pins) != int(warning[1]) or pins != tied:
            raise ValueError(f'{block}: unexpected unconstrained pins {pins ^ tied}')
        text = text.replace(warning[0], '')
    if 'Error:' in text or 'Warning:' in text or 'unconstrained' in text:
        raise ValueError(f'{block}: inspect STA diagnostics')
    paths = re.findall(r'Path Type: (max|min)', text)
    slacks = re.findall(r'^\s*(-?[0-9.]+) +slack \((MET|VIOLATED)\)', text, re.M)
    if paths != ['max', 'min'] or len(slacks) != 2:
        raise ValueError(f'{block}: missing setup/hold reports')
    setup, hold = [float(pair[0]) for pair in slacks]
    tns = float(re.search(r'^tns ([-\d.]+)', text, re.M)[1])
    power = re.search(r'^Total +(.+)$', text, re.M)[1].split()
    stat = (DIR / f'{block}.check').read_text()
    area = float(re.search(r'Chip area for module .*: ([\d.]+)', stat)[1])
    passed = all(label == 'MET' for _, label in slacks) and min(setup, hold, tns) >= 0
    return dict(block=block, corner=corner, MHz=1000 // period, setup_ns=setup,
                hold_ns=hold, setup_tns_ns=tns, cell_area=area,
                leakage_W=power[2], total_W=power[3], constant_outputs=len(constants), tied_ff_d=len(tied_data),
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
