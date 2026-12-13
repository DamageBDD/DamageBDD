# ECAI Bitcoin L2 node service (v0.2)

This is a **boot-managed companion to the existing experimental Bitcoin bridge**
(EtherType `0x88B6`, wire version 1). It is not the original native ECAI L2
`0x88B5` protocol. The supplied ECAI archive contains the object adapter, not
`ecai_l2.erl`, DamageBDD's on-chain registration code, or umbrella packaging.
This package does not modify Bitcoin Core, create a new virtual NIC, advertise
on-chain identities, bypass provider network isolation, or implement routing.
Both peers need a shared Ethernet broadcast domain (bridged Wi-Fi only if its
AP/driver forwards these frames). No remote Bitcoin RPC or IP transit is needed.

## Package install

From the repository root:

```sh
cd apps/ecai/priv/bitcoin_l2
python3 build_package.py arch /tmp/ecai-btc-arch-v2
cd /tmp/ecai-btc-arch-v2
makepkg -s                    # non-root Arch user
sudo pacman -U ./ecai-bitcoin-l2-0.2.0-1-any.pkg.tar.zst
```

For Debian / Mint 22 instead:

```sh
cd apps/ecai/priv/bitcoin_l2
python3 build_package.py deb /tmp/ecai-bitcoin-l2_0.2.0-1_all.deb
sudo apt install /tmp/ecai-bitcoin-l2_0.2.0-1_all.deb
```

First install provisions a dedicated `ecai-btc` service account, creates a
persistent node config, enables the unit and starts it on running systemd hosts.
The daemon generates a private Ed25519 transport identity on its first run.
It initially reports `disabled` rather than guessing the NIC, chain, peers or
Bitcoin RPC credentials. Package upgrades preserve state, config and an
operator-disabled systemd unit. Uninstall stops/disables the unit and retains
operator state (including on Debian purge); remove that state explicitly only
if you mean to retire the identity and credentials. The package does not install
or start Bitcoin Core or automatically edit its configuration.

## One-time provisioning (two isolated regtest nodes first)

On each node, choose a dedicated or existing operator-authorized Ethernet NIC
using `ip -br link`. Use a *single shared* 16-byte random realm for both nodes
(generate once, e.g. `openssl rand -hex 16`). A realm is an identifier, not a
secret or authentication mechanism.

```sh
sudo ecai-bitcoin-l2 configure --interface enp3s0 \
  --realm 0123456789abcdef0123456789abcdef --network regtest
sudo ecai-bitcoin-l2 rpc-auth
```

The CLI persists configuration and restarts the unit automatically. Replace the
example realm and interface. Supported chains: `main`, `test`, `testnet4`,
`signet`, `regtest`; the default RPC port is selected per chain. `--rpc-port`
can override it. `--no-bring-up` leaves administrative link state to your
existing network manager. Otherwise the package's privileged pre-start helper
raises only the selected physical/bridged Ethernet interface; it changes no
addresses, routes, firewall, Wi-Fi association or Bitcoin P2P settings. It
retries on late NIC availability and service failures; a live link with no
carrier reports that condition until a cable/bridge becomes available.

Install the printed `rpcauth` and `rpcwhitelist` lines in the Bitcoin Core
configuration used by the matching chain, with its RPC listening on loopback.
The command generates a separate user `ecai_l2` and a random password stored
at `/etc/ecai-bitcoin-l2/rpc.auth`, never printed or sent to a browser. Re-running
prints a new salt/hash for the same password; it does not rotate the password.
Core's `rpcwhitelistdefault` behavior matters: introducing a whitelist can deny
other RPC users unless their rules are configured. Preserve your existing policy;
if previously all other users were unrestricted, `rpcwhitelistdefault=0`
preserves that behavior while restricting the explicitly whitelisted user.
Do not expose Core RPC to the LAN. Restart the corresponding Core instance using
your usual service commands. For a provider to supply historical blocks, it needs
those blocks locally; a pruned node can fail to serve older blocks.

Once the configured NIC is available, export each public transport card:

```sh
ecai-bitcoin-l2 identity > node-a.json
# exchange with node B through an independently trusted channel
sudo ecai-bitcoin-l2 register-peer node-b.json
```

On B, register A in the same way. Verify the public key and MAC out of band.
Registration cards are configuration records, not independently authenticated
identities or certificates. A signed request/response proves possession of the
registered key. No auto-trust: unknown MAC/key pairs cannot participate. Up to
8 peers per node; removing one: `sudo ecai-bitcoin-l2 remove-peer NODE_ID`.
CLI mutations restart the daemon, so persistent registrations take effect without
further manual commands. Do not reuse the earlier uploaded private seed.

After both nodes are configured and Core is available, the service automatically
serves signed requests and synchronizes from registered peers in round-robin
bounded rounds. It checks the genesis hash, submits headers and blocks to local
Core, and retries when a peer or RPC is unavailable. It can serve and receive
simultaneously using one socket, with separate bounded request/reply queues.
Counters reset on daemon restart; the blockchain's validated height persists
in Bitcoin Core. No transactions, compact blocks, block-range availability
advertisements, global peer discovery, or multi-hop routing in this release.

## Status and dashboard

```sh
systemctl is-enabled ecai-bitcoin-l2
systemctl status ecai-bitcoin-l2
journalctl -u ecai-bitcoin-l2 -f
ecai-bitcoin-l2 status
sudo tcpdump -ni enp3s0 'ether proto 0x88b6'
```

The node writes an atomic heartbeat at `/run/ecai-bitcoin-l2/status.json` about
every two seconds. Only non-secret transport identity/topology, chain info,
signed peer observations and counters are published. The file is locally
readable (0644) by design; the dashboard API is restricted to managed node
administrators, read-only, no-store, and never reads the seed or RPC credential.
It declares heartbeat status stale after 15 seconds and does not treat peer
height as global chain truth. A recent peer height is not evidence of cumulative
work or availability. `submitted_blocks` counts successful submitblock calls
(including a duplicate response), not blocks necessarily activated on chain.

Apply the source patch to DamageBDD, rebuild and restart its ECAI release, then
open `/dashboard#bitcoin-l2` as a node administrator. Its status source defaults
to `/run/ecai-bitcoin-l2/status.json` (application env `bitcoin_l2_status_path`).
If the dashboard is containerized, mount the run directory read-only (not the
single inode, because snapshots are replaced atomically); do not mount secrets.
The standalone package does not contain dashboard BEAM/JS; deploy both pieces.

## Integrating into the umbrella release

The existing DamageBDD PKGBUILD/fpm/postinst/systemd sources and node registry
were not in the input archive. This is an independently installable package;
add `ecai-bitcoin-l2` as a dependency of your package if publishing both in the
same package repository. If bundling instead, reuse the file map and hooks in
`build_package.py` and `packaging/`, and merge the dependencies and lifecycle
without duplicating file ownership. Do not make ECAI's BEAM run as root or grant
CAP_NET_RAW to the entire application. Node-level registration here is a local
persistent peer allowlist; mapping these records to DamageBDD's wider registry
and running the original ECAI L2 protocol at boot require its actual source.

## Offline acceptance test

1. On two dedicated regtest instances, provision reciprocal cards and start Core.
2. Disable Bitcoin P2P using `bitcoin-cli -regtest setnetworkactive false` on
   both isolated test nodes (do not do this to your production nodes).
3. Mine blocks on A using an appropriate regtest address, and watch both dashboards.
4. Compare `bitcoin-cli -regtest getbestblockhash` and `getblockcount` on A and B;
   validate the receiver using `bitcoin-cli -regtest verifychain 4 5`.
5. Disconnect/reconnect the link, restart the service, reboot B, confirm the unit
   starts, registration persists, and subsequent blocks sync without manual launch.
6. Remove a peer and verify that its signed traffic is ignored. Test a wrong
   realm/network and pruned historical-data failure.

Run local tests via `python3 -m unittest discover -s tests -v`. The real Core
regtest is optional and skips without `bitcoind`. Simulated consensus in tests
is not a real validation of Bitcoin rules. Physical NIC, systemd installation,
actual OTP dashboard runtime and Bitcoin Core regtest require the target system.
