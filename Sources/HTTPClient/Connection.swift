// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import Net
import TLS

/// Where a connection goes: the pool keys on it.
struct PoolKey: Hashable, Sendable {
    /// Lowercased host, as it appears in the URI (brackets kept for IPv6).
    var host: String
    var port: UInt16
    /// Whether the connection runs TLS (an `https` URI).
    var secure = false
}

/// Why reading or writing a connection failed: the socket, or TLS on top.
enum TransportError: Error {
    case net(NetError)
    case tls(TLSError)

    var clientError: ClientError {
        switch self {
        case .net(let e): ClientError(e)
        case .tls(let e): .tls(e)
        }
    }
}

/// A TCP stream, the TLS session on it for `https`, and the bytes read
/// from it that the state machine has not consumed yet.
///
/// Only one call uses a connection at a time: it is owned by the call while
/// the request runs, then by the response body, then by the pool. That
/// hand-off is what makes the unchecked `Sendable` sound.
final class Connection: @unchecked Sendable {
    let stream: TCPStream
    let key: PoolKey
    /// How many requests this connection has carried before the current one.
    var uses = 0
    /// When it went into the pool.
    var idleSince = ContinuousClock.now

    /// The TLS session, for `https`. `available` holds its plain text.
    private var tls: TLS.ClientConnection?
    private var buffer: [UInt8] = []
    private var start = 0
    private var incoming = Bytes()
    private var outgoing: [UInt8] = []

    init(stream: TCPStream, key: PoolKey, tls: TLS.ClientConnection? = nil) {
        self.stream = stream
        self.key = key
        self.tls = tls
    }

    /// Runs the TLS handshake to completion. Called once, right after
    /// connecting, under the connect timeout.
    func handshake() async throws(TransportError) {
        guard tls != nil else { return }
        while true {
            try await flush()
            if !tls!.isHandshaking { return }
            guard try await readRaw() else {
                do { try tls!.receivedEOF() } catch { throw .tls(error) }
                throw .tls(.unexpectedEOF)
            }
            do { try tls!.process() } catch {
                try? await flush()  // the alert, where the protocol has one
                throw .tls(error)
            }
        }
    }

    /// Reads raw bytes from the socket into `incoming`. Returns false at the
    /// end of the stream.
    private func readRaw() async throws(TransportError) -> Bool {
        incoming.removeAll(keepingCapacity: true)
        do {
            guard try await stream.read(into: &incoming, maxLength: 65_536) > 0 else { return false }
        } catch {
            throw .net(error)
        }
        tls?.feed(incoming)
        return true
    }

    /// Writes whatever TLS has queued: handshake messages, alerts, records.
    private func flush() async throws(TransportError) {
        guard tls != nil, tls!.hasPendingOutput else { return }
        outgoing.removeAll(keepingCapacity: true)
        tls!.write(into: &outgoing)
        do { try await stream.write(outgoing) } catch { throw .net(error) }
    }

    /// The bytes read and not consumed yet.
    var available: ArraySlice<UInt8> { buffer[start...] }

    /// Whether bytes are waiting that no call has consumed.
    var hasPending: Bool { start < buffer.count }

    /// Drops the first `count` available bytes.
    func consume(_ count: Int) {
        start += count
        if start >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        }
    }

    /// Reads more bytes. Returns false at the end of the stream.
    ///
    /// Over TLS, the end of the stream is the server's close_notify. A TCP
    /// close without one throws `TLSError.unexpectedEOF`, since the
    /// data may have been cut short (as in rustls); a response whose length
    /// is known has been read in full by then and is not affected.
    func fill() async throws(TransportError) -> Bool {
        if start > 0 && start * 2 >= buffer.count {
            buffer.removeFirst(start)
            start = 0
        }
        guard tls != nil else {
            guard try await readRaw() else { return false }
            buffer.append(contentsOf: incoming)
            return true
        }
        while true {
            let plain: [UInt8]
            do { plain = try tls!.read() } catch {
                try? await flush()
                throw .tls(error)
            }
            // Key updates and alerts the records called for.
            try await flush()
            if !plain.isEmpty {
                buffer.append(contentsOf: plain)
                return true
            }
            if tls!.hasReceivedCloseNotify { return false }
            guard try await readRaw() else {
                do { try tls!.receivedEOF() } catch { throw .tls(error) }
                return false
            }
        }
    }

    func write(_ bytes: [UInt8]) async throws(TransportError) {
        if bytes.isEmpty { return }
        guard tls != nil else {
            do { try await stream.write(bytes) } catch { throw .net(error) }
            return
        }
        do { try tls!.send(bytes) } catch { throw .tls(error) }
        try await flush()
    }

    func close() {
        stream.close()
    }
}
