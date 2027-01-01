# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [0.2.0]  2027-01-01

### Added

- `https` URIs over TLS 1.3 from swift-tls 0.1 ([RFC-0060](https://github.com/bare-swift/bare-swift/blob/main/rfcs/0060-tls-client.md) phase 69). Certificates are checked against the Mozilla roots from swift-webpki-roots by default, and against other roots through the new `Config.tls`. ALPN is always `http/1.1`, SNI is sent, and the handshake counts against the `connect` timeout. Connections are pooled per scheme, host and port, and redirects between `http` and `https` are followed.
- `ClientError.tls(TLSError)`. A body with no length that ends without close_notify throws `.tls(.unexpectedEOF)`.
- `TLSTests`: 15 tests against a local TLS 1.3 server (`Tests/HTTPClientTests/Fixtures/tls/server.py`, run when python3 has TLS 1.3), plus `scripts/generate-tls-fixtures.py`.

### Removed

- `ClientError.httpsNotSupported`.

## [0.1.0]  2026-12-26

### Added

- `Agent`, an HTTP/1.1 client ported from ureq 3.6.0 ([RFC-0056](https://github.com/bare-swift/bare-swift/blob/main/rfcs/0056-http-client.md)): `get`, `head`, `delete`, `post`, `put`, `patch` and `send(_:body:)`, over swift-http1's `Call` and swift-net's `TCPStream`.
- Connection pool with ureq's limits: 10 idle connections, 3 per host, 15 seconds idle. A connection is reused only after its response was read to the end with nothing left over; a pooled connection the server has closed is retried once on a new one.
- Redirects: up to `maxRedirects` (10), `tooManyRedirects` past it or the last redirect with `maxRedirectsWillError = false`, `Authorization` dropped unless `redirectAuthHeaders = .sameHost`, and `redirectHistory` with `saveRedirectHistory`.
- Timeouts for each phase (`resolve`, `connect`, `sendRequest`, `await100`, `sendBody`, `recvResponse`, `recvBody`), each request (`perCall`) and the whole call (`global`), throwing `ClientError.timeout(phase)` for the one that runs out first.
- `RequestBody`: `.empty`, `.bytes`, `.text` and `.stream(length:)` (chunked when the length is unknown). `Expect: 100-continue` waits up to `timeouts.await100` (1 second) before sending the body.
- `ResponseBody`: `read()`, `readAll(limit:)` (10 MiB by default) and `readString(limit:)`.
- Response decompression of `gzip`, `deflate` and `br` when the client sent its default `Accept-Encoding`, under the same limit as `readAll` (stability criterion S7).
- `ClientError`, one non-frozen enum.
- `Examples/ClientLoad` (the RFC-0056 D8 load test, run in CI) and `Examples/ClientMicro` (per-step CPU cost of one request, for profiling).
