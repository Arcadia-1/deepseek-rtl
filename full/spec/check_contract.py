"""Validate RTL, firmware, simulator, and Python literals against soc_contract.json."""
import json
from pathlib import Path
import re
import sys

SPEC_PATH = Path(__file__).resolve().with_name('soc_contract.json')
ROOT = SPEC_PATH.parents[2]


def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8')


def parse_hex(text):
    return int(text.replace('_', ''), 16)


def check_hex_match(errors, rel, pattern, label, expected_int):
    src = read(rel)
    m = re.search(pattern, src)
    if not m:
        errors.append(f'{rel}: missing pattern for {label}')
        return
    actual = parse_hex(m.group(1))
    if actual != expected_int:
        errors.append(f'{rel}: {label} is 0x{actual:x}, expected 0x{expected_int:x}')


def main():
    spec = json.loads(SPEC_PATH.read_text(encoding='utf-8'))
    mem = {k: int(v, 16) for k, v in spec['memory_map'].items()}
    ports = spec['mmio_ports']
    status = {k: int(v, 16) for k, v in spec['status_codes'].items()}
    phases = spec['profile_phases']
    errors = []

    # 1. rtl/ds_pkg.sv: DmaRamEnd and MMIO port localparams.
    pkg = read('rtl/ds_pkg.sv')
    check_hex_match(errors, 'rtl/ds_pkg.sv', r"DmaRamEnd\s*=\s*33'h([0-9a-fA-F_]+)", 'DmaRamEnd', mem['dma_ram_end'])
    for name, expected in ports.items():
        m = re.search(rf'\b{name}\s*=\s*(\d+)', pkg)
        if not m:
            errors.append(f'rtl/ds_pkg.sv: missing MMIO port {name}')
        elif int(m.group(1)) != expected:
            errors.append(f'rtl/ds_pkg.sv: {name}={m.group(1)}, expected {expected}')

    # 2. full/rtl/ds_soc.sv: reset/stack addresses and fault status codes.
    check_hex_match(errors, 'full/rtl/ds_soc.sv', r"\.PROGADDR_RESET\(32'h([0-9a-fA-F_]+)\)", 'PROGADDR_RESET', mem['progaddr_reset'])
    check_hex_match(errors, 'full/rtl/ds_soc.sv', r"\.STACKADDR\(32'h([0-9a-fA-F_]+)\)", 'STACKADDR', mem['stackaddr'])
    check_hex_match(errors, 'full/rtl/ds_soc.sv', r"else if \(mix_fault\)[\s\S]{0,80}?status\s*<=\s*32'h([0-9a-fA-F_]+)", 'residual_fault', status['residual_fault'])
    check_hex_match(errors, 'full/rtl/ds_soc.sv', r"else if \(tile_fault \|\| partial_tile\)[\s\S]{0,80}?status\s*<=\s*32'h([0-9a-fA-F_]+)", 'prefill_fault', status['prefill_fault'])
    check_hex_match(errors, 'full/rtl/ds_soc.sv', r"else if \(reject\)[\s\S]{0,280}?status\s*<=\s*32'h([0-9a-fA-F_]+)", 'dense_fault', status['dense_fault'])
    check_hex_match(errors, 'full/rtl/ds_soc.sv', r"else if \(reject_moe\)[\s\S]{0,80}?status\s*<=\s*32'h([0-9a-fA-F_]+)", 'moe_fault', status['moe_fault'])

    # 3. full/rtl/ds_soc_axi.sv & ds_soc_burst.sv: cfg_error and burst_fault.
    check_hex_match(errors, 'full/rtl/ds_soc_axi.sv', r"cfg_error\s*\?\s*32'h([0-9a-fA-F_]+)", 'cfg_error', status['cfg_error'])
    check_hex_match(errors, 'full/rtl/ds_soc_burst.sv', r"cfg_error\s*\?\s*32'h([0-9a-fA-F_]+)", 'cfg_error', status['cfg_error'])
    check_hex_match(errors, 'full/rtl/ds_soc_burst.sv', r"burst_fault\s*\?\s*32'h([0-9a-fA-F_]+)", 'burst_fault', status['burst_fault'])

    # 4. full/rtl/ds_weight_map.sv & full/deploy/physical.py & full/sim/axi.cpp: RAM_END.
    check_hex_match(errors, 'full/rtl/ds_weight_map.sv', r"new_base>=40'h([0-9a-fA-F_]+)", 'RAM_END', mem['ram_end'])
    phys = read('full/deploy/physical.py')
    m = re.search(r'RAM_END\s*=\s*1\s*<<\s*(\d+)', phys)
    if not m or (1 << int(m.group(1))) != mem['ram_end']:
        errors.append('full/deploy/physical.py: RAM_END mismatch')
    axi_cpp = read('full/sim/axi.cpp')
    m = re.search(r'ram_end\s*=\s*1ULL\s*<<\s*(\d+)', axi_cpp)
    if not m or (1 << int(m.group(1))) != mem['ram_end']:
        errors.append('full/sim/axi.cpp: ram_end mismatch')

    # 5. full/fw/model.h & full/fw/link.ld: firmware memory map.
    fw_checks = [
        ('MODEL', mem['model_base']),
        ('INFO', mem['info_base']),
        ('MAP', mem['map_base']),
        ('MULT', mem['hash_base']),
        ('PRIMES', mem['primes_base']),
        ('ROT', mem['rope_base']),
        ('IO', mem['mmio_base']),
    ]
    for sym, expected in fw_checks:
        check_hex_match(errors, 'full/fw/model.h', rf'#define\s+{sym}\s+\(\([^)]*\)0x([0-9a-fA-F]+)\)', sym, expected)
    check_hex_match(errors, 'full/fw/link.ld', r'\.\s*=\s*0x([0-9a-fA-F]+);', 'progaddr_reset', mem['progaddr_reset'])
    check_hex_match(errors, 'full/fw/link.ld', r'ASSERT\(\.\s*<\s*0x([0-9a-fA-F]+),', 'dma_ram_end', mem['dma_ram_end'])

    # 6. full/deploy/image.py: image load addresses and entry point.
    img_checks = [
        ('tensors.bin', mem['model_base']),
        ('prompt.bin', mem['info_base']),
        ('map.bin', mem['map_base']),
        ('hash.bin', mem['hash_base']),
        ('rope.bin', mem['rope_base']),
    ]
    for fname, expected in img_checks:
        check_hex_match(errors, 'full/deploy/image.py', rf"add\(0x([0-9a-fA-F]+),\s*'{re.escape(fname)}'", fname, expected)

    # 7. full/sim/axi.cpp & full/sim/ram.cpp: logits, stack, work, cfg_error.
    check_hex_match(errors, 'full/sim/axi.cpp', r'address>=0x([0-9a-fA-F]+)\s*&&\s*address<0x04000000', 'dma_ram_end', mem['dma_ram_end'])
    check_hex_match(errors, 'full/sim/axi.cpp', r'address>=0x([0-9a-fA-F]+)\s*&&\s*address<0x03e00000', 'progaddr_reset', mem['progaddr_reset'])
    check_hex_match(errors, 'full/sim/axi.cpp', r'a>=0x([0-9a-fA-F]+)\s*&&\s*a<0x04000000', 'stack_private_base', mem['stack_private_base'])
    check_hex_match(errors, 'full/sim/axi.cpp', r't\.status!=0x([0-9a-fA-F]+)', 'cfg_error', status['cfg_error'])
    check_hex_match(errors, 'full/sim/axi.cpp', r'\(0x([0-9a-fA-F]+)u\+pos\)>>12', 'logits_base', mem['logits_base'])
    check_hex_match(errors, 'full/sim/ram.cpp', r'ram\+0x([0-9a-fA-F]+)', 'logits_base', mem['logits_base'])

    # 8. Profiling phase names in full/sim/axi.cpp and full/tests/layer0.py.
    m = re.search(r'static const char \*names\[\]\s*=\s*\{([^}]+)\}', axi_cpp)
    if not m:
        errors.append('full/sim/axi.cpp: missing phase names array')
    else:
        cpp_phases = re.findall(r'"([^"]+)"', m.group(1))
        if cpp_phases != phases:
            errors.append(f'full/sim/axi.cpp: phases {cpp_phases} != spec {phases}')

    layer0 = read('full/tests/layer0.py')
    m = re.search(r"expected=set\('([^']+)'\s*\n\s*'([^']+)'\.split\(\)\)", layer0)
    if not m:
        errors.append('full/tests/layer0.py: missing expected block-0 phase set')
    else:
        block0_phases = (m.group(1) + m.group(2)).split()
        if block0_phases != phases[:-1]:
            errors.append(f'full/tests/layer0.py: block-0 phases {block0_phases} != spec {phases[:-1]}')

    if errors:
        for e in errors:
            print(f'CONTRACT ERROR: {e}', file=sys.stderr)
        return 1
    print(f'PASS SoC contract check ({len(mem)} addresses, {len(ports)} MMIO ports, '
          f'{len(status)} status codes, {len(phases)} profile phases)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
