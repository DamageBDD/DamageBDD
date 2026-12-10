"""Optional real Bitcoin Core consensus test; Ethernet delivery is simulated."""
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from test_ecai_btc import codecs, MemoryLink
import ecai_btc as e


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1',0)); return s.getsockname()[1]

@unittest.skipUnless(shutil.which('bitcoind'),'bitcoind not installed')
class TestRealCore(unittest.TestCase):
    def test_isolated_regtest(self):
        with tempfile.TemporaryDirectory(prefix='ecai-btc-regtest-') as root:
            procs=[]; rpcs=[]
            try:
                for name in ('source','sink'):
                    data=Path(root,name); data.mkdir(); port=free_port()
                    log=(data/'stdout.log').open('wb')
                    try:
                        p=subprocess.Popen(['bitcoind','-regtest',f'-datadir={data}',
                            '-conf=/dev/null','-server=1','-listen=0','-networkactive=0',
                            f'-rpcport={port}','-rpcbind=127.0.0.1','-rpcallowip=127.0.0.1',
                            '-printtoconsole=1'],stdout=log,stderr=subprocess.STDOUT)
                    finally: log.close()
                    procs.append(p); rpc=e.CoreRPC(port,data/'regtest'/'.cookie'); rpcs.append(rpc)
                    deadline=time.monotonic()+45
                    while True:
                        if p.poll() is not None: self.fail((data/'stdout.log').read_text())
                        try: rpc('getblockchaininfo'); break
                        except (OSError,e.RPCError):
                            if time.monotonic()>deadline: self.fail('Core startup timeout')
                            time.sleep(.2)
                source,sink=rpcs
                # Regtest supports testnet-format Base58 addresses. No wallet or real funds.
                source('generatetoaddress',5,'mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn')
                c,s=codecs(); link=MemoryLink(e.Server(s,None,e.Provider(source)),drop=e.CHUNKS,reverse=True)
                result=e.Client(c,link,timeout=.2).sync(sink,10)
                self.assertEqual(result['state'],'same_tip')
                self.assertEqual(sink('getblockcount'),5)
                self.assertEqual(source('getbestblockhash'),sink('getbestblockhash'))
                self.assertTrue(sink('verifychain',4,5))
            finally:
                for p,rpc in zip(procs,rpcs):
                    if p.poll() is None:
                        try: rpc('stop')
                        except (OSError,e.RPCError): p.terminate()
                for p in procs:
                    try: p.wait(timeout=20)
                    except subprocess.TimeoutExpired: p.kill(); p.wait()
