# Local test fixtures

Public, deliberately non-production credentials generated for this test suite.
The private key is disposable test data. Never install this CA in a system trust
store or use these certificates or key for a deployed service.

Valid fixture: RSA 2048 / SHA-256, SAN fixture.example and loopback IPv4/IPv6;
valid 2020-01-01 to 2050-01-01. Leaf files except the named EC/Ed25519/weak variants
share server.key. No CA private key is included. The scts fixture contains two toy SCT
framing entries, not valid SCT signatures; it tests inventory-only behavior.

Fixtures are static; running the tests needs Erlang/OTP only, not Python or an
OpenSSL executable. Production scope never permits these loopback targets.
