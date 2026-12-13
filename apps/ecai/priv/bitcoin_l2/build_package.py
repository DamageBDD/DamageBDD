#!/usr/bin/env python3
"""Stage an Arch makepkg tree or build a dependency-declared Debian package."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE=Path(__file__).resolve().parent
PKG=HERE/'packaging'
FILES={
    HERE/'ecai_btc.py':'usr/lib/ecai-bitcoin-l2/ecai_btc.py',
    HERE/'ecai_btc_node.py':'usr/lib/ecai-bitcoin-l2/ecai_btc_node.py',
    PKG/'ecai-bitcoin-l2':'usr/bin/ecai-bitcoin-l2',
    PKG/'ecai-bitcoin-l2.service':'usr/lib/systemd/system/ecai-bitcoin-l2.service',
    PKG/'sysusers.conf':'usr/lib/sysusers.d/ecai-bitcoin-l2.conf',
    PKG/'tmpfiles.conf':'usr/lib/tmpfiles.d/ecai-bitcoin-l2.conf',
    PKG/'config.default.json':'usr/share/ecai-bitcoin-l2/config.default.json',
    HERE/'NODE.md':'usr/share/doc/ecai-bitcoin-l2/NODE.md',
}

def copy(src,dest,mode=0o644):
    dest.parent.mkdir(parents=True,exist_ok=True); shutil.copyfile(src,dest); dest.chmod(mode)

def arch(out):
    out.mkdir(parents=True,exist_ok=False)
    for p in FILES: copy(p,out/p.name)
    copy(PKG/'ecai-bitcoin-l2.install',out/'ecai-bitcoin-l2.install')
    recipe=(PKG/'PKGBUILD').read_text()
    import re
    names=re.search(r'^source=\(([^\n]+)\)',recipe,re.M).group(1).replace("'",'').split()
    hashes=' '.join("'"+hashlib.sha256((out/n).read_bytes()).hexdigest()+"'" for n in names)
    (out/'PKGBUILD').write_text(recipe.replace('@HASHES@',hashes))
    print(f'Arch source staged: {out}\nRun as non-root: cd {out} && makepkg -s')

def deb(out):
    if out.exists(): raise FileExistsError(out)
    out.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp); control=root/'DEBIAN'; control.mkdir()
        for src,dest in FILES.items(): copy(src,root/dest,0o755 if dest.startswith('usr/bin/') else 0o644)
        for hook in ('postinst','prerm','postrm'): copy(PKG/hook,control/hook,0o755)
        (control/'control').write_text('''Package: ecai-bitcoin-l2
Version: 0.2.0-1
Section: net
Priority: optional
Architecture: all
Maintainer: ECAI maintainers <maintainers@example.invalid>
Depends: python3, python3-cryptography, iproute2, systemd, init-system-helpers
Description: Boot-managed ECAI Bitcoin Ethernet sync companion
 Signed block transport over experimental EtherType 0x88B6 using local Bitcoin Core.
''')
        subprocess.run(['dpkg-deb','--root-owner-group','--build',str(root),str(out)],check=True)

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__); parser.add_argument('format',choices=['arch','deb']); parser.add_argument('output',type=Path); args=parser.parse_args()
    (arch if args.format=='arch' else deb)(args.output.resolve())
