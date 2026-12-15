import copy
import json
from pathlib import Path
import queue
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import ecai_btc as e
import ecai_btc_node as n
from test_ecai_btc import FakeCore, chain
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

DEFAULT=Path(__file__).resolve().parents[1]/'packaging'/'config.default.json'

def cfg():
    c=json.loads(DEFAULT.read_text()); c.update(enabled=True,interface='eth0',realm='ab'*16,round_blocks=3,timeout_seconds=1); return c

def info(mac): return dict(interface='eth0',mac=mac,admin_up=True,carrier=True,mtu=1500)

class Core(FakeCore):
    def __call__(self,method,*args):
        result=super().__call__(method,*args)
        if method=='getblockchaininfo': result.update(chain='regtest',headers=result['blocks'],initialblockdownload=False,pruned=False)
        return result

class Link:
    def __init__(self): self.incoming=queue.Queue(); self.other=None; self.closed=False
    def send(self,frame): self.other.incoming.put(frame)
    def recv(self,timeout):
        try:return self.incoming.get(timeout=timeout)
        except queue.Empty:return None
    def close(self): self.closed=True

class TestNode(unittest.TestCase):
    def test_config_defaults_and_bounds(self):
        self.assertFalse(n.validate(json.loads(DEFAULT.read_text()))['enabled'])
        for k,v in [('interface','../x'),('interface','lo'),('window',33),('rpc_port',0),('round_blocks',145),('realm','00'*16),('peers',[{}]*9)]:
            c=cfg();c[k]=v
            with self.subTest(k=k),self.assertRaises(ValueError):n.validate(c)
    def test_identity_persistence_and_private_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/'seed'; a=n.load_identity(p); b=n.load_identity(p)
            self.assertEqual(e.pub_bytes(a),e.pub_bytes(b)); self.assertEqual(p.stat().st_mode&0o777,0o600)
            p.chmod(0o644)
            with self.assertRaises(ValueError):n.load_identity(p)
    def test_register_idempotent_and_validates_realm_network(self):
        key=Ed25519PrivateKey.generate(); c=cfg(); peer=n.card(c,key,'02:00:00:00:00:02')
        a=n.register(c,peer); self.assertEqual(n.register(a,peer),a); self.assertEqual(c['peers'],[])
        for k,v in [('node_id','00'*32),('realm','cd'*16),('network','main'),('mac','ff:ff:ff:ff:ff:ff')]:
            p=dict(peer,**{k:v})
            with self.subTest(k=k),self.assertRaises(ValueError):n.register(c,p)
    def test_duplicate_mac_and_key(self):
        a=cfg(); p=n.card(a,Ed25519PrivateKey.generate(),'02:00:00:00:00:02'); a=n.register(a,p)
        for other in (n.card(a,Ed25519PrivateKey.generate(),p['mac']),dict(p,mac='02:00:00:00:00:03')):
            with self.assertRaises(ValueError):n.register(a,other)
    def test_atomic_status_no_secrets(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/'status'; c=cfg(); k=Ed25519PrivateKey.generate(); payload=n.waiting(c,k,'disabled')
            n.write_status(payload,p); self.assertEqual(n.read_json(p),payload);self.assertEqual(p.stat().st_mode&0o777,0o644)
            self.assertNotIn('seed',p.read_text());self.assertNotIn('rpc.auth',p.read_text())
    def test_prepare_only_selected_interface(self):
        with patch.object(n,'interface_info',return_value={'admin_up':False}),patch.object(n.subprocess,'run') as run:
            n.prepare_link(cfg()); self.assertEqual(run.call_args.args[0][1:],['link','set','dev','eth0','up'])
            run.reset_mock(); c=cfg(); c['bring_up']=False; n.prepare_link(c);run.assert_not_called()
    def test_core_wrong_network(self):
        with self.assertRaises(ValueError): n.core_snapshot(Core(chain(1)),'main')
    def pair(self):
        a,b=cfg(),cfg(); ka,kb=Ed25519PrivateKey.generate(),Ed25519PrivateKey.generate()
        ma,mb='02:00:00:00:00:01','02:00:00:00:00:02'; a=n.register(a,n.card(b,kb,mb));b=n.register(b,n.card(a,ka,ma))
        la,lb=Link(),Link();la.other=lb;lb.other=la; blocks=chain(5)
        ca,cb=Core(blocks),Core(blocks[:1]); A=n.Node(a,ka,info(ma),la,ca);B=n.Node(b,kb,info(mb),lb,cb)
        A.monitor_once();B.monitor_once();return A,B,ca,cb
    def test_duplex_sync_and_signed_status(self):
        A,B,ca,cb=self.pair(); stop=threading.Event()
        def loop(node):
            while not stop.is_set():
                node.route(node.link.recv(.001));node.serve_one(.001)
        threads=[threading.Thread(target=loop,args=(x,),daemon=True) for x in (A,B)]
        for t in threads:t.start()
        try:
            # Both peers can issue requests while serving each other on one link.
            workers=[threading.Thread(target=x.sync_one,args=(next(iter(x.peers)),)) for x in (A,B)]
            for t in workers:t.start()
            for t in workers:t.join(10);self.assertFalse(t.is_alive())
            self.assertEqual(len(cb.active),4);B.sync_one(next(iter(B.peers)));B.monitor_once()
            self.assertEqual(ca.active,cb.active)
            snap=B.snapshot(); self.assertEqual(snap['bitcoin']['height'],4);self.assertEqual(snap['metrics']['submitted_blocks'],4)
            self.assertGreater(snap['metrics']['received_block_bytes'],0);self.assertGreater(snap['peers'][0]['last_seen'],0)
            self.assertGreater(A.snapshot()['metrics']['served_replies'],0)
        finally:
            stop.set()
            for t in threads:t.join(2)
    def test_unregistered_frames_and_forgery(self):
        A,B,_,_=self.pair(); peer=next(iter(A.peers.values()));codec=next(iter(B.peers.values()))[2].codec
        good=codec.encode(e.STATUS,b'x'*16,b'');bad=bytearray(good);bad[-1]^=1
        A.route(bytes(bad));A.serve_one(.01);self.assertEqual(A.snapshot()['metrics']['served_replies'],0)
        unknown=bytearray(good);unknown[6:12]=b'\x02\x00\x00\x00\x00\x09';A.route(bytes(unknown));self.assertTrue(A.incoming.empty())
        A.route(good);A.serve_one(.01);self.assertEqual(A.snapshot()['metrics']['served_replies'],1)
    def test_queue_bound(self):
        A,B,_,_=self.pair();codec=next(iter(B.peers.values()))[2].codec;f=codec.encode(e.STATUS,b'x'*16,b'')
        for _ in range(300):A.route(f)
        self.assertEqual(A.incoming.qsize(),256)
    def test_rpc_unavailable_and_link_down(self):
        A,_,_,_=self.pair();A.rpc=lambda *_: (_ for _ in ()).throw(OSError('secret message'));A.monitor_once()
        snap=A.snapshot(dict(A.info,carrier=False));self.assertEqual(snap['state'],'link_down');self.assertEqual(snap['bitcoin']['state'],'waiting_rpc');self.assertNotIn('secret',json.dumps(snap))

if __name__=='__main__':unittest.main()
