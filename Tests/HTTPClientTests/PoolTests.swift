// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import HTTP
import Net
import Testing
@testable import HTTPClient

/// ureq 3.6.0 `src/pool.rs` tests, and RFC-0056 D7's pool cases.
@Suite("Connection pool")
struct PoolTests {
    @Test("reuse_after_reading_exactly_content_length")
    func reuseAfterFullRead() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "12345"), as: UTF8.self))
        let agent = Agent()
        for _ in 0..<3 { #expect(try await agent.get(server.url).body.readString() == "12345") }
        #expect(server.connections == 1)
        #expect(server.requests.map(\.connection) == [0, 0, 0])
    }

    @Test("no_reuse_before_the_whole_body_is_read")
    func noReusePartial() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, _ in
                // Head and part of the body, then the rest later.
                try? await stream.write(Array("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n12345".utf8))
                try? await Task.sleep(for: .milliseconds(200))
                try? await stream.write(Array("67890".utf8))
            }
        }
        let agent = Agent()
        let first = try await agent.get(server.url)
        _ = try await first.body.read()
        first.body.close()
        _ = try await agent.get(server.url).body.readAll()
        #expect(server.connections == 2)
    }

    @Test("a body that is dropped unread closes its connection")
    func droppedBody() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "12345"), as: UTF8.self))
        let agent = Agent()
        do { _ = try await agent.get(server.url) }
        _ = try await agent.get(server.url).body.readAll()
        #expect(server.connections == 2)
        #expect(agent.pool.idleCount() == 1)
    }

    @Test("no_reuse_with_unconsumed_input: bytes after the response")
    func noReuseLeftover() async throws {
        let server = try TestServer { _, _ in .bytes(response("200 OK", "ok") + Array("junk".utf8)) }
        let agent = Agent()
        _ = try await agent.get(server.url).body.readAll()
        #expect(agent.pool.idleCount() == 0)
    }

    @Test("Connection: close and HTTP/1.0 responses are not reused")
    func noReuseClose() async throws {
        let server = try TestServer { _, i in
            i == 0
                ? .bytes(response("200 OK", "a", headers: ["Connection: close"]), close: true)
                : .bytes(Array("HTTP/1.0 200 OK\r\nContent-Length: 1\r\n\r\nb".utf8), close: true)
        }
        let agent = Agent()
        _ = try await agent.get(server.url).body.readAll()
        #expect(agent.pool.idleCount() == 0)
        _ = try await agent.get(server.url).body.readAll()
        #expect(agent.pool.idleCount() == 0)
        #expect(server.connections == 2)
    }

    @Test("close_delimited_body: no reuse after a body that ends at close")
    func closeDelimited() async throws {
        let server = try TestServer { _, _ in .bytes(Array("HTTP/1.1 200 OK\r\n\r\nbody".utf8), close: true) }
        let agent = Agent()
        #expect(try await agent.get(server.url).body.readString() == "body")
        #expect(agent.pool.idleCount() == 0)
    }

    @Test("per-host and total idle limits evict the oldest")
    func limits() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "x"), as: UTF8.self))
        var config = Config()
        config.maxIdleConnectionsPerHost = 2
        config.maxIdleConnections = 3
        let agent = Agent(config: config)
        // Four responses held open at once need four connections.
        var held: [ClientResponse] = []
        for _ in 0..<4 { held.append(try await agent.get(server.url)) }
        for r in held { _ = try await r.body.readAll() }
        #expect(server.connections == 4)
        #expect(agent.pool.idleCount() == 2)

        let other = try TestServer(always: String(decoding: response("200 OK", "y"), as: UTF8.self))
        held = []
        for _ in 0..<2 { held.append(try await agent.get(other.url)) }
        for r in held { _ = try await r.body.readAll() }
        #expect(agent.pool.idleCount() == 3)
    }

    @Test("maxIdleConnections 0 turns pooling off")
    func poolingOff() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "x"), as: UTF8.self))
        var config = Config()
        config.maxIdleConnections = 0
        let agent = Agent(config: config)
        for _ in 0..<3 { _ = try await agent.get(server.url).body.readAll() }
        #expect(server.connections == 3)
    }

    @Test("idle connections older than maxIdleAge are not reused")
    func idleAge() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "x"), as: UTF8.self))
        var config = Config()
        config.maxIdleAge = .milliseconds(50)
        let agent = Agent(config: config)
        _ = try await agent.get(server.url).body.readAll()
        try await Task.sleep(for: .milliseconds(100))
        _ = try await agent.get(server.url).body.readAll()
        #expect(server.connections == 2)
    }

    @Test("a pooled connection the server closed is retried on a new one")
    func staleRetry() async throws {
        // No Connection: close, but the server hangs up after each response.
        let server = try TestServer { _, _ in .bytes(response("200 OK", "fresh"), close: true) }
        let agent = Agent()
        _ = try await agent.get(server.url).body.readAll()
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await agent.get(server.url).body.readString() == "fresh")
        #expect(server.connections == 2)
    }

    @Test("poolkey: host case and default port share a key")
    func poolKey() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "x"), as: UTF8.self))
        let agent = Agent()
        _ = try await agent.get("http://localhost:\(server.port)/").body.readAll()
        _ = try await agent.get("http://LOCALHOST:\(server.port)/").body.readAll()
        #expect(server.connections == 1)
    }
}
