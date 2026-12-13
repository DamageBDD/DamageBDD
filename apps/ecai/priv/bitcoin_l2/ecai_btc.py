#!/usr/bin/env python3
"""Experimental ECAI-style Bitcoin sync over raw Ethernet. No remote RPC."""
import argparse
import base64
import collections
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import struct
import time

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

ETHERTYPE = 0x88B6  # experimental companion; not the existing 0x88B5 protocol
MAGIC = b'EBTC'
DOMAIN = b'ECAI-L2-BTC-FRAME-v1\x00'
CID_DOMAIN = b'ECAI-L2-CONTENT-v1\x00'
NODE_DOMAIN = b'ECAI-L2-NODE-v1\x00'
HDR = struct.Struct('!4sBB16s16sH')  # magic, version, op, realm, id, length
ETH = struct.Struct('!6s6sH')
MAX_PAYLOAD = 1500 - HDR.size - 64
CHUNK = 1152
MAX_BLOCK = 4_000_000
PAGE_IDS = 32
STATUS, LOCATOR, HEADERS, MANIFEST, PAGE, CHUNKS = range(1, 7)
REPLY, ERROR = 0x80, 0xff
U32 = struct.Struct('!I')
STATUS_FMT = struct.Struct('!I32s32s32s')
MANIFEST_FMT = struct.Struct('!32sI32s')

class ProtocolError(Exception): pass
class RPCError(Exception): pass


def require(condition, message):
    if not condition:
        raise ProtocolError(message)


def cid(b): return hashlib.sha256(CID_DOMAIN + b).digest()
def node_id(pub): return hashlib.sha256(NODE_DOMAIN + pub).digest()
def block_hash(header):
    require(len(header) == 80, 'header length')
    return hashlib.sha256(hashlib.sha256(header).digest()).digest()[::-1]
def previous_hash(header): return header[4:36][::-1]
def count_chunks(n): return (n + CHUNK - 1) // CHUNK

def pub_bytes(key): return key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)

def fixed_hex(value, size):
    data = bytes.fromhex(value)
    if len(data) != size:
        raise ValueError(f'expected {size} bytes')
    return data


class Codec:
    def __init__(self, mac, peer_mac, realm, key, peer_public):
        require(len(mac) == len(peer_mac) == 6 and mac != peer_mac, 'MAC configuration')
        require(len(realm) == 16 and len(peer_public) == 32, 'realm/key configuration')
        require(not (mac[0] & 1 or peer_mac[0] & 1), 'unicast only')
        self.mac, self.peer_mac, self.realm, self.key = mac, peer_mac, realm, key
        self.peer_key = Ed25519PublicKey.from_public_bytes(peer_public)

    def encode(self, op, request_id, payload):
        require(len(request_id) == 16 and len(payload) <= MAX_PAYLOAD, 'frame size')
        eth = ETH.pack(self.peer_mac, self.mac, ETHERTYPE)
        body = HDR.pack(MAGIC, 1, op, self.realm, request_id, len(payload)) + payload
        return eth + body + self.key.sign(DOMAIN + eth + body)

    def decode(self, frame):
        require(ETH.size + HDR.size + 64 <= len(frame) <= ETH.size + 1500, 'frame length')
        dest, source, etype = ETH.unpack_from(frame)
        require((dest, source, etype) == (self.mac, self.peer_mac, ETHERTYPE), 'peer or ethertype')
        magic, version, op, realm, request_id, size = HDR.unpack_from(frame, ETH.size)
        require((magic, version, realm) == (MAGIC, 1, self.realm), 'realm or version')
        require(size <= MAX_PAYLOAD and len(frame) == ETH.size + HDR.size + size + 64, 'payload length')
        try:
            self.peer_key.verify(frame[-64:], DOMAIN + frame[:-64])
        except InvalidSignature as exc:
            raise ProtocolError('signature') from exc
        return op, request_id, frame[ETH.size+HDR.size:-64]


class RawLink:
    def __init__(self, interface):
        self.sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ETHERTYPE))
        self.sock.bind((interface, ETHERTYPE))
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2**20)
    def send(self, frame):
        if self.sock.send(frame) != len(frame):
            raise OSError('short frame write')
    def recv(self, timeout):
        self.sock.settimeout(max(0.001, timeout))
        try: return self.sock.recv(2048)
        except socket.timeout: return None
    def close(self): self.sock.close()


class CoreRPC:
    # Fixed loopback destination, no proxy, redirects, remote method forwarding or wallet RPC.
    def __init__(self, port, cookie):
        self.port, self.cookie = int(port), Path(cookie).expanduser()
    def __call__(self, method, *params):
        auth = base64.b64encode(self.cookie.read_bytes().strip()).decode('ascii')
        conn = http.client.HTTPConnection('127.0.0.1', self.port, timeout=60)
        try:
            body = json.dumps({'jsonrpc':'1.0','id':'ecai-btc','method':method,'params':params})
            conn.request('POST','/',body,{'Content-Type':'application/json','Authorization':'Basic '+auth})
            resp = conn.getresponse()
            data = resp.read(10_000_001)
            if len(data) > 10_000_000:
                raise RPCError('RPC result exceeds limit')
            try: result = json.loads(data)
            except (ValueError, UnicodeError) as exc: raise RPCError('invalid RPC response') from exc
            if not isinstance(result, dict) or result.get('error') is not None or resp.status != 200:
                raise RPCError(f'{method}: {result.get("error") if isinstance(result,dict) else resp.status}')
            return result['result']
        finally:
            conn.close()


def core_hash(rpc, height): return fixed_hex(rpc('getblockhash', height), 32)

def core_status(rpc):
    info = rpc('getblockchaininfo')
    return info['blocks'], fixed_hex(info['bestblockhash'], 32), core_hash(rpc, 0), int(info['chainwork'],16).to_bytes(32,'big')


def pack_locator(rpc, height):
    heights = []
    step = 1
    while True:
        heights.append(height)
        if height == 0 or len(heights) == 35: break
        if len(heights) >= 10: step *= 2
        height = max(0, height-step)
    if heights[-1] != 0: heights.append(0)
    return b''.join(U32.pack(h) + core_hash(rpc,h) for h in heights)


class Provider:
    def __init__(self, rpc):
        self.rpc = rpc
        self.cache = None  # only one bounded raw block, chunk IDs, and hash
    def block(self, h):
        if self.cache is None or self.cache[0] != h:
            raw = bytes.fromhex(self.rpc('getblock', h.hex(), 0))
            require(81 <= len(raw) <= MAX_BLOCK, 'block length')
            require(block_hash(raw[:80]) == h, 'block hash from RPC')
            self.cache = h, raw, [cid(raw[i:i+CHUNK]) for i in range(0,len(raw),CHUNK)], cid(raw)
        return self.cache
    def handle(self, op, p):
        if op == STATUS:
            require(not p,'status request')
            return STATUS_FMT.pack(*core_status(self.rpc))
        if op == LOCATOR:
            require(36 <= len(p) <= 36*36 and len(p)%36 == 0,'locator length')
            tip = self.rpc('getblockcount')
            for i in range(0,len(p),36):
                h = U32.unpack_from(p,i)[0]
                bh = p[i+4:i+36]
                if h <= tip and core_hash(self.rpc,h) == bh:
                    return p[i:i+36]
            raise ProtocolError('no common block')
        if op == HEADERS:
            require(len(p)==37,'headers request')
            start, n = U32.unpack_from(p)[0], p[36]
            anchor = p[4:36]
            require(start > 0 and 1 <= n <= 16,'header range')
            require(core_hash(self.rpc,start-1)==anchor,'chain changed')
            require(start+n-1 <= self.rpc('getblockcount'),'range beyond tip')
            headers=[]
            for h in range(start,start+n):
                bh = core_hash(self.rpc,h)
                raw = fixed_hex(self.rpc('getblockheader',bh.hex(),False),80)
                require(block_hash(raw)==bh and previous_hash(raw)==anchor,'chain changed')
                headers.append(raw); anchor=bh
            return b''.join(headers)
        if op == MANIFEST:
            require(len(p)==32,'manifest request')
            h,raw,_,root=self.block(p)
            return MANIFEST_FMT.pack(h,len(raw),root)
        if op in (PAGE, CHUNKS):
            require(len(p)==36 if op==PAGE else len(p)==68,'object request')
            h,raw,ids,_=self.block(p[:32]); i=U32.unpack_from(p,32)[0]
            if op==PAGE:
                require(i < len(ids) and i%PAGE_IDS==0,'page index')
                return b''.join(ids[i:i+PAGE_IDS])
            require(i < len(ids) and p[36:]==ids[i],'chunk identity')
            return raw[i*CHUNK:(i+1)*CHUNK]
        raise ProtocolError('unsupported operation')


class Server:
    def __init__(self, codec, link, provider):
        self.codec,self.link,self.provider=codec,link,provider
        self.tokens=128.; self.last=time.monotonic()
        self.cache=collections.OrderedDict()  # bounded replay/retry response cache
    def process(self, frame):
        try: op,rid,p=self.codec.decode(frame)
        except ProtocolError: return None
        if not 1<=op<=6: return None
        now=time.monotonic(); self.tokens=min(128.,self.tokens+(now-self.last)*1000); self.last=now
        if self.tokens<1: return None
        self.tokens-=1
        fingerprint=hashlib.sha256(bytes([op])+p).digest()
        if rid in self.cache:
            old,answer=self.cache[rid]
            return answer if old==fingerprint else None
        try: answer=self.codec.encode(op|REPLY,rid,self.provider.handle(op,p))
        except (ProtocolError,RPCError,OSError,ValueError,KeyError):
            answer=self.codec.encode(ERROR,rid,b'provider unavailable or request invalid')
        self.cache[rid]=(fingerprint,answer)
        if len(self.cache)>256: self.cache.popitem(last=False)
        return answer
    def run(self):
        while True:
            frame=self.link.recv(1.)
            if frame is None: continue
            result=self.process(frame)
            if result is not None: self.link.send(result)


class Client:
    def __init__(self, codec, link, timeout=5., retries=4, window=16, on_status=None, on_block=None):
        require(1<=window<=32 and 0<timeout<=60 and 1<=retries<=8,'client limits')
        self.codec,self.link,self.timeout,self.retries,self.window=codec,link,timeout,retries,window
        self.on_status,self.on_block=on_status,on_block
        self.cursor=None  # last accepted candidate, not a claim of active-chain validation
    def requests(self, op, payloads):
        require(1<=len(payloads)<=self.window,'window length')
        pending={}; out=[None]*len(payloads)
        for i,p in enumerate(payloads):
            rid=secrets.token_bytes(16)
            while rid in pending: rid=secrets.token_bytes(16)
            pending[rid]=(i,self.codec.encode(op,rid,p))
        for attempt in range(self.retries):
            for _,frame in pending.values(): self.link.send(frame)
            deadline=time.monotonic()+min(self.timeout*(2**attempt),60.)
            while pending:
                remaining=deadline-time.monotonic()
                if remaining<=0: break
                frame=self.link.recv(remaining)
                if frame is None: break
                try: reply,rid,p=self.codec.decode(frame)
                except ProtocolError: continue
                if rid not in pending: continue
                if reply==ERROR: raise ProtocolError('peer cannot serve requested data')
                if reply!=(op|REPLY): continue
                i,_=pending.pop(rid); out[i]=p
            if not pending: return out
        raise ProtocolError('transfer timed out; retry from local validated chain')
    def request(self,op,p=b''): return self.requests(op,[p])[0]
    def fetch(self,h,header):
        response=self.request(MANIFEST,h)
        require(len(response)==MANIFEST_FMT.size,'manifest length')
        target,n,root=MANIFEST_FMT.unpack(response)
        require(target==h and 81<=n<=MAX_BLOCK,'manifest bounds')
        count=count_chunks(n); ids=[]
        for i in range(0,count,PAGE_IDS):
            page=self.request(PAGE,h+U32.pack(i))
            require(len(page)==32*min(PAGE_IDS,count-i),'manifest page length')
            ids.extend(page[k:k+32] for k in range(0,len(page),32))
        data=bytearray()
        for i in range(0,count,self.window):
            indexes=range(i,min(count,i+self.window))
            parts=self.requests(CHUNKS,[h+U32.pack(k)+ids[k] for k in indexes])
            for k,part in zip(indexes,parts):
                require(len(part)==min(CHUNK,n-k*CHUNK) and cid(part)==ids[k],'chunk integrity')
                data.extend(part)
        raw=bytes(data)
        require(len(raw)==n and cid(raw)==root and raw[:80]==header and block_hash(header)==h,'block integrity')
        return raw
    def sync(self,rpc,max_blocks=144):
        require(1<=max_blocks<=10000,'round block limit')
        p=self.request(STATUS); require(len(p)==STATUS_FMT.size,'status length')
        remote_height,remote_tip,genesis,remote_work=STATUS_FMT.unpack(p)
        local_height,local_tip,local_genesis,local_work=core_status(rpc)
        require(genesis==local_genesis,'different Bitcoin network')
        if self.on_status: self.on_status(remote_height, remote_tip, remote_work)
        if remote_tip==local_tip:
            return {'state':'same_tip','height':local_height,'submitted':0,'peer_height':remote_height,'tip':local_tip.hex()}
        # Work is only an optimization hint. Core verifies all candidate headers and blocks.
        if remote_work<=local_work:
            return {'state':'peer_reports_no_more_work','height':local_height,'submitted':0,'peer_height':remote_height,'tip':local_tip.hex()}
        locator=pack_locator(rpc,local_height)
        if self.cursor is not None:
            height,bh=self.cursor
            # A side branch may take several bounded rounds before gaining enough work.
            # Check Core still knows the candidate, then offer it ahead of the active locator.
            try:
                known=rpc('getblockheader',bh.hex(),True)
                if known['height']==height:
                    entry=U32.pack(height)+bh
                    locator=entry+b''.join(locator[i:i+36] for i in range(0,len(locator),36) if locator[i:i+36]!=entry)
                    # Keep genesis and the 36-entry cap.
                    if len(locator)>36*36: locator=locator[:35*36]+locator[-36:]
            except (RPCError, KeyError, TypeError): self.cursor=None
        reply=self.request(LOCATOR,locator)
        require(len(reply)==36 and any(reply==locator[i:i+36] for i in range(0,len(locator),36)),'invalid locator response')
        base=U32.unpack_from(reply)[0]; anchor=reply[4:]
        require(base<=remote_height,'locator beyond tip')
        # A sparse locator can land below the real fork. Skip already validated active blocks.
        submitted=0; processed=0
        limit=min(remote_height,base+max_blocks)
        for start in range(base+1,limit+1,16):
            n=min(16,limit-start+1)
            reply=self.request(HEADERS,U32.pack(start)+anchor+bytes([n]))
            require(len(reply)==80*n,'header batch length')
            headers=[reply[i:i+80] for i in range(0,len(reply),80)]
            for header in headers:
                require(previous_hash(header)==anchor,'broken header chain')
                anchor=block_hash(header)
                result=rpc('submitheader',header.hex())
                require(result is None,'header rejected')
            if start+n-1==remote_height: require(anchor==remote_tip,'peer tip changed')
            for height,header in enumerate(headers,start):
                bh=block_hash(header)
                if height<=rpc('getblockcount') and core_hash(rpc,height)==bh:
                    processed+=1; self.cursor=(height,bh); continue
                raw=self.fetch(bh,header)
                result=rpc('submitblock',raw.hex())
                require(result in (None,'duplicate'),f'Core rejected block: {result}')
                submitted+=1; processed+=1; self.cursor=(height,bh)
                if self.on_block: self.on_block(height,bh,len(raw))
                else: print(json.dumps({'event':'block_submitted','height':height,'hash':bh.hex(),'bytes':len(raw)}),flush=True)
        h,tip,_,_=core_status(rpc)
        return {'state':'same_tip' if tip==remote_tip else 'partial_or_other_best_chain','height':h,'submitted':submitted,'processed':processed,'peer_height':remote_height,'tip':tip.hex()}


def keygen(path):
    key=Ed25519PrivateKey.generate()
    from cryptography.hazmat.primitives.serialization import PrivateFormat, NoEncryption
    seed=key.private_bytes(Encoding.Raw,PrivateFormat.Raw,NoEncryption())
    with os.fdopen(os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600),'w') as f: f.write(seed.hex()+'\n')
    pub=pub_bytes(key)
    print(json.dumps({'public_key':pub.hex(),'node_id':node_id(pub).hex()}))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest='command',required=True)
    kg=sub.add_parser('keygen'); kg.add_argument('seed_file')
    for name in ('serve','sync'):
        cmd=sub.add_parser(name); cmd.add_argument('config');
        if name=='sync':
            cmd.add_argument('--max-blocks',type=int,default=144)
            cmd.add_argument('--watch',type=float,default=0,help='poll interval in seconds, 0 means one round')
    args=parser.parse_args()
    if args.command=='keygen': keygen(args.seed_file); return
    cfg=json.loads(Path(args.config).read_text()); iface=cfg['interface']
    require(iface and '/' not in iface and iface not in ('.','..'),'invalid interface')
    mac=fixed_hex(Path('/sys/class/net',iface,'address').read_text().strip().replace(':',''),6)
    require(int(Path('/sys/class/net',iface,'mtu').read_text())>=1500,'MTU must be >=1500')
    key=Ed25519PrivateKey.from_private_bytes(fixed_hex(Path(cfg['seed_file']).expanduser().read_text().strip(),32))
    codec=Codec(mac,fixed_hex(cfg['peer_mac'].replace(':',''),6),fixed_hex(cfg['realm'],16),key,fixed_hex(cfg['peer_public_key'],32))
    rpc=CoreRPC(cfg['rpc_port'],cfg['rpc_cookie']); link=RawLink(iface)
    try:
        if args.command=='serve': Server(codec,link,Provider(rpc)).run()
        else:
            require(args.watch==0 or args.watch>=2,'watch interval must be >=2 seconds')
            client=Client(codec,link,timeout=float(cfg.get('timeout',5)),window=int(cfg.get('window',16)))
            while True:
                try: print(json.dumps(client.sync(rpc,args.max_blocks)),flush=True)
                except (ProtocolError,RPCError,OSError) as exc:
                    if not args.watch: raise
                    print(json.dumps({'state':'error','message':str(exc)}),flush=True)
                if not args.watch: break
                time.sleep(args.watch)
    finally: link.close()

if __name__=='__main__':
    try: main()
    except KeyboardInterrupt: pass
