"""Pinned ICsprout55 v2 SVT 9T NLDM. Extract selected corners only."""
from pathlib import Path
import hashlib
import subprocess
import tarfile

ROOT=Path(__file__).resolve().parents[1]
DEST=ROOT/'build/ics55'
ASSET='ICsprout55_SC9T_BASIC_SVT_liberty_nldm.tar.bz2'
URL='https://github.com/openecos-projects/icsprout55-pdk/releases/download/v2-2026.10.28/'+ASSET
ARCHIVE='8ce6157b70e9e85e03b66525ed2fd3a88f630393483b40d3799555cb869c125c'
VIEWS={
    'tt_v1p2_25c':'3b1f37c3a9f2a51bb88e9d89414605d3a52a7b0aec69971b57715cc404a4c08a',
    'ss_v1p08_125c':'5514129f090ec6e6b20ec38e89e4b971db98184a796c0b2324dcffd8121d961c',
    'ff_v1p32_-40c':'73d3cb93272bc835bd63971a335b2468020686a6e781612bf9eff5cc5c04ea58',
}

def verify(path,digest):
    with path.open('rb') as f:
        if hashlib.file_digest(f,'sha256').hexdigest()!=digest:
            raise ValueError(f'invalid SHA256 for {path}')

if __name__=='__main__':
    DEST.mkdir(exist_ok=True,parents=True)
    archive=DEST/'svt.tar.bz2'
    needed={f'ICsprout55_9TSVT_{k}_basic_nldm.lib':k for k in VIEWS
            if not (DEST/(k[:2]+'.lib')).exists()}
    if needed:
        if not archive.exists():
            tmp=archive.with_suffix('.part')
            subprocess.run(['curl','--retry','3','-fsSL',URL,'-o',tmp],check=True)
            verify(tmp,ARCHIVE)
            tmp.replace(archive)
        verify(archive,ARCHIVE)
        with tarfile.open(archive,'r|bz2') as tf:
            for member in tf:
                key=needed.pop(Path(member.name).name,None)
                if key and member.isfile():
                    dst=DEST/(key[:2]+'.lib')
                    dst.write_bytes(tf.extractfile(member).read())
                    verify(dst,VIEWS[key])
                if not needed:break
    for k,v in VIEWS.items():
        verify(DEST/(k[:2]+'.lib'),v)
        print('Verified ICS55 v2 SC9T SVT',k)
