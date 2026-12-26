// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

/// Idle keep-alive connections, ported from ureq's `pool.rs`.
///
/// A connection goes back only after its response was read to the end with
/// no bytes left over and no reason to close (ureq's
/// `no_reuse_with_unconsumed_input`, `no_reuse_before_the_whole_body_is_read`).
/// Limits: ``Config/maxIdleConnections`` in total,
/// ``Config/maxIdleConnectionsPerHost`` per key, and ``Config/maxIdleAge``.
/// The oldest connection goes first.
final class Pool: Sendable {
    private struct State {
        /// Per key, oldest first.
        var idle: [PoolKey: [Connection]] = [:]
        var count = 0
    }

    private let state = Lock(State())
    private let maxIdle: Int
    private let maxPerHost: Int
    private let maxAge: Duration

    init(maxIdle: Int, maxPerHost: Int, maxAge: Duration) {
        self.maxIdle = maxIdle
        self.maxPerHost = maxPerHost
        self.maxAge = maxAge
    }

    /// The most recently returned live connection for `key`, if any.
    ///
    /// Connections for a key are kept oldest first, so once the newest is too
    /// old, all of them are, and they are closed together.
    func take(_ key: PoolKey) -> Connection? {
        let now = ContinuousClock.now
        var expired: [Connection] = []
        let found: Connection? = state.withLock { state in
            guard var list = state.idle[key], let newest = list.last else { return nil }
            if now - newest.idleSince >= maxAge {
                expired = list
                state.count -= list.count
                state.idle[key] = nil
                return nil
            }
            list.removeLast()
            state.count -= 1
            state.idle[key] = list.isEmpty ? nil : list
            return newest
        }
        for conn in expired { conn.close() }
        return found
    }

    /// Returns a connection for reuse, evicting the oldest past the limits.
    func put(_ conn: Connection) {
        conn.idleSince = .now
        conn.uses += 1
        var evicted: [Connection] = []
        state.withLock { state in
            var list = state.idle[conn.key] ?? []
            list.append(conn)
            state.count += 1
            while list.count > maxPerHost {
                evicted.append(list.removeFirst())
                state.count -= 1
            }
            state.idle[conn.key] = list.isEmpty ? nil : list
            while state.count > maxIdle {
                // The oldest connection of all is the first of some key's list.
                guard let (key, _) = state.idle.min(by: { $0.value[0].idleSince < $1.value[0].idleSince }) else { break }
                var oldest = state.idle[key]!
                evicted.append(oldest.removeFirst())
                state.count -= 1
                state.idle[key] = oldest.isEmpty ? nil : oldest
            }
        }
        for c in evicted { c.close() }
    }

    /// How many idle connections there are, for `key` or in total.
    func idleCount(_ key: PoolKey? = nil) -> Int {
        state.withLock { state in
            guard let key else { return state.count }
            return state.idle[key]?.count ?? 0
        }
    }

    /// Closes every idle connection.
    func closeAll() {
        let all = state.withLock { state in
            defer {
                state.idle.removeAll()
                state.count = 0
            }
            return state.idle.values.flatMap { $0 }
        }
        for c in all { c.close() }
    }
}
