"""Run short programs on the real CPU and pass their output through the deployment reader."""
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest

from rv32 import load_word, store

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'deploy'))
from physical import RAM_END, records
from run import generate_rtl

# Slot one, page zero. The first scalar load ends exactly at the backing
# file boundary. Its high two bytes are zero, so padding a short read
# would leave a plausible token 42.
START = (0x400000b7, 0x80000137, 0x20000193, store(3, 1),
         load_word(4, 2, 4), store(4, 1, 4))
LOOP = 0x0000006f
HALT = (store(0, 1, 8), LOOP)
EOS = (0x00100293, store(5, 1, 4))
# A BF16 row with zero activations still requires every weight beat.
DENSE = (
    0x400000b7, 0x10000313, store(0, 1, 16*4), store(6, 1, 17*4),
    0x02000193, store(3, 1, 6*4),  # K=32
    0x010001b7, 0x00118193, store(3, 1, 7*4),  # one BF16 row
    *((store(0, 1, 4*4),)*32),
    store(0, 1, 5*4), load_word(4, 1, 8*4), store(4, 1, 4),
)
TOPS = {'obj': 'Vds_soc', 'axi': 'Vds_soc_axi', 'burst': 'Vds_soc_burst'}


class CompletionTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=ROOT/'build')
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name)
        self.weight = self.path/'weight.bin'
        self.weight.write_bytes(struct.pack('<II', 6, 42))
        # Map 16 bytes but back only the first eight for the late DECERR.
        (self.path/'map.cfg').write_bytes(records([(1, RAM_END, 16)]))
        (self.path/'axi.txt').write_text(f'R 65536 code\nW {RAM_END} {self.weight}\n')
        self.manifest = f'R 65536 code\nW 1 {self.weight}\n'
        (self.path/'memory.txt').write_text(self.manifest)

    def invoke(self, top, tail, budget, start=START):
        code = start + tail
        (self.path/'code').write_bytes(struct.pack(f'<{len(code)}I', *code))
        env = {k:v for k,v in os.environ.items() if not k.startswith('DS_')}
        env.update(DS_LIMIT='50000', DS_PROFILE='1', DS_STALL='1')
        self.out, self.log = StringIO(), StringIO()
        with redirect_stdout(self.out), redirect_stderr(self.log):
            return generate_rtl(ROOT/'build'/top/TOPS[top], self.path, budget, 64,
                                axi=top!='obj', env=env)

    def test_clean(self):
        for top in TOPS:
            with self.subTest(top=top):
                self.assertEqual(self.invoke(top, HALT, 1), [42])
                self.assertEqual(self.invoke(top, EOS + HALT, 3), [42])
                self.assertIn(' tokens=2 ', self.log.getvalue())

    def test_failed_after_one_token(self):
        for top in TOPS:
            missing = 'bad weight read, slot=1 offset=8 bytes=4' if top=='obj' else 'status=771'
            for name, tail, marker in (
                ('software', (store(4, 1, 8), LOOP), 'status=42'),
                ('trap', (0x00100073, LOOP), 'trap=1'),
                ('timeout', (LOOP,), 'cycles=50000 '),
                ('missing', (load_word(5, 2, 8),) + HALT, missing),
            ):
                with self.subTest(top=top, case=name):
                    with self.assertRaises(RuntimeError):
                        self.invoke(top, tail, 1)
                    log = self.log.getvalue()
                    self.assertIn(marker, log)
                    self.assertIn(' tokens=1', log)
                    self.assertEqual(self.out.getvalue(), '')

    def test_bad_sequence_despite_clean_halt(self):
        for top in TOPS:
            for name, tail, budget in (
                ('short', HALT, 2),
                ('extra', EOS + HALT, 1),
                ('after-eos', EOS + (store(4, 1, 4),) + HALT, 3),
                ('vocabulary', (0x04000293, store(5, 1, 4)) + HALT, 2),
            ):
                with self.subTest(top=top, case=name):
                    with self.assertRaises(ValueError):
                        self.invoke(top, tail, budget)
                    self.assertIn('status=0 trap=0', self.log.getvalue())
                    self.assertEqual(self.out.getvalue(), '')

    def test_dense_tail(self):
        self.weight.write_bytes(bytes(64))
        self.assertEqual(self.invoke('obj', HALT, 1, DENSE), [0])
        for size in range(57, 64):
            with self.subTest(size=size):
                self.weight.write_bytes(bytes(size))
                with self.assertRaises(RuntimeError):
                    self.invoke('obj', HALT, 1, DENSE)
                self.assertIn('bad weight read, slot=1 offset=56 bytes=8 tokens=0',
                              self.log.getvalue())

    def test_logical_image(self):
        for size in (5, 6, 7):
            with self.subTest(size=size):
                self.weight.write_bytes(struct.pack('<II', 6, 42)[:size])
                with self.assertRaises(RuntimeError):
                    self.invoke('obj', HALT, 1)
                self.assertIn('bad weight read, slot=1 offset=4 bytes=4', self.log.getvalue())
        self.weight.write_bytes(struct.pack('<II', 6, 42))
        for extra, message in ((f'W 1 {self.weight}', 'duplicate weight slot'),
                               ('R 65536 code', 'duplicate RAM region'),
                               ('R 65532 weight.bin', 'overlapping logical RAM')):
            with self.subTest(segment=extra):
                (self.path/'memory.txt').write_text(self.manifest + extra + '\n')
                with self.assertRaises(RuntimeError):
                    self.invoke('obj', HALT, 1)
                self.assertIn(message, self.log.getvalue())
                self.assertNotIn('pos=', self.log.getvalue())
        (self.path/'memory.txt').write_text(self.manifest + 'R 65528 weight.bin\n')
        self.assertEqual(self.invoke('obj', HALT, 1), [42])


if __name__ == '__main__':
    unittest.main(verbosity=2)
