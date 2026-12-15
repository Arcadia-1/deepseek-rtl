"""Fast worker tests on real, partial RTL runs. No completion is expected."""
import json
from pathlib import Path
import tempfile
import unittest

from prefill import ROOT, execute, exclusive
from slices import PAUSED, STREAMS


class SliceTest(unittest.TestCase):
    def test_restart(self):
        with tempfile.TemporaryDirectory(dir=ROOT/'build') as folder:
            work = Path(folder)
            meta = work/'resume.json'

            def advance():
                with exclusive(work) as fd:
                    execute(work,[3,5],False,False,True,123457,fd)

            def pause(count):
                with self.assertRaises(SystemExit) as event:
                    advance()
                self.assertEqual(event.exception.code,PAUSED)
                self.assertFalse((work/'complete.json').exists())
                record = json.loads(meta.read_text())
                self.assertEqual(record['cycles'],count*123457)
                self.assertEqual(record['parts'],count)
                self.assertEqual(record['slot'],(count-1)%2)
                return work/f"slice-{record['slot']}"

            with exclusive(work), self.assertRaises(BlockingIOError):
                advance()
            slot = pause(1)
            with exclusive(work) as fd, self.assertRaisesRegex(ValueError,'missing successful'):
                execute(work,[3,5],False,True,True,None,fd)
            saved = meta.read_bytes()
            for path in (slot/'state.vlt',slot/'axi.log',work/'fixture.bin'):
                with self.subTest(file=path.name):
                    size = path.stat().st_size
                    with path.open('ab') as f:
                        f.write(b'changed')
                    with self.assertRaisesRegex(ValueError,'different build|changed saved'):
                        advance()
                    self.assertEqual(meta.read_bytes(),saved)
                    with path.open('r+b') as f:
                        f.truncate(size)
            record = json.loads(saved)
            record['identity']['build']['commit'] = 'wrong'
            meta.write_text(json.dumps(record))
            with self.assertRaisesRegex(ValueError,'different build'):
                advance()
            meta.write_bytes(saved)

            # A hard timeout may have extended every live file and left
            # a partial prefix. The sealed copy must win on retry.
            for name in (*STREAMS,'prefix.bin'):
                with (work/name).open('ab') as out:
                    out.write(b'INTERRUPTED')
            (work/'resume.pending').write_text('partial')
            second = pause(2)
            for name in STREAMS:
                current = (second/name).read_bytes()
                self.assertTrue(current.startswith((slot/name).read_bytes()))
                self.assertNotIn(b'INTERRUPTED',current)
            self.assertFalse((second/'prefix.bin').exists())
            pause(3)


if __name__=='__main__':
    unittest.main()
