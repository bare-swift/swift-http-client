# ``HTTPClient``

An HTTP/1.1 client with a connection pool, redirects, per-phase timeouts and response decompression. Sendable, Foundation-free, ported from the `Agent` of the Rust crate [`ureq`](https://crates.io/crates/ureq) 3.6.0.

## Overview

``Agent`` sends requests over [swift-net](https://github.com/bare-swift/swift-net) sockets, using the sans-IO state machine in [swift-http1](https://github.com/bare-swift/swift-http1). Share one agent across tasks: connections to the same host and port go back to its pool once their responses have been read to the end.

```swift
import HTTPClient

let agent = Agent()
let response = try await agent.get("http://127.0.0.1:8080/hello")
print(response.status)                        // 200 OK
let text = try await response.body.readString()
```

Send a body with ``RequestBody``, and any method or header with ``Agent/send(_:body:)``:

```swift
import HTTP

let created = try await agent.post("http://127.0.0.1:8080/items", body: .text(#"{"name":"a"}"#, contentType: "application/json"))

var head = RequestHead(method: .put, uri: try URI("http://127.0.0.1:8080/items/1"))
_ = head.headers.insert(try HeaderValue("Bearer token"), for: .authorization)
let replaced = try await agent.send(head, body: .bytes(payload))
```

### Bounded by default

Everything the server controls has a limit (RFC-0056 D4):

- The response head is limited by ``Config/maxResponseHeaderSize`` (64 KiB).
- ``ResponseBody/readAll(limit:)`` stops at 10 MiB unless told otherwise, and throws ``ClientError/bodyTooLarge(limit:)``.
- Compressed bodies are decoded under the same limit, by decoders that stop as soon as it is passed, so a few kilobytes of gzip can't expand into gigabytes of memory.
- Redirects stop after ``Config/maxRedirects`` (10).

Timeouts are off by default, as in ureq; set them in ``Config/timeouts``.

### What it doesn't do

`https` runs over TLS 1.3 from swift-tls. By default it checks certificates against the Mozilla root store; ``Config/tls`` changes that. There is no TLS 1.2, and there are no client certificates, proxies, cookies or middleware. See RFC-0056 D5 and RFC-0060.

## Topics

### Sending requests

- ``Agent``
- ``RequestBody``
- ``Config``
- ``Config/Timeouts``

### Responses

- ``ClientResponse``
- ``ResponseBody``

### Errors

- ``ClientError``
- ``TimeoutPhase``
