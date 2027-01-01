# swift-http-client

An HTTP/1.1 client for Swift concurrency, with a connection pool, redirects, per-phase timeouts and response decompression. It's a translation of the `Agent` in the Rust [`ureq`](https://crates.io/crates/ureq) crate (3.6.0), running the sans-IO state machine from [swift-http1](https://github.com/bare-swift/swift-http1) over [swift-net](https://github.com/bare-swift/swift-net) sockets, with `https` over the TLS 1.3 client from [swift-tls](https://github.com/bare-swift/swift-tls). It's Sendable, and its own code is Foundation-free; swift-tls's cryptography comes from swift-crypto, which links Foundation on Linux (RFC-0060 D3).

Part of the [bare-swift](https://github.com/bare-swift) ecosystem. The design is [RFC-0056](https://github.com/bare-swift/bare-swift/blob/main/rfcs/0056-http-client.md); `https` is [RFC-0060](https://github.com/bare-swift/bare-swift/blob/main/rfcs/0060-tls-client.md) phase 69.

## Install

```swift
.package(url: "https://github.com/bare-swift/swift-http-client.git", from: "0.2.0")
```

```swift
.product(name: "HTTPClient", package: "swift-http-client")
```

## Usage

```swift
import HTTPClient

let agent = Agent()                              // share one agent; it pools connections

let response = try await agent.get("http://127.0.0.1:8080/hello")
print(response.status)                           // 200 OK
let text = try await response.body.readString()  // read to the end: the connection is reused

let posted = try await agent.post(
    "http://127.0.0.1:8080/items",
    body: .text(#"{"name":"a"}"#, contentType: "application/json"))
```

Any method and header goes through `send`, with swift-http's types:

```swift
import HTTP

var head = RequestHead(method: .put, uri: try URI("http://127.0.0.1:8080/items/1"))
_ = head.headers.insert(try HeaderValue("Bearer token"), for: .authorization)
let response = try await agent.send(head, body: .bytes(payload))
```

Stream a request body of unknown length (sent chunked), or read a response piece by piece:

```swift
let upload = try await agent.post("http://127.0.0.1:8080/upload", body: .stream(length: nil) {
    try await source.next()                      // Bytes, or nil at the end
})

while let piece = try await response.body.read() { consume(piece) }
```

### Configuration

The defaults are ureq's:

```swift
var config = Config()
config.httpStatusAsError = true                  // 4xx and 5xx throw ClientError.status
config.maxRedirects = 10
config.acceptEncoding = "gzip, deflate, br"      // and decoded automatically
config.timeouts = .init(global: .seconds(30), connect: .seconds(5))
config.maxIdleConnections = 10                   // 3 per host, 15 s idle
let agent = Agent(config: config)
```

Timeouts cover phases: `resolve`, `connect`, `sendRequest`, `await100`, `sendBody`, `recvResponse` and `recvBody` (the whole body), plus `perCall` (each request of a redirect chain) and `global` (everything). A timeout throws `ClientError.timeout(phase)`.

### HTTPS

`https` URIs use TLS 1.3 with ALPN `http/1.1`, and check the server's certificate against the Mozilla root store from [swift-webpki-roots](https://github.com/bare-swift/swift-webpki-roots). To trust other roots, or change cipher suites or key exchange groups, set `config.tls`:

```swift
var config = Config()
config.tls = TLS.ClientConfig(trustAnchors: [try TrustAnchor(trustedCertificate: caDER)])
```

A refused certificate throws `ClientError.tls(.invalidCertificate(...))`. The handshake counts against the `connect` timeout. Connections are pooled per scheme, host and port. A body with no length that ends without the server's `close_notify` throws `.tls(.unexpectedEOF)`, because it may have been cut short. This matches rustls.

### Limits

Everything the server controls is bounded: the response head (64 KiB), `readAll` (10 MiB by default), decompression (decoded under the same limit, so a small gzip or brotli bomb throws `.bodyTooLarge` instead of allocating), and redirects (10).

### Not supported

- TLS 1.2, client certificates and session resumption (swift-tls 0.1 doesn't have them).
- Proxies, cookies and middleware (not in 0.1).
- HTTP/2.

## Errors

One enum, `ClientError`: `status`, `badURI`, `tls`, `hostNotFound`, `net`, `http`, `timeout`, `tooManyRedirects`, `bodyTooLarge`, `decompression`, `connectionClosed`, `cancelled` and `requestBody`. It is not frozen; a `switch` over it needs a `default`.

## Dependencies

- [swift-net](https://github.com/bare-swift/swift-net) 0.4: sockets and the host-name resolver.
- [swift-http1](https://github.com/bare-swift/swift-http1) 0.1: the HTTP/1.1 state machine.
- [swift-http](https://github.com/bare-swift/swift-http) 0.1: request and response types.
- [swift-content-encoding](https://github.com/bare-swift/swift-content-encoding) 0.12: bounded decompression.
- [swift-bytes](https://github.com/bare-swift/swift-bytes) 1.0.
- [swift-tls](https://github.com/bare-swift/swift-tls) 0.1, [swift-webpki](https://github.com/bare-swift/swift-webpki) 0.1 and [swift-webpki-roots](https://github.com/bare-swift/swift-webpki-roots) 0.1: TLS 1.3, certificate checks and the Mozilla roots. swift-tls uses swift-crypto, the one Foundation-linking dependency the project allows (RFC-0060 D3).

## License

Apache 2.0 with LLVM exceptions. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
