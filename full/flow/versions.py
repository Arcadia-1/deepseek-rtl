"""Record the actual shared worker tool versions and reject old front ends."""
import re
import subprocess
from pathlib import Path

tools = (
    (['yosys', '-V'], r'Yosys (\d+)\.(\d+)', (0, 71)),
    (['verilator', '--version'], r'Verilator (\d+)\.(\d+)', (5, 54)),
    (['iverilog', '-V'], r'Icarus Verilog version (\d+)\.(\d+)', (13, 0)),
    (['verible-verilog-lint', '--version'], None, None),
)
output = Path(__file__).resolve().parents[1] / 'build/eda-versions.txt'
failures = []
with output.open('w') as log:
    for args, pattern, minimum in tools:
        text = subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)
        log.write('$ ' + ' '.join(args) + '\n' + text + '\n')
        print(args[0], text.splitlines()[0])
        if pattern:
            found = re.search(pattern, text)
            if not found or tuple(map(int, found.groups())) < minimum:
                failures.append(args[0])
if failures:
    raise SystemExit('Missing or outdated version information for ' + ', '.join(failures))
