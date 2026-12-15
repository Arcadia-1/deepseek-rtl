"""Summarize the complete ICsprout55 matrix and fail on missing or failed checks."""
import argparse
import csv
import math
from pathlib import Path
import re

DIR = Path(__file__).resolve().parents[1] / 'build/ics55'
BLOCKS = ('ds_bf_round', 'ds_dot8', 'ds_dot32', 'ds_store_queue', 'ds_quant', 'ds_swiglu',
          'ds_stream_dma', 'ds_axi_bridge', 'ds_fp8_block', 'ds_host_output', 'ds_residual_dma',
          'ds_moe_mmio')
LOGIC_BLOCKS = ('ds_dense', 'ds_axi_stream', 'ds_wide_dma', 'ds_cpu_cache', 'ds_stack_ram',
                'ds_weight_map')
MEMORY_BLOCKS = ('ds_axi_stream', 'ds_dense', 'ds_stack_ram')


def read_area(block):
    stat = (DIR / f'{block}.check').read_text()
    unknown = re.findall(r'Area for cell type (.+?) is unknown', stat)
    if unknown:
        raise ValueError(f'{block}: missing Liberty area for {sorted(set(unknown))}')
    reports = re.findall(r"Chip area for (?:top )?module '([^']+)':\s*(\S+)", stat)
    areas = {float(area) for name, area in reports if name.lstrip('\\') == block}
    if len(areas) != 1:
        raise ValueError(f'{block}: missing or inconsistent area reports')
    area = areas.pop()
    if not math.isfinite(area) or area <= 0:
        raise ValueError(f'{block}: invalid area')
    return area


def read_case(block, corner, period, area, scope):
    text = (DIR / f'{block}-{corner}-{period}.log').read_text()
    if re.findall(r'^DS_SCOPE (.+)$', text, re.M) != [scope]:
        raise ValueError(f'{block}: missing or incorrect analysis scope')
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
    checks = re.findall(r'^DS_DRC (\w+) (\d+)[ \t]*$', text, re.M)
    if [name for name, _ in checks] != ['max_slew', 'max_capacitance', 'max_fanout']:
        raise ValueError(f'{block}: missing or duplicate electrical check counts')
    violations = {name + '_violations': int(count) for name, count in checks}
    power_row = re.search(r'^Total +(.+)$', text, re.M)
    if not power_row or len(power_row[1].split()) < 4:
        raise ValueError(f'{block}: missing power report')
    power = [float(value) for value in power_row[1].split()[:4]]
    if not all(math.isfinite(value) and value >= 0 for value in power):
        raise ValueError(f'{block}: invalid power report')
    passed = (all(label == 'MET' for _, label in slacks) and
              min(setup, hold, tns, hold_tns) >= 0 and not any(violations.values()))
    return dict(scope=scope, logic_only=scope=='logic-only', block=block, corner=corner, MHz=1000 // period, setup_ns=setup,
                hold_ns=hold, setup_tns_ns=tns, hold_tns_ns=hold_tns, cell_area=area,
                leakage_W=power[2], total_W=power[3],
                status='PASS' if passed else 'FAIL', **violations)


def main():
    global DIR
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require', type=int, choices=(100, 250, 500), default=100)
    parser.add_argument('--dense', action='store_true', help='require all 32-lane dense macro cases')
    parser.add_argument('--stack', action='store_true', help='require private stack macro cases')
    parser.add_argument('--stream', action='store_true', help='require AXI stream backlog macro cases')
    parser.add_argument('--logic-only', action='store_true', help='only use isolated memory-cut logs')
    args = parser.parse_args()
    scope = 'logic-only' if args.logic_only else 'blocks'
    if args.logic_only:
        if args.dense or args.stream or args.stack:
            parser.error('logic-only reports cannot qualify SRAM adapters')
        DIR = DIR.with_name('ics55-logic-only')
    print('Analysis scope:', scope)
    for sinks in (8, 24):
        control = (DIR / f'fanout-{sinks}.log').read_text()
        counts = re.findall(r'^DS_FANOUT_CONTROL (\d+)$', control, re.M)
        if len(counts) != 1 or (int(counts[0]) > 0) != (sinks > 16):
            raise ValueError('fanout control did not establish a working constraint')
    # Do not reuse residual logs from a previous run with different adapters.
    blocks = (DIR / 'completed-blocks.txt').read_text().split()
    required_blocks = LOGIC_BLOCKS if args.logic_only else BLOCKS
    allowed = LOGIC_BLOCKS if args.logic_only else BLOCKS + MEMORY_BLOCKS
    if (len(set(blocks)) != len(blocks) or not set(required_blocks) <= set(blocks) or
            set(blocks) - set(allowed)):
        raise ValueError('unexpected or incomplete ICsprout55 block list')
    for name, required in zip(MEMORY_BLOCKS, (args.stream, args.dense, args.stack)):
        if name not in blocks:
            if required:
                raise SystemExit(f'{name} requires a completed run with authorized macro views')
            print(f'SKIPPED {name} without macro views. Reporting partial block timing only.')
    areas = {block: read_area(block) for block in blocks}
    rows = [read_case(block, corner, period, areas[block], scope) for block in blocks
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
            print('FAIL', r['block'], r['corner'], 'setup', r['setup_ns'], 'hold', r['hold_ns'],
                  {k: v for k, v in r.items() if k.endswith('_violations') and v})
    if any(r['status'] != 'PASS' and r['MHz'] <= args.require for r in rows):
        raise SystemExit(f'ICsprout55 {scope} pre-layout timing failed at or below {args.require} MHz')


if __name__ == '__main__':
    main()
