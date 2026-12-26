// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import Net

/// Where a connection goes: the pool keys on it.
struct PoolKey: Hashable, Sendable {
    /// Lowercased host, as it appears in the URI (brackets kept for IPv6).
    var host: String
    var port: UInt16
}

/// A TCP stream plus the bytes read from it that the state machine has not
/// consumed yet.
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

    private var buffer: [UInt8] = []
    private var start = 0
    private var incoming = Bytes()

    init(stream: TCPStream, key: PoolKey) {
        self.stream = stream
        self.key = key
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
    func fill() async throws(NetError) -> Bool {
        if start > 0 && start * 2 >= buffer.count {
            buffer.removeFirst(start)
            start = 0
        }
        incoming.removeAll(keepingCapacity: true)
        guard try await stream.read(into: &incoming, maxLength: 65_536) > 0 else { return false }
        buffer.append(contentsOf: incoming)
        return true
    }

    func write(_ bytes: [UInt8]) async throws(NetError) {
        if !bytes.isEmpty { try await stream.write(bytes) }
    }

    func close() {
        stream.close()
    }
}
