#!/usr/bin/env python3
"""Boot-managed ECAI Bitcoin companion: pinned registration, duplex L2, local status."""
import argparse
import copy
import grp
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path
import queue
import re
import secrets
import select
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time

import ecai_btc as e
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PrivateFormat, NoEncryption

CONFIG = Path('/etc/ecai-bitcoin-l2/node.json')
AUTH = Path('/etc/ecai-bitcoin-l2/rpc.auth')
SEED = Path('/var/lib/ecai-bitcoin-l2/identity.seed')
STATUS = Path('/run/ecai-bitcoin-l2/status.json')
DEFAULT = Path('/usr/share/ecai-bitcoin-l2/config.default.json')
MAX_PEERS = 8
NETWORKS = {'main':8332, 'test':18332, 'testnet4':48332, 'signet':38332, 'regtest':18443}
METHODS = ('getblockchaininfo','getblockcount','getblockhash','getblockheader','getblock','submitheader','submitblock')
SERVICE = 'ecai-bitcoin-l2.service'


def atomic(path, data, mode, gid=None):
    path=Path(path)
    fd, tmp = tempfile.mkstemp(prefix='.new-',dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as f:
            os.fchmod(f.fileno(),mode)
            if gid is not None: os.fchown(f.fileno(),0,gid)
            f.write(data); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)


def read_json(path, limit=65536):
    with Path(path).open('rb') as f: raw=f.read(limit+1)
    if len(raw)>limit: raise ValueError('configuration too large')
    result=json.loads(raw)
    if not isinstance(result,dict): raise ValueError('expected JSON object')
    return result


def hex_string(s,n):
    if not isinstance(s,str) or not re.fullmatch('[0-9a-fA-F]{%d}'%(2*n),s): raise ValueError('invalid hex value')
    return s.lower()


def mac_string(s):
    if not isinstance(s,str) or not re.fullmatch('(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}',s): raise ValueError('invalid MAC address')
    raw=bytes.fromhex(s.replace(':',''))
    if raw[0]&1 or raw==b'\0'*6: raise ValueError('unicast MAC required')
    return s.lower()


def integer(v,lo,hi):
    if type(v) is not int or not lo<=v<=hi: raise ValueError('integer out of range')
    return v


def identity_id(pub): return e.node_id(bytes.fromhex(pub)).hex()


def validate(cfg):
    keys={'schema','enabled','interface','bring_up','realm','network','rpc_port','poll_seconds','round_blocks','window','timeout_seconds','peers'}
    if set(cfg)!=keys or cfg['schema']!=1: raise ValueError('unsupported configuration schema')
    for k in ('enabled','bring_up'):
        if type(cfg[k]) is not bool: raise ValueError('expected boolean')
    iface=cfg['interface']
    if not isinstance(iface,str) or (iface and (not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}',iface) or iface=='lo')): raise ValueError('invalid Ethernet interface')
    if cfg['enabled'] and not iface: raise ValueError('select an interface first')
    realm=hex_string(cfg['realm'],16)
    if cfg['enabled'] and realm=='0'*32: raise ValueError('configure a nonzero shared realm')
    if cfg['network'] not in NETWORKS: raise ValueError('invalid Bitcoin network')
    integer(cfg['rpc_port'],1,65535); integer(cfg['poll_seconds'],2,120)
    integer(cfg['round_blocks'],1,144); integer(cfg['window'],1,32); integer(cfg['timeout_seconds'],1,15)
    peers=cfg['peers']
    if not isinstance(peers,list) or len(peers)>MAX_PEERS: raise ValueError('peer limit')
    seen_mac=set(); seen_ids=set()
    for p in peers:
        if not isinstance(p,dict) or set(p)!={'mac','public_key','node_id'}: raise ValueError('invalid peer record')
        mac=mac_string(p['mac']); pub=hex_string(p['public_key'],32)
        if p['node_id']!=identity_id(pub) or mac in seen_mac or p['node_id'] in seen_ids: raise ValueError('duplicate or inconsistent peer identity')
        seen_mac.add(mac); seen_ids.add(p['node_id'])
        p['mac'],p['public_key']=mac,pub
    cfg['realm']=realm
    return cfg


def load_config(path=CONFIG): return validate(read_json(path))


def save_config(cfg,path=CONFIG,gid=None):
    validate(cfg)
    atomic(path,(json.dumps(cfg,indent=2)+'\n').encode(),0o640,gid)


def load_identity(path=SEED):
    path=Path(path)
    if not path.exists():
        key=Ed25519PrivateKey.generate()
        seed=key.private_bytes(Encoding.Raw,PrivateFormat.Raw,NoEncryption())
        # The daemon is the only writer. Never replace a previously provisioned identity.
        try:
            with os.fdopen(os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600),'w') as f:
                f.write(seed.hex()+'\n'); f.flush(); os.fsync(f.fileno())
        except FileExistsError: pass
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd,'r') as f:
        st=os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_mode&0o077 or st.st_uid!=os.geteuid(): raise ValueError('unsafe identity permissions')
        seed=hex_string(f.read(128).strip(),32)
    return Ed25519PrivateKey.from_private_bytes(bytes.fromhex(seed))


def card(cfg,key,mac):
    pub=e.pub_bytes(key).hex()
    return {'schema':1,'protocol':'ecai-btc-ethernet-v1','realm':cfg['realm'],'network':cfg['network'],'mac':mac,'public_key':pub,'node_id':identity_id(pub)}


def register(cfg,peer):
    if set(peer)!={'schema','protocol','realm','network','mac','public_key','node_id'} or peer['schema']!=1 or peer['protocol']!='ecai-btc-ethernet-v1': raise ValueError('unsupported registration card')
    if peer['realm']!=cfg['realm'] or peer['network']!=cfg['network']: raise ValueError('registration realm or Bitcoin network differs')
    p={k:peer[k] for k in ('mac','public_key','node_id')}
    candidate=copy.deepcopy(cfg)
    if p in candidate['peers']: return candidate
    candidate['peers'].append(p)
    return validate(candidate)


def interface_info(iface):
    root=Path('/sys/class/net')/iface
    if (root/'type').read_text().strip()!='1': raise ValueError('not an Ethernet link')
    mac=mac_string((root/'address').read_text().strip())
    mtu=int((root/'mtu').read_text()); flags=int((root/'flags').read_text(),16)
    try: carrier=(root/'carrier').read_text().strip()=='1'
    except OSError: carrier=False
    return {'interface':iface,'mac':mac,'mtu':mtu,'admin_up':bool(flags&1),'carrier':carrier}


def prepare_link(cfg):
    if not cfg['enabled'] or not cfg['bring_up']: return
    try: info=interface_info(cfg['interface'])
    except FileNotFoundError: return # restart will retry after device appears
    if not info['admin_up']:
        subprocess.run(['/usr/sbin/ip' if Path('/usr/sbin/ip').exists() else '/usr/bin/ip','link','set','dev',cfg['interface'],'up'],check=True,timeout=10)


class PacketLink:
    """Only the dispatcher receives; send is serialized across the two workers."""
    def __init__(self,iface):
        self.sock=socket.socket(socket.AF_PACKET,socket.SOCK_RAW,socket.htons(e.ETHERTYPE))
        try:
            self.sock.bind((iface,e.ETHERTYPE)); self.sock.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,2**20)
            self.sock.setblocking(False)
        except BaseException:
            self.sock.close(); raise
        self.lock=threading.Lock()
    def send(self,frame):
        with self.lock:
            try:
                if self.sock.send(frame)!=len(frame): raise OSError('short frame write')
            except BlockingIOError: pass # loss is handled by bounded retransmission
    def recv(self,timeout):
        if not select.select([self.sock],[],[],timeout)[0]: return None
        try: return self.sock.recv(2048)
        except BlockingIOError: return None
    def close(self): self.sock.close()


class ReplyLink:
    def __init__(self,link): self.link=link; self.replies=queue.Queue(128)
    def send(self,frame): self.link.send(frame)
    def recv(self,timeout):
        try: return self.replies.get(timeout=max(.001,timeout))
        except queue.Empty: return None


def put_bounded(q,item):
    try: q.put_nowait(item); return True
    except queue.Full: return False


def core_snapshot(rpc,network):
    info=rpc('getblockchaininfo')
    if info['chain']!=network: raise ValueError('configured Bitcoin network mismatch')
    return {'state':'ready','network':network,'height':integer(info['blocks'],0,2**31-1),
            'headers':integer(info['headers'],0,2**31-1),'tip':hex_string(info['bestblockhash'],32),
            'ibd':bool(info['initialblockdownload']),'pruned':bool(info['pruned']),
            'checked_at':int(time.time())}


class Node:
    def __init__(self,cfg,key,info,link,rpc):
        self.cfg,self.link,self.rpc=cfg,link,rpc
        self.info=info; self.card=card(cfg,key,info['mac']); self.lock=threading.Lock()
        self.stop=threading.Event(); self.incoming=queue.Queue(256); self.peers={}; self.provider=e.Provider(rpc)
        self.core={'state':'waiting_rpc'}; self.received=0; self.received_bytes=0; self.served=0
        local_mac=bytes.fromhex(info['mac'].replace(':',''))
        for p in cfg['peers']:
            mac=bytes.fromhex(p['mac'].replace(':',''))
            if mac==local_mac or p['node_id']==self.card['node_id']: raise ValueError('self registration')
            codec=e.Codec(local_mac,mac,bytes.fromhex(cfg['realm']),key,bytes.fromhex(p['public_key']))
            rl=ReplyLink(link)
            record=dict(p,state='registered',last_seen=0,last_inbound=0,submitted=0)
            client=e.Client(codec,rl,timeout=cfg['timeout_seconds'],window=cfg['window'],
                            on_status=lambda h,t,w,m=mac:self.peer_status(m,h,t,w),
                            on_block=lambda h,b,n,m=mac:self.block(m,h,n))
            self.peers[mac]=(record,rl,e.Server(codec,link,self.provider),client)
    def peer_status(self,mac,h,t,w):
        with self.lock:
            self.peers[mac][0].update(last_seen=int(time.time()),remote_height=h,remote_tip=t.hex(),remote_chainwork=w.hex(),state='transferring')
    def block(self,mac,h,n):
        with self.lock:
            r=self.peers[mac][0]; r.update(submitted=r['submitted']+1,last_submitted_height=h)
            self.received+=1; self.received_bytes+=n
    def route(self,frame):
        # Unauthenticated bytes are routing hints only. Both consumers verify signatures.
        if frame is None or not e.ETH.size+e.HDR.size+64<=len(frame)<=1514: return
        dest,source,etype=e.ETH.unpack_from(frame)
        peer=self.peers.get(source)
        if not peer or etype!=e.ETHERTYPE or dest!=peer[2].codec.mac: return
        op=frame[e.ETH.size+5]
        if op in range(1,7): put_bounded(self.incoming,(source,frame))
        elif op==e.ERROR or op in range(0x81,0x87): put_bounded(peer[1].replies,frame)
    def core_ready(self):
        with self.lock: return self.core.get('state')=='ready' and time.time()-self.core.get('checked_at',0)<30
    def serve_one(self,timeout=.25):
        try: mac,frame=self.incoming.get(timeout=timeout)
        except queue.Empty: return
        if not self.core_ready(): return
        record,_,server,_=self.peers[mac]
        answer=server.process(frame)
        if answer is not None:
            self.link.send(answer)
            with self.lock:
                record['last_inbound']=int(time.time()); self.served+=1
    def monitor_once(self):
        try: result=core_snapshot(self.rpc,self.cfg['network'])
        except ValueError: result={'state':'network_or_rpc_data_mismatch'}
        except (OSError,e.RPCError,KeyError,TypeError): result={'state':'waiting_rpc'}
        with self.lock: self.core=result
    def sync_one(self,mac):
        if not self.core_ready(): return
        record,rl,_,client=self.peers[mac]
        # Old replies cannot authenticate a new random request id, but drain them.
        while True:
            try: rl.replies.get_nowait()
            except queue.Empty: break
        try:
            result=client.sync(self.rpc,self.cfg['round_blocks'])
            with self.lock:
                record.update(state=result['state'],last_round=int(time.time()))
                record.pop('error',None)
        except (OSError,e.RPCError,e.ProtocolError,ValueError,KeyError,TypeError) as exc:
            # Never publish exception text (RPC data and paths can be sensitive).
            code='rpc_or_link_unavailable' if isinstance(exc,(OSError,e.RPCError)) else 'peer_or_validation_error'
            if isinstance(exc,e.ProtocolError) and str(exc)=='different Bitcoin network': code='bitcoin_network_mismatch'
            if isinstance(exc,e.ProtocolError) and 'timed out' in str(exc): code='peer_timeout'
            with self.lock: record.update(state='retrying',error=code,last_round=int(time.time()))
    def serve_loop(self):
        while not self.stop.is_set(): self.serve_one()
    def monitor_loop(self):
        while not self.stop.is_set():
            self.monitor_once(); self.stop.wait(5)
    def sync_loop(self):
        while not self.stop.is_set():
            for mac in self.peers:
                if self.stop.is_set(): break
                self.sync_one(mac)
            self.stop.wait(self.cfg['poll_seconds'])
    def snapshot(self,info=None):
        with self.lock:
            core=copy.deepcopy(self.core); peers=copy.deepcopy([v[0] for v in self.peers.values()])
            metrics={'submitted_blocks':self.received,'received_block_bytes':self.received_bytes,'served_replies':self.served}
        if core.get('state')=='ready' and time.time()-core['checked_at']>=30: core['state']='rpc_status_stale'
        info=info or self.info
        state='link_down' if not info['carrier'] else ('waiting_peers' if not peers else 'running')
        return {'schema':1,'updated_at':int(time.time()),'state':state,'transport':'ecai-btc-ethernet-v1','ethertype':'0x88B6',
                'registration':self.card,'link':info,'bitcoin':core,'peers':peers,'metrics':metrics}
    def run(self,stop,read_link,write_status):
        threads=[threading.Thread(target=f,daemon=True) for f in (self.serve_loop,self.monitor_loop,self.sync_loop)]
        for t in threads: t.start()
        try:
            next_status=0
            while not stop.is_set():
                if not all(t.is_alive() for t in threads): raise OSError('worker stopped')
                self.route(self.link.recv(.25))
                if time.monotonic()>=next_status:
                    info=read_link()
                    if not info['admin_up'] or info['mac']!=self.info['mac'] or info['mtu']<1500: raise OSError('interface changed')
                    write_status(self.snapshot(info)); next_status=time.monotonic()+2
        finally:
            self.stop.set(); self.link.close()


def write_status(payload,path=STATUS):
    atomic(path,(json.dumps(payload,separators=(',',':'))+'\n').encode(),0o644)


def waiting(cfg,key,state,link=None):
    return {'schema':1,'updated_at':int(time.time()),'state':state,'transport':'ecai-btc-ethernet-v1','ethertype':'0x88B6',
            'registration':card(cfg,key,(link or {}).get('mac','')),'link':link or {'interface':cfg['interface']},
            'bitcoin':{'state':'not_checked'},'peers':[dict(p,state='registered') for p in cfg['peers']], 'metrics':{}}


def daemon():
    stop=threading.Event()
    for sig in (signal.SIGTERM,signal.SIGINT): signal.signal(sig,lambda *_:stop.set())
    cfg=load_config(); key=load_identity()
    if not cfg['enabled']:
        while not stop.is_set():
            write_status(waiting(cfg,key,'disabled')); stop.wait(2)
        return 0
    info=None; link=None
    try:
        info=interface_info(cfg['interface'])
        if not info['admin_up'] or info['mtu']<1500: raise ValueError('interface down or MTU too small')
        link=PacketLink(cfg['interface'])
        node=Node(cfg,key,info,link,e.CoreRPC(cfg['rpc_port'],AUTH))
        node.run(stop,lambda:interface_info(cfg['interface']),write_status)
        return 0
    except (OSError,ValueError,e.ProtocolError) as exc:
        if link: link.close()
        print('Bitcoin L2 link unavailable:',type(exc).__name__,file=sys.stderr,flush=True)
        write_status(waiting(cfg,key,'waiting_interface',info))
        stop.wait(5); return 0 if stop.is_set() else 1


def root_required():
    if os.geteuid()!=0: raise ValueError('run this configuration command as root')
    return grp.getgrnam('ecai-btc').gr_gid


def restart(): subprocess.run(['systemctl','restart',SERVICE],check=True,timeout=30)


def rpc_auth(gid):
    if not AUTH.exists(): atomic(AUTH,('ecai_l2:'+secrets.token_urlsafe(32)+'\n').encode(),0o640,gid)
    user,password=AUTH.read_text().strip().split(':',1)
    if user!='ecai_l2' or not re.fullmatch('[A-Za-z0-9_-]{30,128}',password): raise ValueError('unexpected credential format')
    salt=secrets.token_hex(16); digest=hmac.new(salt.encode(),password.encode(),hashlib.sha256).hexdigest()
    print(f'rpcauth={user}:{salt}${digest}')
    print(f'rpcwhitelist={user}:'+','.join(METHODS))
    print('# Review rpcwhitelistdefault against existing users; see README.')


def main():
    p=argparse.ArgumentParser(description=__doc__); sub=p.add_subparsers(dest='cmd',required=True)
    for name in ('daemon','prepare-link','init-config','status','identity','rpc-auth','disable'):
        sub.add_parser(name)
    conf=sub.add_parser('configure'); conf.add_argument('--interface',required=True); conf.add_argument('--realm',required=True); conf.add_argument('--network',choices=NETWORKS,required=True); conf.add_argument('--rpc-port',type=int); conf.add_argument('--no-bring-up',action='store_true'); conf.add_argument('--round-blocks',type=int,default=8)
    add=sub.add_parser('register-peer'); add.add_argument('card',type=Path)
    rem=sub.add_parser('remove-peer'); rem.add_argument('node_id')
    args=p.parse_args()
    if args.cmd=='daemon': return daemon()
    if args.cmd=='prepare-link': prepare_link(load_config()); return 0
    if args.cmd in ('status','identity'):
        s=read_json(STATUS)
        if time.time()-s['updated_at']>15 or s['updated_at']>time.time()+5: raise ValueError('daemon status is stale')
        result=s['registration'] if args.cmd=='identity' else s
        if args.cmd=='identity' and not result['mac']: raise ValueError('configure an active interface before exporting a card')
        print(json.dumps(result,indent=2)); return 0
    gid=root_required()
    # All root configuration mutations serialize on a separate lock inode.
    with (CONFIG.parent/'config.lock').open('a') as lock:
        fcntl.flock(lock.fileno(),fcntl.LOCK_EX)
        return configure_command(args,gid)


def configure_command(args,gid):
    if args.cmd=='init-config':
        if not CONFIG.exists(): save_config(read_json(DEFAULT),gid=gid)
        return 0
    if args.cmd=='rpc-auth': rpc_auth(gid); return 0
    cfg=load_config()
    if args.cmd=='configure':
        if cfg['peers'] and (cfg['realm']!=args.realm.lower() or cfg['network']!=args.network or cfg['interface']!=args.interface): raise ValueError('remove existing peer registrations before changing interface/realm/network')
        cfg.update(interface=args.interface,realm=args.realm,network=args.network,rpc_port=args.rpc_port or NETWORKS[args.network],bring_up=not args.no_bring_up,enabled=True,round_blocks=args.round_blocks)
    elif args.cmd=='register-peer':
        if not cfg['enabled']: raise ValueError('configure node first')
        peer=read_json(args.card,4096)
        snapshot=read_json(STATUS)
        if not 0 <= time.time()-snapshot['updated_at'] <= 15: raise ValueError('daemon status is stale')
        local=snapshot['registration']
        if not local.get('mac') or local.get('realm')!=cfg['realm'] or local.get('network')!=cfg['network']: raise ValueError('wait for the configured interface and identity')
        if peer.get('node_id')==local['node_id'] or peer.get('mac')==local['mac']: raise ValueError('self registration')
        cfg=register(cfg,peer)
    elif args.cmd=='remove-peer': cfg['peers']=[p for p in cfg['peers'] if p['node_id']!=hex_string(args.node_id,32)]
    elif args.cmd=='disable': cfg['enabled']=False
    save_config(cfg,gid=gid); restart(); print('Configuration saved; service restarted.'); return 0


if __name__=='__main__':
    try: sys.exit(main())
    except (OSError,ValueError,KeyError,TypeError,e.ProtocolError,subprocess.SubprocessError) as exc:
        print('ecai-bitcoin-l2:',str(exc) if isinstance(exc,ValueError) else type(exc).__name__,file=sys.stderr); sys.exit(1)
