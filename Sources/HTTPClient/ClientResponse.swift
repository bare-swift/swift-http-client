// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import ContentEncoding
import Synchronization
import HTTP
import HTTP1
import Net

/// A response: its head, the URI that produced it, and its body.
public final class ClientResponse: Sendable {
    /// Status, version and headers. When the client decoded the body, the
    /// `Content-Encoding` and `Content-Length` headers are removed.
    public let head: ResponseHead
    /// The URI of the request that produced this response, after redirects.
    public let uri: URI
    /// Every URI of the redirect chain, the first request's included, when
    /// ``Config/saveRedirectHistory`` is on; otherwise `nil`.
    public let redirectHistory: [URI]?
    /// The body. Read it to the end so the connection can be reused.
    public let body: ResponseBody

    init(head: ResponseHead, uri: URI, redirectHistory: [URI]?, body: ResponseBody) {
        self.head = head
        self.uri = uri
        self.redirectHistory = redirectHistory
        self.body = body
    }

    /// The status code.
    public var status: StatusCode { head.status }

    /// The headers.
    public var headers: HeaderMap<HeaderValue> { head.headers }
}

/// A response body, read from the connection as it is asked for.
///
/// Reading it to the end returns the connection to the agent's pool. A body
/// that is not read to the end closes its connection when it is released.
///
/// One task reads a body at a time; a second concurrent reader gets
/// ``ClientError/net(_:)`` with `NetError.concurrentAccess`.
public final class ResponseBody: @unchecked Sendable {
    /// 10 MiB, the default for ``readAll(limit:)``, as ureq's `MAX_BODY_SIZE`.
    public static let defaultLimit = 10 * 1024 * 1024

    struct Wire: ~Copyable {
        let conn: Connection
        var call: Call<CallState.RecvBody>
        let pool: Pool?
        let deadlines: Deadlines
        let recvBodyTimeout: Duration?
        var recvBodyDeadline: ContinuousClock.Instant?
        /// The `Content-Encoding` to undo, if the client asked for compression.
        let contentEncoding: String?
        var decoder: ContentEncoding.Streaming.Decoder?
        var raw = 0
    }

    // An atomic flag, not a lock: one compare-exchange per read, and nothing
    // to allocate per response. TSan sees atomics, unlike Mutex's futexes.
    private let busy = Atomic<Bool>(false)
    // Only touched by the task that holds `busy`.
    private var wire: Wire?
    private var buffered: Bytes?

    init(wire: consuming Wire) {
        self.wire = consume wire
    }

    init(bytes: Bytes) {
        self.wire = nil
        self.buffered = bytes.isEmpty ? nil : bytes
    }

    deinit {
        if let w = wire.take() { w.conn.close() }
    }

    /// The next piece of the body, or `nil` at the end.
    ///
    /// A body the client decompresses comes in one piece, once the whole
    /// encoded body has arrived (swift-content-encoding's streaming decoder
    /// returns its output at `finish()`), and is limited to
    /// ``defaultLimit`` decoded bytes.
    public func read() async throws(ClientError) -> Bytes? {
        var out: [UInt8] = []
        while try await read(into: &out, limit: Self.defaultLimit, all: false) {
            if !out.isEmpty { return Bytes(out) }
        }
        return nil
    }

    /// The whole body, refusing more than `limit` bytes after decoding.
    ///
    /// - Throws: ``ClientError/bodyTooLarge(limit:)`` past `limit`. The
    ///   connection is closed, not reused.
    public func readAll(limit: Int = ResponseBody.defaultLimit) async throws(ClientError) -> Bytes {
        var out: [UInt8] = []
        _ = try await read(into: &out, limit: limit, all: true)
        return Bytes(out)
    }

    /// The whole body as UTF-8 text, invalid sequences replaced.
    public func readString(limit: Int = ResponseBody.defaultLimit) async throws(ClientError) -> String {
        var out: [UInt8] = []
        _ = try await read(into: &out, limit: limit, all: true)
        return String(decoding: out, as: UTF8.self)
    }

    /// Stops reading and closes the connection.
    public func close() {
        guard busy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else { return }
        if let w = wire.take() { w.conn.close() }
        buffered = nil
        busy.store(false, ordering: .releasing)
    }

    /// Appends the next piece (or, with `all`, the rest) of the body to
    /// `out`. Returns false if the body had already ended.
    func read(into out: inout [UInt8], limit: Int, all: Bool) async throws(ClientError) -> Bool {
        guard busy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            throw .net(.concurrentAccess)
        }
        defer { busy.store(false, ordering: .releasing) }

        if let b = buffered {
            buffered = nil
            if b.count > limit { throw .bodyTooLarge(limit: limit) }
            out.append(contentsOf: b.storage)
            return true
        }
        guard var w = wire.take() else { return false }
        do {
            let done = try await Self.step(&w, into: &out, limit: limit, all: all)
            if done {
                Self.finish(w)
            } else {
                wire = consume w
            }
            return true
        } catch {
            w.conn.close()
            throw error
        }
    }

    /// Reads until there is something to return (or, with `all`, until the
    /// body ends). Returns whether the body ended.
    private static func step(
        _ w: inout Wire, into out: inout [UInt8], limit: Int, all: Bool
    ) async throws(ClientError) -> Bool {
        if w.recvBodyDeadline == nil, let t = w.recvBodyTimeout { w.recvBodyDeadline = .now + t }
        if let coding = w.contentEncoding, w.decoder == nil {
            do {
                w.decoder = try ContentEncoding.Streaming.Decoder(contentEncoding: coding, maxOutput: limit)
            } catch {
                throw decodeError(error, limit: limit)
            }
        }
        let decoding = w.decoder != nil
        // Compressed input can be a little larger than its output.
        let rawLimit = limit > Int.max / 2 ? Int.max : limit + limit / 8 + 4096
        let start = out.count
        var encoded: [UInt8] = []
        while true {
            let (used, produced): (Int, Int)
            do {
                if decoding {
                    (used, produced) = try w.call.read(w.conn.available, into: &encoded, maxBytes: 65_536)
                } else {
                    (used, produced) = try w.call.read(w.conn.available, into: &out, maxBytes: 65_536)
                }
            } catch {
                throw .http(error)
            }
            w.conn.consume(used)
            let ended = w.call.isEndedChunked || (w.call.canProceed && w.call.bodyMode != .closeDelimited)
            if decoding {
                if produced > 0 {
                    w.raw += produced
                    if w.raw > rawLimit { throw .bodyTooLarge(limit: limit) }
                    w.decoder!.update(Bytes(encoded))
                    encoded.removeAll(keepingCapacity: true)
                }
            } else if out.count - start > limit {
                throw .bodyTooLarge(limit: limit)
            }
            if ended {
                try finishDecoding(&w, into: &out, limit: limit)
                return true
            }
            if !all && out.count > start { return false }
            if used == 0 && produced == 0 {
                let conn = w.conn
                let more = try await run(.recvBody, until: w.recvBodyDeadline, w.deadlines) { () throws(TransportError) in
                    try await conn.fill()
                }
                if !more {
                    guard w.call.bodyMode == .closeDelimited else { throw .connectionClosed }
                    try finishDecoding(&w, into: &out, limit: limit)
                    return true
                }
            }
        }
    }

    private static func finishDecoding(_ w: inout Wire, into out: inout [UInt8], limit: Int) throws(ClientError) {
        guard w.decoder != nil else { return }
        do {
            out.append(contentsOf: try w.decoder!.finish().storage)
        } catch {
            throw decodeError(error, limit: limit)
        }
    }

    static func decodeError(_ error: ContentEncodingError, limit: Int) -> ClientError {
        if case .outputLimitExceeded = error { return .bodyTooLarge(limit: limit) }
        return .decompression("\(error)")
    }

    /// The body is over: return the connection to the pool if it can be reused.
    private static func finish(_ w: consuming Wire) {
        let conn = w.conn
        let pool = w.pool
        guard let next = w.call.proceed() else {
            conn.close()
            return
        }
        let mustClose: Bool
        switch consume next {
        case .cleanup(let c): mustClose = c.mustCloseConnection
        case .redirect(let r): mustClose = r.mustCloseConnection
        }
        if mustClose || conn.hasPending || pool == nil {
            conn.close()
        } else {
            pool!.put(conn)
        }
    }
}
