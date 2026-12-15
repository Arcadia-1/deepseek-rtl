"""Synthetic format tests only. No inference or arithmetic qualification."""
from pathlib import Path
import tempfile
import unittest

import numpy as np
from compare_traces import differences, read, reports
from completion import require_halt, token_ids
from traces import finish


class TraceTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def write(self,source,tokens=(3,4),prompt=(2,7),status=0):
        folder = self.root/source
        folder.mkdir()
        np.array([len(prompt),2,32,*prompt],'<u4').tofile(folder/'prompt.bin')
        (folder/'tokens.log').write_text(''.join(f'TOKEN {i}\n' for i in tokens))
        if source!='gpu':
            (folder/'axi.log').write_text(
                f'AXI cycles=100 reads=6 writes=9 tokens={len(tokens)} halted=1 status={status} trap=0\n')
        logits = np.zeros((len(tokens),64),'<f4')
        for j,k in enumerate(tokens):
            logits[j,k] = 1.
        logits.tofile(folder/'logits.f32')
        np.ones((len(tokens),40,4,32),'<f4').tofile(folder/'residuals.f32')
        return folder

    def test_prefix_stop(self):
        ref = finish(self.write('gpu',(1,)),'gpu')
        rtl = finish(self.write('rtl-serial'),'rtl-serial')
        rows = list(reports(ref,rtl,False))
        self.assertEqual(len(rows),1)
        self.assertFalse(rows[0]['top1_match'])
        self.assertEqual(rows[0]['input_position'],1)
        self.assertEqual(len(rows[0]['layer_relative_l2']),40)
        wrong = finish(self.write('rtl-tiled',prompt=(7,2)),'rtl-tiled')
        with self.assertRaises(ValueError):
            list(reports(ref,wrong,False))

    def test_exact(self):
        a = finish(self.write('rtl-serial'),'rtl-serial')
        path = self.write('rtl-tiled')
        states = np.fromfile(path/'residuals.f32','<f4').reshape(2,40,4,32)
        states[1,39,3,31] = 2.
        states.tofile(path/'residuals.f32')
        finish(path,'rtl-tiled')
        rows = list(reports(a,read(path),True))
        self.assertIsNone(rows[0]['first_residual_mismatch'])
        self.assertEqual(rows[1]['first_residual_mismatch'],[39,3,31])
        self.assertEqual(differences(np.array([0.],'<f4'),np.array([-0.],'<f4')),[0])
        a.commit = 'different'
        with self.assertRaises(ValueError):
            list(reports(a,read(path),True))
        (path/'tokens.log').write_text('TOKEN 1\n')
        with self.assertRaises(ValueError):
            read(path)

    def test_invalid_completion(self):
        for source,tokens,status in [('gpu',(3,),0),('rtl-serial',(1,3),0),('rtl-tiled',(3,4),771)]:
            with self.subTest(source=source), self.assertRaises(ValueError):
                finish(self.write(source,tokens,status=status),source)

    def test_generation_records(self):
        self.assertEqual(token_ids(['TOKEN 1\n'], 2, 64), [1])
        for line in ('TOKEN -1', 'TOKEN 64', 'TOKEN 3 4', 'TOKEN 2x', 'TOKEN'):
            with self.subTest(line=line), self.assertRaises(ValueError):
                token_ids([line], 1, 64)
        for axi, summary in (
            (True, 'AXI cycles=100 reads=6 writes=9 tokens=1 halted=1 status=0 trap=0'),
            (False, 'cycles=100 reads=6 layers=40 tokens=1 halt=1 status=0 trap=0'),
        ):
            require_halt([summary], 1, axi=axi)
            for lines in ([], [summary, summary], [summary.replace('tokens=1', 'tokens=2')],
                          [summary.replace('trap=0', 'trap=1')], [summary.replace('100', 'bad')]):
                with self.subTest(lines=lines), self.assertRaises(ValueError):
                    require_halt(lines, 1, axi=axi)

    def test_invalid_data(self):
        for source,filename,value in [('gpu','logits.f32',float('nan')),
                                      ('rtl-serial','residuals.f32',.123456),
                                      ('rtl-tiled','logits.f32',2.)]:
            path = self.write(source)
            with (path/filename).open('r+b') as file:
                file.write(np.array([value],'<f4').tobytes())
            with self.subTest(source=source), self.assertRaises(ValueError):
                finish(path,source)
            self.assertFalse((path/'trace.json').exists())
            (path/filename).write_bytes(b'')
            with self.assertRaises(ValueError):
                finish(path,source)


if __name__=='__main__':
    unittest.main()
