import collections
import hashlib
import sys
import time
import unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import ecai_btc as e
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def codecs():
    a,b=Ed25519PrivateKey.generate(),Ed25519PrivateKey.generate()
    m1,m2=b'\x02\x00\x00\x00\x00\x01',b'\x02\x00\x00\x00\x00\x02'
    r=b'r'*16
    return e.Codec(m1,m2,r,a,e.pub_bytes(b)), e.Codec(m2,m1,r,b,e.pub_bytes(a))

def make_block(prev,i,body_size=2400,tag=b'a'):
    header=(1).to_bytes(4,'little')+prev[::-1]+hashlib.sha256(tag+str(i).encode()).digest()+b'\x00'*12
    return header+bytes([i%251])*body_size

class FakeCore:
    # Deliberately does not implement Bitcoin consensus; tests bridge orchestration only.
    def __init__(self, blocks, all_blocks=None, activate=True):
        self.active=list(blocks); self.data={e.block_hash(b[:80]):b for b in (all_blocks or blocks)}
        self.headers={h:b[:80] for h,b in self.data.items()}; self.heights={e.block_hash(b[:80]):i for i,b in enumerate(blocks)}
        self.activate=activate; self.submitted=[]; self.reject_block=False
    def __call__(self,method,*args):
        if method=='getblockcount': return len(self.active)-1
        if method=='getblockchaininfo': return {'blocks':len(self.active)-1,'bestblockhash':e.block_hash(self.active[-1][:80]).hex(),'chainwork':format(len(self.active),'064x')}
        if method=='getblockhash': return e.block_hash(self.active[args[0]][:80]).hex()
        if method=='getblock': return self.data[bytes.fromhex(args[0])].hex()
        if method=='getblockheader':
            h=bytes.fromhex(args[0]); return {'height':self.heights[h]} if args[1] else self.headers[h].hex()
        if method=='submitheader':
            b=bytes.fromhex(args[0]); h=e.block_hash(b); prev=e.previous_hash(b)
            if prev not in self.heights: raise e.RPCError('missing parent')
            self.heights[h]=self.heights[prev]+1; self.headers[h]=b; return None
        if method=='submitblock':
            if self.reject_block: return 'bad-txnmrklroot'
            b=bytes.fromhex(args[0]); h=e.block_hash(b[:80]); self.data[h]=b; self.submitted.append(h)
            if self.activate and e.previous_hash(b[:80])==e.block_hash(self.active[-1][:80]): self.active.append(b)
            return None
        raise AssertionError(method)

def chain(n):
    blocks=[]; prev=b'\x00'*32
    for i in range(n):
        b=make_block(prev,i); blocks.append(b); prev=e.block_hash(b[:80])
    return blocks

class MemoryLink:
    def __init__(self,server,drop=None,reverse=False):
        self.server=server; self.drop=drop; self.reverse=reverse; self.queue=collections.deque(); self.dropped=False; self.sent=0
    def send(self,frame):
        self.sent+=1
        op,_,_=self.server.codec.decode(frame)
        response=self.server.process(frame)
        if response is None: return
        if op==self.drop and not self.dropped: self.dropped=True; return
        (self.queue.appendleft if self.reverse else self.queue.append)(response)
    def recv(self,timeout): return self.queue.popleft() if self.queue else None

class TestBridge(unittest.TestCase):
    def setup_bridge(self,provider,**kw):
        c,s=codecs(); server=e.Server(s,None,provider); link=MemoryLink(server,**kw); return e.Client(c,link,timeout=.01),link
    def test_signed_frames(self):
        c,s=codecs(); frame=c.encode(e.STATUS,b'x'*16,b'')
        self.assertEqual(s.decode(frame),(e.STATUS,b'x'*16,b''))
        for i in (0,6,14,18,len(frame)-1):
            bad=bytearray(frame); bad[i]^=1
            with self.assertRaises(e.ProtocolError): s.decode(bytes(bad))
        with self.assertRaises(e.ProtocolError): s.decode(frame+b'\x00')
        with self.assertRaises(e.ProtocolError): c.encode(e.STATUS,b'x'*16,b'x'*(e.MAX_PAYLOAD+1))
    def test_block_sync_and_loss_and_reordering(self):
        blocks=chain(5); source=FakeCore(blocks); dest=FakeCore(blocks[:1])
        client,link=self.setup_bridge(e.Provider(source),drop=e.CHUNKS,reverse=True)
        result=client.sync(dest,10)
        self.assertEqual(result['state'],'same_tip'); self.assertEqual(result['submitted'],4)
        self.assertEqual(source.active,dest.active); self.assertTrue(link.dropped)
        self.assertEqual(client.sync(dest)['submitted'],0)
    def test_bounded_rounds_and_resume(self):
        blocks=chain(6); dest=FakeCore(blocks[:1]); client,_=self.setup_bridge(e.Provider(FakeCore(blocks)))
        self.assertEqual(client.sync(dest,2)['height'],2)
        self.assertEqual(client.sync(dest,2)['height'],4)
        self.assertEqual(client.sync(dest,2)['height'],5)
    def test_side_branch_cursor(self):
        blocks=chain(6); dest=FakeCore(blocks[:1],activate=False); client,_=self.setup_bridge(e.Provider(FakeCore(blocks)))
        self.assertEqual(client.sync(dest,2)['submitted'],2)
        self.assertEqual(client.sync(dest,2)['submitted'],2)
        self.assertEqual(client.sync(dest,2)['submitted'],1)
        self.assertEqual(len(set(dest.submitted)),5)
    def test_wrong_network(self):
        blocks=chain(2); other=[make_block(b'\x00'*32,0,tag=b'b')]
        dest=FakeCore(other); client,_=self.setup_bridge(e.Provider(FakeCore(blocks)))
        with self.assertRaisesRegex(e.ProtocolError,'different Bitcoin network'): client.sync(dest)
    def test_bad_chunk(self):
        class Evil(e.Provider):
            def handle(self,op,p):
                data=super().handle(op,p)
                return bytes([data[0]^1])+data[1:] if op==e.CHUNKS else data
        blocks=chain(2); dest=FakeCore(blocks[:1]); client,_=self.setup_bridge(Evil(FakeCore(blocks)))
        with self.assertRaisesRegex(e.ProtocolError,'chunk integrity'): client.sync(dest)
        self.assertEqual(dest.submitted,[])
    def test_core_rejection(self):
        blocks=chain(2); dest=FakeCore(blocks[:1]); dest.reject_block=True
        client,_=self.setup_bridge(e.Provider(FakeCore(blocks)))
        with self.assertRaisesRegex(e.ProtocolError,'Core rejected'): client.sync(dest)
    def test_manifest_bounds(self):
        class Evil(e.Provider):
            def handle(self,op,p):
                if op==e.MANIFEST: return e.MANIFEST_FMT.pack(p,e.MAX_BLOCK+1,b'\x00'*32)
                return super().handle(op,p)
        blocks=chain(2); dest=FakeCore(blocks[:1]); client,_=self.setup_bridge(Evil(FakeCore(blocks)))
        with self.assertRaisesRegex(e.ProtocolError,'manifest bounds'): client.sync(dest)
    def test_known_bitcoin_genesis_hash(self):
        raw=bytes.fromhex('01000000'+'00'*32+'3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a'+'29ab5f49ffff001d1dac2b7c')
        self.assertEqual(e.block_hash(raw).hex(),'000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f')
    def test_cross_page_manifest(self):
        blocks=chain(1); blocks.append(make_block(e.block_hash(blocks[0][:80]),1,e.CHUNK*34+11))
        dest=FakeCore(blocks[:1]); client,_=self.setup_bridge(e.Provider(FakeCore(blocks)))
        self.assertEqual(client.sync(dest)['state'],'same_tip')
        self.assertEqual(dest.active,blocks)
    def test_server_replay_id_conflict(self):
        c,s=codecs(); server=e.Server(s,None,e.Provider(FakeCore(chain(2)))); rid=b'c'*16
        req=c.encode(e.STATUS,rid,b''); response=server.process(req)
        self.assertEqual(response,server.process(req))
        self.assertIsNone(server.process(c.encode(e.LOCATOR,rid,b'a'*36)))
    def test_timeout(self):
        c,_=codecs()
        class Blackhole:
            def send(self,f): pass
            def recv(self,t): return None
        with self.assertRaisesRegex(e.ProtocolError,'timed out'): e.Client(c,Blackhole(),.01).request(e.STATUS)

if __name__=='__main__': unittest.main()
