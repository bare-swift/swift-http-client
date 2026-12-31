# Test vector exceptions

The suite ports the tests in ureq 3.6.0 that run against its test transport (`src/lib.rs`, `src/pool.rs`, `src/body/limit.rs`, `src/io_timeout_tests.rs`), against a scripted `TCPListener` (`Tests/HTTPClientTests/TestServer.swift`). The server plays the part of httpbin.org where ureq's tests call it.

These ureq tests are not ported, because the feature is not in this package (RFC-0056 D5):

| ureq test | Why |
|---|---|
| `connect_http_google`, `connect_https_google_*`, `connect_https_invalid_name` | Need the network. `TLSTests` covers the same ground against a local TLS 1.3 server (`Fixtures/tls/server.py`): a good certificate, a wrong name, an untrusted issuer and an expired certificate. `badURIs` checks an invalid server name |
| `test_send_form_content_type`, JSON and multipart tests | Form, JSON and multipart helpers are left to swift-form-urlencoded, swift-json and swift-multipart |
| Cookie tests | No cookie jar in 0.1 |
| `src/proxy.rs`, `unversioned/transport/socks.rs` | No proxies in 0.1 |
| `middleware.rs` | No middleware in 0.1 |
| `body/lossy.rs`, `limit_applies_after_lossy_utf8` | No charset conversion; `readString` decodes UTF-8 with replacement |
| `ensure_reasonable_stack_sizes`, `agent_clone_does_not_allocate` | Rust-specific. The Swift suite instead passes with a 512 KiB stack (`ulimit -s 512`), per the gate 61–62 stack budget |
| `connection_overrides_bypass_pool`, `request_settings_preserve_pooling`, `purge_removes_handles_of_evicted_connections`, `bypassing_pool_purges_expired_shutdown_handles`, `shutdown_reaches_live_handles_and_refuses_new_ones` | Per-request connection overrides and agent shutdown handles are not in 0.1 |
| `connect_proxy_negotiation_uses_both_limits`, `layered_read_uses_write_allowance_for_protocol_output` | Proxies and layered transports |
| `read_timeout_reports_per_read`, `write_timeout_reports_per_write`, `headers_and_bodies_use_directional_limits_and_pool_overrides` | ureq's per-read socket timeouts. This port applies each timeout to its whole phase (`withTimeout`), which is what `recv_body_timeout_is_total` checks |
| `request.rs` query-builder tests | No query builder; the URI is passed as is |
