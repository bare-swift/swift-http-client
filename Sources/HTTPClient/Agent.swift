// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

import Bytes
import HTTP
import HTTP1
import Net
import TLS
import WebPKI

/// An HTTP/1.1 client with a connection pool: the port of ureq's `Agent`.
///
/// Share one agent across tasks; connections to the same host and port are
/// reused once their responses have been read to the end.
///
/// ```swift
/// let agent = Agent()
/// let response = try await agent.get("http://127.0.0.1:8080/hello")
/// let text = try await response.body.readString()
/// ```
///
/// `https` URIs run over TLS 1.3 (swift-tls), checked against
/// ``Config/tls``: by default the Mozilla root store.
public final class Agent: Sendable {
    /// The configuration the agent was made with.
    public let config: Config
    let pool: Pool
    /// The configured default headers, parsed once.
    private let defaults: [(HeaderName, HeaderValue)]
    private let acceptEncoding: HeaderValue?
    /// ``Config/tls`` with ALPN set to `http/1.1`.
    private let tls: TLS.ClientConfig

    /// An agent with `config`.
    public init(config: Config = Config()) {
        self.config = config
        var tls = config.tls
        tls.alpnProtocols = [Array("http/1.1".utf8)]
        self.tls = tls
        self.pool = Pool(
            maxIdle: max(0, config.maxIdleConnections),
            maxPerHost: max(0, config.maxIdleConnectionsPerHost),
            maxAge: config.maxIdleAge)
        var defaults: [(HeaderName, HeaderValue)] = []
        if let v = config.userAgent.flatMap({ try? HeaderValue($0) }) { defaults.append((.userAgent, v)) }
        if let v = config.accept.flatMap({ try? HeaderValue($0) }) { defaults.append((.accept, v)) }
        self.defaults = defaults
        self.acceptEncoding = config.acceptEncoding.flatMap { try? HeaderValue($0) }
    }

    deinit {
        pool.closeAll()
    }

    /// Sends `GET uri`.
    public func get(_ uri: String) async throws(ClientError) -> ClientResponse {
        try await send(RequestHead(method: .get, uri: try parse(uri)))
    }

    /// Sends `HEAD uri`.
    public func head(_ uri: String) async throws(ClientError) -> ClientResponse {
        try await send(RequestHead(method: .head, uri: try parse(uri)))
    }

    /// Sends `DELETE uri`.
    public func delete(_ uri: String) async throws(ClientError) -> ClientResponse {
        try await send(RequestHead(method: .delete, uri: try parse(uri)))
    }

    /// Sends `POST uri` with `body`.
    public func post(_ uri: String, body: RequestBody) async throws(ClientError) -> ClientResponse {
        try await send(RequestHead(method: .post, uri: try parse(uri)), body: body)
    }

    /// Sends `PUT uri` with `body`.
    public func put(_ uri: String, body: RequestBody) async throws(ClientError) -> ClientResponse {
        try await send(RequestHead(method: .put, uri: try parse(uri)), body: body)
    }

    /// Sends `PATCH uri` with `body`.
    public func patch(_ uri: String, body: RequestBody) async throws(ClientError) -> ClientResponse {
        try await send(RequestHead(method: .patch, uri: try parse(uri)), body: body)
    }

    /// Closes the idle connections in the pool.
    public func closeIdleConnections() {
        pool.closeAll()
    }

    private func parse(_ string: String) throws(ClientError) -> URI {
        do {
            return try URI(string)
        } catch {
            throw .badURI("\(string): \(error)")
        }
    }

    /// Sends `request` with `body`, following redirects as configured, and
    /// returns once the response head has arrived.
    ///
    /// Headers the request doesn't set are filled in from ``Config``:
    /// `User-Agent`, `Accept` and `Accept-Encoding`; `Host` and the body's
    /// framing come from the URI and `body`.
    public func send(_ request: RequestHead, body: RequestBody = .empty) async throws(ClientError) -> ClientResponse {
        let global = config.timeouts.deadline(.global)
        var request = request
        let decode = addDefaultHeaders(&request, body)
        var body = body
        var history: [URI]? = config.saveRedirectHistory ? [request.uri] : nil
        var redirects = 0

        while true {
            let deadlines = Deadlines(global: global, perCall: config.timeouts.deadline(.perCall))
            let follow = config.maxRedirects > 0
            let outcome = try await exchange(request, body, deadlines, decode: decode, followRedirects: follow)
            switch consume outcome {
            case .response(let head, let bodyValue):
                return try finish(head, bodyValue, uri: request.uri, history: history)
            case .redirect(let head, let next, let drained):
                guard let next else {
                    // Not followable (a 307 or 308 for a method with a body).
                    return try finish(head, .buffered(drained), uri: request.uri, history: history)
                }
                if redirects >= config.maxRedirects {
                    if config.maxRedirectsWillError { throw .tooManyRedirects }
                    return try finish(head, .buffered(drained), uri: request.uri, history: history)
                }
                redirects += 1
                history?.append(next.uri)
                if next.method != request.method || next.method == .get || next.method == .head {
                    body = .empty
                }
                request = next
            }
        }
    }

    private enum BodyValue: ~Copyable {
        case wire(ResponseBody.Wire)
        case buffered(Bytes)
        case none
    }

    private enum Outcome: ~Copyable {
        case response(ResponseHead, BodyValue)
        /// A redirect whose body has been read. `next` is `nil` when it must
        /// not be followed automatically.
        case redirect(ResponseHead, next: RequestHead?, drained: Bytes)
    }

    private func finish(
        _ head: ResponseHead, _ value: consuming BodyValue, uri: URI, history: [URI]?
    ) throws(ClientError) -> ClientResponse {
        let body: ResponseBody
        switch consume value {
        case .wire(let w): body = ResponseBody(wire: w)
        case .buffered(let b): body = ResponseBody(bytes: b)
        case .none: body = ResponseBody(bytes: Bytes())
        }
        if config.httpStatusAsError && head.status.code >= 400 {
            body.close()
            throw .status(Int(head.status.code))
        }
        return ClientResponse(head: head, uri: uri, redirectHistory: history, body: body)
    }

    /// Fills in the configured default headers. Returns whether the client
    /// asked for compression, and so should undo it.
    private func addDefaultHeaders(_ request: inout RequestHead, _ body: RequestBody) -> Bool {
        for (name, value) in defaults where !request.headers.contains(name) {
            _ = request.headers.insert(value, for: name)
        }
        if let type = body.contentType, !request.headers.contains(.contentType), let v = try? HeaderValue(type) {
            _ = request.headers.insert(v, for: .contentType)
        }
        guard let acceptEncoding, !request.headers.contains(.acceptEncoding) else { return false }
        _ = request.headers.insert(acceptEncoding, for: .acceptEncoding)
        return true
    }

    // MARK: - One request and response

    private func exchange(
        _ request: RequestHead, _ body: RequestBody, _ deadlines: Deadlines, decode: Bool, followRedirects: Bool
    ) async throws(ClientError) -> Outcome {
        guard let scheme = request.uri.scheme else { throw .badURI("\(request.uri): no scheme") }
        guard scheme == .http || scheme == .https else {
            throw .badURI("\(request.uri): scheme \(scheme) is not http or https")
        }
        guard let host = request.uri.host, !host.isEmpty else { throw .badURI("\(request.uri): no host") }
        let secure = scheme == .https
        let key = PoolKey(host: asciiLowercased(host), port: request.uri.port ?? (secure ? 443 : 80), secure: secure)

        var attempt = 0
        while true {
            attempt += 1
            var reused = false
            let conn: Connection
            if let pooled = pool.take(key) {
                conn = pooled
                reused = true
            } else {
                conn = try await connect(key, deadlines)
            }
            do {
                return try await exchange(on: conn, request, body, deadlines, decode: decode, followRedirects: followRedirects)
            } catch let failure {
                conn.close()
                // ureq retries once when a pooled connection turns out to be
                // closed before any of the response arrived.
                if reused && attempt == 1 && failure.beforeResponse && body.isReplayable { continue }
                throw failure.error
            }
        }
    }

    private func connect(_ key: PoolKey, _ deadlines: Deadlines) async throws(ClientError) -> Connection {
        // The TLS session first, so a host that is no TLS server name fails
        // before any I/O.
        var session: TLS.ClientConnection?
        if key.secure {
            // SNI and certificate checks use the host without IPv6 brackets.
            var name = Substring(key.host)
            if name.hasPrefix("[") && name.hasSuffix("]") { name = name.dropFirst().dropLast() }
            let serverName: ServerName
            do { serverName = try ServerName(String(name)) } catch {
                throw .badURI("\(key.host): not a valid TLS server name")
            }
            do { session = try TLS.ClientConnection(config: tls, serverName: serverName) } catch { throw .tls(error) }
        }
        let family = config.ipFamily
        let resolveDeadline = config.timeouts.deadline(.resolve)
        let addresses = try await run(.resolve, until: resolveDeadline, deadlines) { () throws(NetError) in
            try await SocketAddress.resolve(host: key.host, port: key.port, family: family)
        }
        var last = ClientError.hostNotFound(key.host)
        for address in addresses {
            do throws(ClientError) {
                let connectDeadline = config.timeouts.deadline(.connect)
                let stream = try await run(.connect, until: connectDeadline, deadlines) {
                    () throws(NetError) in try await TCPStream.connect(to: address)
                }
                if config.noDelay { try? stream.setNoDelay(true) }
                let conn = Connection(stream: stream, key: key, tls: session)
                if session != nil {
                    // The handshake counts against the connect timeout, as in ureq.
                    do throws(ClientError) {
                        try await run(.connect, until: connectDeadline, deadlines) { () throws(TransportError) in
                            try await conn.handshake()
                        }
                    } catch {
                        conn.close()
                        throw error
                    }
                }
                return conn
            } catch {
                if case .cancelled = error { throw error }
                // The server answered and TLS failed: another address of the
                // same host won't do better.
                if case .tls = error { throw error }
                if case .timeout(let phase) = error, phase != .connect { throw error }
                last = error
            }
        }
        throw last
    }

    /// The failure of an exchange, and whether it happened before any of the
    /// response was read (so a stale pooled connection can be retried).
    private struct Failure: Error {
        var error: ClientError
        var beforeResponse: Bool
    }

    private func exchange(
        on conn: Connection, _ request: RequestHead, _ body: RequestBody, _ deadlines: Deadlines,
        decode: Bool, followRedirects: Bool
    ) async throws(Failure) -> Outcome {
        var beforeResponse = true
        func fail(_ e: ClientError) -> Failure { Failure(error: e, beforeResponse: beforeResponse) }
        func http(_ e: HTTP1Error) -> Failure { Failure(error: .http(e), beforeResponse: false) }

        var request = request
        frame(&request, body)
        var prepare = Call(request: request, config: ClientConfig(maxHeadBytes: config.maxResponseHeaderSize))
        prepare.allowNonStandardMethods(config.allowNonStandardMethods)
        if !body.isEmpty && !needsBody(request.method) { prepare.forceSendBody() }

        // 1. The request head, with a small buffered body in the same write.
        var send = prepare.proceed()
        var output: [UInt8] = []
        do {
            _ = try send.write(into: &output)
        } catch {
            throw http(error)
        }
        let next: SendRequestResult?
        do { next = try send.proceed() } catch { throw http(error) }
        var recv: Call<CallState.RecvResponse>
        do throws(ClientError) {
            switch consume next {
            case .sendBody(var s)?:
                if case .bytes(let b) = body.kind, b.count <= 16 * 1024 {
                    try encode(b, &s, &output)
                    try await write(conn, output, .sendRequest, deadlines)
                } else {
                    try await write(conn, output, .sendRequest, deadlines)
                    try await sendBody(body, &s, conn, deadlines)
                }
                guard let r = s.proceed() else { throw ClientError.requestBody("body not finished") }
                recv = r
            case .await100(var a)?:
                try await write(conn, output, .sendRequest, deadlines)
                let gotFinal = try await await100(&a, conn, deadlines)
                switch a.proceed() {
                case .sendBody(var s):
                    // A final response sets the call to send no body, so
                    // this is the 100 Continue (or the wait ran out).
                    _ = gotFinal
                    try await sendBody(body, &s, conn, deadlines)
                    guard let r = s.proceed() else { throw ClientError.requestBody("body not finished") }
                    recv = r
                case .recvResponse(let r):
                    recv = r
                }
            case .recvResponse(let r)?:
                try await write(conn, output, .sendRequest, deadlines)
                recv = r
            case nil:
                throw ClientError.http(.outputOverflow)
            }
        } catch {
            throw fail(error)
        }

        // 2. The response head. 1xx responses are consumed by the call.
        let recvDeadline = config.timeouts.deadline(.recvResponse)
        var head: ResponseHead
        while true {
            let used: Int
            let response: ResponseHead?
            do {
                (used, response) = try recv.tryResponse(conn.available, allowPartialRedirect: false)
            } catch {
                throw http(error)
            }
            if used > 0 { beforeResponse = false }
            conn.consume(used)
            if let response {
                head = response
                break
            }
            if used == 0 {
                let more: Bool
                do {
                    more = try await run(.recvResponse, until: recvDeadline, deadlines) { () throws(TransportError) in
                        try await conn.fill()
                    }
                } catch {
                    if case .net(let n) = error, isReset(n) { throw fail(.connectionClosed) }
                    throw fail(error)
                }
                if !more { throw fail(.connectionClosed) }
                beforeResponse = false
            }
        }
        beforeResponse = false

        // 3. Redirect, body or nothing.
        guard let after = recv.proceed() else { throw fail(.connectionClosed) }
        let isRedirect = followRedirects && head.status.isRedirection && head.headers.contains(.location)
        let contentEncoding = decode && !isRedirect ? decodableEncoding(head) : nil
        if contentEncoding != nil {
            _ = head.headers.removeValues(for: .contentEncoding)
            _ = head.headers.removeValues(for: .contentLength)
        }
        switch consume after {
        case .recvBody(let call):
            if isRedirect {
                // Read a redirect's body so the connection can be reused.
                let (drained, next) = try await drainRedirect(conn, call, deadlines)
                return .redirect(head, next: next, drained: drained)
            }
            let wire = ResponseBody.Wire(
                conn: conn, call: call, pool: config.maxIdleConnections > 0 ? pool : nil, deadlines: deadlines,
                recvBodyTimeout: config.timeouts.recvBody, recvBodyDeadline: nil,
                contentEncoding: contentEncoding, decoder: nil)
            return .response(head, .wire(wire))
        case .redirect(var r):
            let mustClose = r.mustCloseConnection
            var nextRequest: RequestHead?
            if isRedirect {
                do {
                    if let c = try r.asNewCall(config.redirectAuthHeaders) { nextRequest = requestHead(c) }
                } catch {
                    throw http(error)
                }
            }
            release(conn, mustClose: mustClose)
            if isRedirect { return .redirect(head, next: nextRequest, drained: Bytes()) }
            return .response(head, .none)
        case .cleanup(let c):
            release(conn, mustClose: c.mustCloseConnection)
            return .response(head, .none)
        }
    }

    /// The most of a redirect's body the client reads before giving up on it.
    static let maxRedirectBody = 1024 * 1024

    /// Reads a redirect's body to the end, then builds the request that
    /// follows it and hands the connection back.
    private func drainRedirect(
        _ conn: Connection, _ call: consuming Call<CallState.RecvBody>, _ deadlines: Deadlines
    ) async throws(Failure) -> (Bytes, RequestHead?) {
        func fail(_ e: ClientError) -> Failure { Failure(error: e, beforeResponse: false) }
        var call = call
        var out: [UInt8] = []
        let deadline = config.timeouts.deadline(.recvBody)
        while true {
            let used: Int
            let produced: Int
            do { (used, produced) = try call.read(conn.available, into: &out) } catch { throw fail(.http(error)) }
            conn.consume(used)
            if out.count > Self.maxRedirectBody { throw fail(.bodyTooLarge(limit: Self.maxRedirectBody)) }
            if call.isEndedChunked || (call.canProceed && call.bodyMode != .closeDelimited) { break }
            if used == 0 && produced == 0 {
                let more: Bool
                do {
                    more = try await run(.recvBody, until: deadline, deadlines) { () throws(TransportError) in
                        try await conn.fill()
                    }
                } catch {
                    throw fail(error)
                }
                if !more {
                    if call.bodyMode == .closeDelimited { break }
                    throw fail(.connectionClosed)
                }
            }
        }
        guard let after = call.proceed() else { throw fail(.connectionClosed) }
        switch consume after {
        case .redirect(var r):
            let mustClose = r.mustCloseConnection
            var next: RequestHead?
            do {
                if let c = try r.asNewCall(config.redirectAuthHeaders) { next = requestHead(c) }
            } catch {
                throw fail(.http(error))
            }
            release(conn, mustClose: mustClose)
            return (Bytes(out), next)
        case .cleanup(let c):
            release(conn, mustClose: c.mustCloseConnection)
            return (Bytes(out), nil)
        }
    }

    private func release(_ conn: Connection, mustClose: Bool) {
        if mustClose || conn.hasPending || config.maxIdleConnections == 0 {
            conn.close()
        } else {
            pool.put(conn)
        }
    }

    /// Sets `Content-Length` (or chunked coding) for the body, unless the
    /// request already frames it.
    private func frame(_ request: inout RequestHead, _ body: RequestBody) {
        if request.headers.contains(.contentLength) || request.headers.contains(.transferEncoding) { return }
        let length: Int?
        switch body.kind {
        case .empty: length = needsBody(request.method) ? 0 : nil
        case .bytes(let b): length = b.isEmpty && !needsBody(request.method) ? nil : b.count
        case .stream(let l, _): length = l
        }
        if let length {
            _ = request.headers.insert(HeaderValue(length), for: .contentLength)
        } else if case .stream = body.kind {
            _ = request.headers.insert(HeaderValue(static: "chunked"), for: .transferEncoding)
        }
    }

    private func encode(_ bytes: Bytes, _ send: inout Call<CallState.SendBody>, _ output: inout [UInt8]) throws(ClientError) {
        do {
            var input = bytes.storage[...]
            while !input.isEmpty {
                let (used, _) = try send.write(ArraySlice(input), into: &output)
                input = input.dropFirst(used)
            }
            _ = try send.write([], into: &output)
        } catch {
            throw .http(error)
        }
    }

    private func write(_ conn: Connection, _ bytes: [UInt8], _ phase: TimeoutPhase, _ deadlines: Deadlines) async throws(ClientError) {
        try await run(phase, until: config.timeouts.deadline(phase), deadlines) { () throws(TransportError) in
            try await conn.write(bytes)
        }
    }

    private func sendBody(
        _ body: RequestBody, _ send: inout Call<CallState.SendBody>, _ conn: Connection, _ deadlines: Deadlines
    ) async throws(ClientError) {
        let deadline = config.timeouts.deadline(.sendBody)
        var output: [UInt8] = []
        func flush(_ output: inout [UInt8]) async throws(ClientError) {
            let bytes = output
            output.removeAll(keepingCapacity: true)
            try await run(.sendBody, until: deadline, deadlines) { () throws(TransportError) in
                try await conn.write(bytes)
            }
        }
        func put(_ piece: ArraySlice<UInt8>, _ output: inout [UInt8]) async throws(ClientError) {
            var input = piece
            while !input.isEmpty {
                let used: Int
                do { (used, _) = try send.write(input, into: &output) } catch { throw .http(error) }
                input = input.dropFirst(used)
                if output.count >= 65_536 { try await flush(&output) }
            }
        }
        switch body.kind {
        case .empty:
            break
        case .bytes(let b):
            var i = b.storage.startIndex
            while i < b.storage.endIndex {
                let end = min(i + 65_536, b.storage.endIndex)
                try await put(ArraySlice(b.storage[i..<end]), &output)
                i = end
            }
        case .stream(let length, let next):
            var sent = 0
            while true {
                let piece: Bytes?
                do { piece = try await next() } catch { throw .requestBody("\(error)") }
                guard let piece else { break }
                sent += piece.count
                if let length, sent > length { throw .requestBody("stream produced more than \(length) bytes") }
                try await put(ArraySlice(piece.storage), &output)
            }
            if let length, sent != length { throw .requestBody("stream produced \(sent) of \(length) bytes") }
        }
        do { _ = try send.write([], into: &output) } catch { throw .http(error) }
        try await flush(&output)
    }

    /// Waits for `100 Continue`. Returns true if a final response came instead.
    private func await100(_ a: inout Call<CallState.Await100>, _ conn: Connection, _ deadlines: Deadlines) async throws(ClientError) -> Bool {
        let deadline = config.timeouts.deadline(.await100)
        while a.canKeepAwait100 {
            let used: Int
            do { used = try a.tryRead100(conn.available) } catch { throw .http(error) }
            if used > 0 {
                conn.consume(used)
                return false
            }
            if !a.canKeepAwait100 { return true }
            do throws(ClientError) {
                let more = try await run(.await100, until: deadline, deadlines) { () throws(TransportError) in
                    try await conn.fill()
                }
                if !more { throw ClientError.connectionClosed }
            } catch {
                // ureq sends the body anyway when the server stays silent.
                if case .timeout(.await100) = error { return false }
                throw error
            }
        }
        return false
    }

    /// The `Content-Encoding` to undo, or `nil` when there is none or the
    /// response has no body to decode.
    private func decodableEncoding(_ head: ResponseHead) -> String? {
        let values = head.headers.values(for: .contentEncoding).compactMap { try? $0.string() }
        guard !values.isEmpty else { return nil }
        let joined = values.joined(separator: ", ")
        let codings = joined.split(separator: ",").map { asciiLowercased(String($0).trimmingASCIISpaces) }
        if codings.allSatisfy({ $0.isEmpty || $0 == "identity" }) { return nil }
        return joined
    }
}

private func requestHead(_ call: borrowing Call<CallState.Prepare>) -> RequestHead {
    RequestHead(method: call.method, uri: call.uri, version: call.version, headers: call.headers)
}

/// The methods that carry a body (ureq-proto's `need_request_body`).
private func needsBody(_ method: Method) -> Bool {
    method == .post || method == .put || method == .patch
}

private func isReset(_ error: NetError) -> Bool {
    guard let e = error.errno else { return false }
    return e == ECONNRESET || e == EPIPE
}

func asciiLowercased(_ s: String) -> String {
    String(decoding: s.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }, as: UTF8.self)
}

extension String {
    var trimmingASCIISpaces: String {
        var u = Substring(self)
        while let f = u.first, f == " " || f == "\t" { u.removeFirst() }
        while let l = u.last, l == " " || l == "\t" { u.removeLast() }
        return String(u)
    }
}
