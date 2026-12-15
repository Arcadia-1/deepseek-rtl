"""Synthetic format tests only. No inference or arithmetic qualification."""
from pathlib import Path
import tempfile
import unittest

import numpy as np
from compare_traces import differences, read, reports
from traces import compressed_size, finish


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
            (folder/'prefix.bin').write_bytes(bytes(compressed_size(len(prompt)+len(tokens)-1)))
            checks = ''.join(f'KV_CHECK window_crossed=0 sparse_replay=0 index={i} '
                             f'positions={len(prompt)+i} logits=64\n' for i in range(len(tokens)))
            (folder/'axi.log').write_text(
                checks+f'AXI cycles=100 reads=6 writes=9 tokens={len(tokens)} halted=1 status={status} trap=0\n')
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

    def test_decode_record(self):
        serial = finish(self.write('rtl-serial'),'rtl-serial')
        path = self.write('rtl-tiled')
        kv = path/'prefix.bin'
        data = kv.read_bytes()
        kv.write_bytes(data[:-512])
        with self.assertRaisesRegex(ValueError,'prefix size'):
            finish(path,'rtl-tiled')
        kv.write_bytes(data[:-512]+b'X'+data[-511:])
        tiled = finish(path,'rtl-tiled')
        with self.assertRaisesRegex(ValueError,'compressed KV'):
            list(reports(serial,tiled,True))
        kv.write_bytes(data)
        with self.assertRaisesRegex(ValueError,'trace files changed'):
            read(path)

    def test_coverage_receipt(self):
        path = self.write('rtl-serial')
        log = path/'axi.log'
        first,second,summary = log.read_text().splitlines(keepends=True)
        for damaged in (first+summary,first+first+summary,second+first+summary,
                        first+second.replace('logits=64','logits=63')+summary):
            log.write_text(damaged)
            with self.assertRaisesRegex(ValueError,'coverage record'):
                finish(path,'rtl-serial')
            self.assertFalse((path/'trace.json').exists())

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
