"""Restart one reduced simulation. Only completed subprocesses publish state."""
from contextlib import contextmanager
import fcntl
import json
import shutil
import subprocess

from run import ROOT, sha

PAUSED = 75
STREAMS = ('tokens.log', 'axi.log', 'logits.f32', 'residuals.f32')
PAYLOADS = (*STREAMS, 'prefix.bin')


@contextmanager
def exclusive(work):
    # A second worker must not reset a live simulation's output files.
    with (work/'capture.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield lock.fileno()


def publish(path, metadata):
    tmp = path.with_suffix('.pending')
    with tmp.open('w') as out:
        json.dump(metadata, out, sort_keys=True)
        out.write('\n')
    tmp.replace(path)


def inputs(work):
    files = ['spec.json', 'map.cfg', 'axi.txt']
    files += [p.name for p in work.glob('*.bin') if p.name!='prefix.bin']
    return {name:sha(work/name) for name in files}


def inventory(slot):
    names = ['state.vlt', *STREAMS]
    if (slot/'prefix.bin').exists():
        names.append('prefix.bin')
    if not (slot/'state.vlt').stat().st_size:
        raise ValueError('empty simulator checkpoint')
    return {name:sha(slot/name) for name in names}


def copy_streams(src, dst):
    for name in PAYLOADS:
        if name=='prefix.bin' and not (src/name).exists():
            (dst/name).unlink(missing_ok=True)
        else:
            shutil.copyfile(src/name, dst/name)


class Slices:
    def __init__(self, work, build, env):
        self.work = work
        self.meta = work/'resume.json'
        self.identity = dict(build=build, inputs=inputs(work),
                             layout=env['DS_TRACE_LAYOUT'], limit=env['DS_LIMIT'])
        if not 0<int(env['DS_LIMIT'])<1<<64:
            raise ValueError('invalid total simulation budget')
        self.env = env.copy()
        self.start = 0
        self.parts = 0
        self.next = 0
        if self.meta.exists():
            record = json.loads(self.meta.read_text())
            if record['identity']!=self.identity or record['slot'] not in (0,1):
                raise ValueError('different build, inputs or slice configuration')
            slot = work/f"slice-{record['slot']}"
            if record['files']!=inventory(slot):
                raise ValueError('changed saved state or output stream')
            self.start = record['cycles']
            self.parts = record['parts']
            if not (0<self.start<int(env['DS_LIMIT']) and 0<self.parts<=self.start):
                raise ValueError('invalid checkpoint position')
            self.next = 1-record['slot']
            self.env['DS_LOAD_STATE'] = str(slot/'state.vlt')
            # Discard uncommitted output left by a failed or killed worker.
            copy_streams(slot,work)
        (work/'trace.json').unlink(missing_ok=True)

    def advance(self, executable, cycles, current_build, lock_fd):
        slot = self.work/f'slice-{self.next}'
        slot.mkdir(exist_ok=True)
        state = slot/'state.vlt'
        state.unlink(missing_ok=True)
        stop = min(self.start+cycles,int(self.env['DS_LIMIT']))
        self.env.update(DS_SLICE_START=str(self.start), DS_SLICE_STOP=str(stop),
                        DS_SAVE_STATE=str(state))
        mode = 'ab' if self.start else 'wb'
        with (self.work/'tokens.log').open(mode) as out, (self.work/'axi.log').open(mode) as err:
            result = subprocess.run([executable,self.work],cwd=ROOT.parent,env=self.env,
                                    pass_fds=(lock_fd,),stdout=out,stderr=err)
        if result.returncode not in (0,PAUSED):
            result.check_returncode()
        if current_build()!=self.identity['build'] or inputs(self.work)!=self.identity['inputs']:
            raise ValueError('build or image changed during simulation')
        if result.returncode==0:
            return
        if stop>=int(self.env['DS_LIMIT']):
            raise ValueError('checkpoint cannot extend the sequence budget')
        copy_streams(self.work,slot)
        publish(self.meta, dict(slot=self.next, cycles=stop, parts=self.parts+1,
                                identity=self.identity, files=inventory(slot)))
        print('PAUSED',self.work.name,'cycle',stop,'rerun the same job to continue',flush=True)
        raise SystemExit(PAUSED)
