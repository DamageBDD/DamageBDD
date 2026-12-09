# Native TLS assessment: coverage and honest limits

This is a capability ledger, not a current-advisory feed or a claim of complete
CVE detection. It replaces the earlier date-specific hype catalogue. No new
claims about particular late-2026 research papers/CVEs are implied by this port.

| Topic | Native evidence | Limit |
|---|---|---|
| Certificate trust and identity | OTP path verification + SAN-only DNS/IP matching | Trust is scoped to configured CA set; not browser policy parity |
| Expired/future certificate | Leaf validity where available, otherwise verification failure | An early failure can prevent reliable leaf collection |
| Renewal | Remaining lifetime and configured margin | Operational policy, not cryptographic exploit detection |
| Weak public keys/signatures | Decoded leaf/visited certificate algorithms, conservative strength policy | Unknown curves/parameters fail policy rather than passing |
| Server CA-leaf misuse | BasicConstraints inventory/policy | Does not audit the CA's issuance process |
| PQ key-exchange migration | Authenticated, fresh TLS 1.3 restricted-hybrid handshake | No “all connections are PQ” or fleet-wide claim |
| Harvest-now-decrypt-later | Selected/proven exchange scope only | No prediction of quantum-computer timelines |
| PQ certificate signatures | Leaf public-key and signature OID inventory | Not full PQ CertificateVerify or PKI/trust-anchor validation |
| PQ implementation/timing attacks | `not_tested` | No timing sequences, chosen-ciphertext probes or key recovery |
| Legacy TLS | Optional normal TLS 1.0/1.1 offers | Only a received protocol-version alert is rejection evidence at this vantage |
| Cipher weaknesses | Selected cipher's AEAD classification | No exhaustive CBC/3DES/RC4/export/static-RSA enumeration |
| TLS compression | TLS 1.3 protocol invariant; TLS 1.2 unknown | No HTTP compression assessment |
| OCSP/Must-Staple | Optional strict native leaf-staple validation | Default not tested; no online fallback, no whole-chain revocation claim |
| Certificate Transparency | Embedded SCT metadata where decodable | No log signatures, inclusion proofs or browser CT policy |
| Heartbleed/memory disclosure | `not_tested` | No malformed heartbeat, disclosure or exploit probe |
| ROBOT/DROWN/padding oracles | `not_tested` | No oracle/decryption attempts |
| FREAK/Logjam/Raccoon/downgrade families | Limited ordinary configuration evidence only | No exploit, active MITM or implementation vulnerability assertion |
| POODLE/BEAST/Lucky13/Sweet32 | No direct vulnerability assertion | No exhaustive legacy-cipher or timing test |
| Denial-of-service/handshake parser CVEs | `not_tested` | No resource-exhaustion, fuzzing, repeated ClientHello or flood |
| HTTP/2/HTTP/3/ECH/HSTS/application flaws | `not_tested` | No HTTP traffic, QUIC transport or ECH manipulation |
| Library patch status | Runtime inventory only; patch status not tested | Obtain authenticated vendor/package/SBOM evidence |
| Public-CA issuance/legal compliance | `not_tested` | Certificate metadata and reachability do not establish compliance/permission |

All assertions require `pass`. `unknown`, `not_tested` and missing checks never
satisfy a gate. A classical certificate is not, by itself, evidence of a current
exploit. An accepted hybrid connection is not an all-purpose “quantum safe” badge.
See `tls-pq-suite.md` for exact schema differences, operational limits and primary
OTP references.
