# ECAI L2 Bitcoin Sync — v0.1 experimental reference

A two-peer, pull-based, raw-Ethernet reference for synchronizing Bitcoin blocks
without inter-node TCP/IP. Bitcoin Core/Knots remains the consensus engine.
This is not a Bitcoin sidechain, Lightning implementation, new consensus rule,
production service, or a patch rebased on the current ECAI L2 source. No
network protocol bypasses missing physical connectivity or missing data.

## Two components

1. `ecai_btc.py`: independent runnable Python 3 Linux AF_PACKET prototype using
   experimental EtherType `0x88B6`, separate from original ECAI L2 `0x88B5`.
   Implements signed status, locator, headers, manifest/page and chunk requests,
   retry/window, local Core RPC, and continuous polling. Both peers must run
   this prototype. It reuses the ECAI L2 v1 *content and node ID domains*, not its
   wire encoding or Erlang object service. It is not a drop-in L2 upgrade.
2. `apps/ecai/src/ecai_l2_btc_objects.erl`: additive native immutable object adapter
   for the earlier `ecai_l2:put(Link, Bytes)` and
   `ecai_l2:get(Link, PeerNodeId, ContentId, TimeoutMs)` interfaces. Publishes
   a hierarchical content-addressed block manifest and retrieves it with a
   total deadline. Needs authenticated root discovery and local RPC orchestration
   to become a complete native synchronizer. It is not interoperable on the wire
   with the Python companion. The original L2 source was unavailable, so actual
   integration, retention/eviction, supervision and compilation remain unverified.

## Install dependencies (Arch Linux)

```sh
sudo pacman -S --needed python python-cryptography
python -m unittest discover -s tests -v
```

The real-Core test runs only when `bitcoind` is on PATH; it launches isolated
regtest nodes and does not use a wallet or mainnet. It uses simulated Ethernet.

## Two-host physical-link demonstration (regtest first)

Both hosts need a Linux Ethernet interface on the same VLAN/broadcast domain
that forwards experimental EtherTypes. Wired Ethernet is the simplest option.
Some Wi-Fi APs, client-isolation policies, provider equipment, and bridges will
filter custom EtherTypes. Link MTU must be at least 1500. Do not use a public
or untrusted LAN for this experimental service. Provision on isolated lab hosts.

On each host, start a separate test node using a fresh datadir and loopback RPC.
Example on host A (use different directory on B if on the same machine):

```sh
mkdir -p "$HOME/ecai-bitcoin-regtest"
bitcoind -regtest -datadir="$HOME/ecai-bitcoin-regtest" \
  -server=1 -listen=0 -networkactive=0 -rpcbind=127.0.0.1 \
  -rpcport=18443 -daemon
bitcoin-cli -regtest -datadir="$HOME/ecai-bitcoin-regtest" getblockchaininfo
```

On source A only, generate 10 regtest blocks (no real bitcoin):

```sh
bitcoin-cli -regtest -datadir="$HOME/ecai-bitcoin-regtest" \
  generatetoaddress 10 mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn
```

On both nodes:

```sh
python ecai_btc.py keygen local.seed
ip -br link
cp config.example.json config.json
```

Keygen refuses to overwrite an existing seed. Exchange **only** the public
key printed by keygen and each physical interface MAC over a trusted channel.
Edit each config with its local interface, absolute local seed and RPC cookie
paths, the other node's MAC and public key, and a shared randomly selected
16-byte realm encoded as 32 hexadecimal characters. Both configurations must
use the same realm. Do not reuse wallet keys or disclose cookie/seed files.

Raw sockets require `CAP_NET_RAW` on Linux. For the isolated lab only, the
following runs the bridge with sudo; production should use a restricted
service user with only CAP_NET_RAW and scoped local RPC credentials. Never
setcap on the global Python interpreter. Avoid exposing any RPC port remotely.

Host A:

```sh
sudo python ecai_btc.py serve config.json
```

Host B:

```sh
sudo python ecai_btc.py sync config.json --max-blocks 144 --watch 5
```

The watch mode remains in the foreground. Ctrl-C stops it. On B check:

```sh
bitcoin-cli -regtest -datadir="$HOME/ecai-bitcoin-regtest" getblockcount
bitcoin-cli -regtest -datadir="$HOME/ecai-bitcoin-regtest" getbestblockhash
bitcoin-cli -regtest -datadir="$HOME/ecai-bitcoin-regtest" verifychain 4 10
```

The active tip should match A. For the outage demonstration, disconnect the WAN
while keeping the local L2 path connected; mine another regtest block on A and
verify B receives it. Do not disconnect the LAN interface. To inspect the link,
`sudo tcpdump -ni enp3s0 'ether proto 0x88b6'` (substitute interface). All remote
frames are non-IP; the local RPC bridge still uses loopback TCP.

## Companion wire protocol (not original ECAI L2 v1)

Ethernet header: destination MAC (6), source MAC (6), EtherType (2), all bytes
included in signature. Payload: ASCII `EBTC`, version (1 byte, value 1),
opcode (1), realm (16), random request ID (16), length (2 unsigned big-endian),
body, Ed25519 signature (64). Signature input is
`b'ECAI-L2-BTC-FRAME-v1\0' || EthernetHeader || ProtocolHeader || Body`.
MTU 1500: max body 1396 bytes. All numeric fields big-endian unless explicitly
Bitcoin serialized header bytes. Hash fields use display order (RPC hex order),
except raw Bitcoin header bytes as serialized. All replies use same request ID
and opcode OR 0x80; 0xff is a generic error. Peer key, MAC, realm, version and
length are checked before accepting a signed response. Frame replay replies
are bounded and request IDs correlate responses. Old requests can still cause
bounded work after eviction; this is not a comprehensive replay/DoS defense.

| Opcode | Request body | Response body |
|---|---|---|
| 1 STATUS | empty | u32 height, tip hash, genesis hash, 32-byte work |
| 2 LOCATOR | up to 36 (u32 height, hash) entries, newest first | one matching entry |
| 3 HEADERS | u32 start, previous hash, u8 count (1–16) | concatenated 80-byte headers |
| 4 MANIFEST | block hash | block hash, u32 size, full-object content ID |
| 5 PAGE | block hash, u32 starting chunk index (multiple of 32) | up to 32 ordered chunk IDs |
| 6 CHUNKS | block hash, u32 chunk index, expected chunk ID | exact fragment bytes |

Object IDs use SHA256(`ECAI-L2-CONTENT-v1\0` || bytes); the native Bitcoin block
hash is SHA256d of the 80-byte header, reversed to RPC display order. Chunks
are 1152 bytes except final chunk. Max raw block size 4,000,000 bytes. Sender
caches only one block, 256 retry responses and per-peer rate limit; receiver
buffers one block, its manifest and up to 32 requests. Reassembled bytes must
match all content IDs and the already received header. Only `submitheader` and
`submitblock` go to the receiving Core; no remote arbitrary RPC is supported.
Core's active chain selection and configured verification remain authoritative.
For strict historical script checks set `assumevalid=0` on receiving Core as
appropriate, and do not import an unverified chainstate.

## Native adapter

```erlang
{ok, RootId} = ecai_l2_btc_objects:publish(PublisherLink, RawBlock),
%% Advertise RootId through a separately authenticated discovery mechanism.
{ok, RawBlock} = ecai_l2_btc_objects:fetch(ReceiverLink, PublisherNodeId,
                                         RootId, 300000).
```

The root `EBM1` contains byte length (u32), Bitcoin header hash, whole-object
ID, and group IDs. `EBG1` groups hold up to 32 `EBP1` page IDs; each page holds
up to 32 chunk IDs. Every object is <=1298 bytes. This tree is compatible with
immutable object storage, not the flat request/response manifest of the Python
prototype. Caller must bind the advertised root to a validated expected header
and call local `submitblock`. Store retention is inherited from `ecai_l2`, so do
not publish the entire blockchain into an unbounded in-memory object store.

## Known boundaries / next production steps

- One statically pinned source/receiver pair; no multi-peer scheduling, route
  discovery, forwarding between L2 segments, encrypted traffic or transaction
  relay. No wallets, Lightning messages, payment signing, DAMAGE metering or
  dashboard integration. Separate `serve` and `sync` roles; not bidirectional
  on one interface with this implementation.
- Polling retrieves a peer's best known active chain, not global finality. A
  peer can withhold blocks or lie about its status; Core detects invalid blocks,
  not withheld information. A partition can be stale or forked. No claim of
  trustless availability. A pruned provider cannot supply removed blocks.
- Headers are checked in bounded batches before their corresponding blocks;
  not a full optimized headers-first IBD. Reassembly is per-block; retries do
  not persist partial blocks. Completed active chain progress remains in Core.
  A side-branch cursor persists only in a running client; deep fork recovery
  after process restart may repeat work. No persistence or throughput benchmark.
- Provider status is a hint and may race a reorg; anchor checks, native validation
  and polling handle many changes but do not guarantee progress under churn.
- Original `ecai_l2` source needed to implement signed mutable discovery in
  native Erlang and a shared, supervised wire format on the original EtherType.
- Capabilities should be restricted; RPC allowlist/read vs submit credentials,
  per-peer quotas, connection limits, real-wire fuzzing, revocation and key
  rotation need production work. No wallet RPC endpoint should be exposed.
- Test status at delivery: 12 unit tests passed with mock Core and simulated
  Ethernet; real-Core test skipped because bitcoind is not installed. AF_PACKET
  access is denied by this container. No Erlang compiler/runtime was available.
  No actual Bitcoin node was synchronized or deployed during creation.

## Managed service (v0.2)

For automatic boot, package installation, persistent node-level registration,
duplex multi-peer synchronization and the node-admin dashboard, see [NODE.md](NODE.md).
The original standalone `serve`/`sync` commands remain for isolated experiments;
do not run them concurrently on the same interface with the managed service.
