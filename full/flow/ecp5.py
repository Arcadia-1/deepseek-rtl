"""Extract the single-clock routed result. No timing estimates before routing."""
import json
from pathlib import Path
import sys

directory = Path(sys.argv[1])
report = json.loads((directory/'report.json').read_text())
(clock, timing), = report['fmax'].items()
achieved = timing['achieved']
target = timing['constraint']
if target <= 0 or achieved <= 0:
    raise ValueError('invalid frequency')
path, = [p['path'] for p in report['critical_paths']
         if p['from'] == p['to'] == 'posedge ' + clock]
delay = sum(segment['delay'] for segment in path)
if abs(delay-1000/achieved) > 0.01:
    raise ValueError('inconsistent critical path')
print('Clock', clock)
print(f'Constraint {target:.2f} MHz, Fmax {achieved:.4f} MHz, '
      f'period {delay:.4f} ns, slack {1000/target-delay:+.4f} ns')
print('Critical path', path[0]['from']['cell'], 'to', path[-1]['to']['cell'])
for resource, stats in report['utilization'].items():
    if stats['used']:
        print(resource, stats['used'], '/', stats['available'])
if achieved < target:
    raise SystemExit('Routed clock constraint failed')
