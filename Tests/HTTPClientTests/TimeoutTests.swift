// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import HTTP
import Net
import Testing
@testable import HTTPClient

/// RFC-0056 D3 timeouts, after ureq 3.6.0 `src/io_timeout_tests.rs`.
@Suite("Timeouts")
struct TimeoutTests {
    static func agent(_ timeouts: Config.Timeouts) -> Agent {
        var config = Config()
        config.timeouts = timeouts
        return Agent(config: config)
    }

    @Test("a server that never answers: recvResponse")
    func recvResponse() async throws {
        let server = try TestServer { _, _ in .silence }
        await #expect(throws: ClientError.timeout(.recvResponse)) {
            _ = try await Self.agent(.init(recvResponse: .milliseconds(100))).get(server.url)
        }
    }

    @Test("the tightest deadline is the one reported: global, then perCall")
    func tightest() async throws {
        let server = try TestServer { _, _ in .silence }
        await #expect(throws: ClientError.timeout(.global)) {
            _ = try await Self.agent(.init(global: .milliseconds(100), recvResponse: .seconds(5))).get(server.url)
        }
        await #expect(throws: ClientError.timeout(.perCall)) {
            _ = try await Self.agent(.init(global: .seconds(5), perCall: .milliseconds(100))).get(server.url)
        }
    }

    @Test("recv_body_timeout_is_total: a body that trickles in still times out")
    func recvBodyTotal() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, _ in
                try? await stream.write(Array("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n".utf8))
                for _ in 0..<100 {
                    try? await Task.sleep(for: .milliseconds(30))
                    guard (try? await stream.write([0x61])) != nil else { return }
                }
            }
        }
        // Every byte arrives well inside 200 ms of the last, but the whole
        // body takes 3 s.
        let res = try await Self.agent(.init(recvBody: .milliseconds(300))).get(server.url)
        await #expect(throws: ClientError.timeout(.recvBody)) { _ = try await res.body.readAll() }
    }

    @Test("the global deadline covers the body too")
    func globalCoversBody() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, _ in
                try? await stream.write(Array("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n".utf8))
                try? await Task.sleep(for: .seconds(5))
            }
        }
        let agent = Self.agent(.init(global: .milliseconds(300)))
        // On a loaded machine the head itself may be late; either way the
        // global deadline is what stops the call.
        await #expect(throws: ClientError.timeout(.global)) {
            let res = try await agent.get(server.url)
            _ = try await res.body.readAll()
        }
    }

    @Test("a zero timeout fails without waiting")
    func zero() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        await #expect(throws: ClientError.timeout(.resolve)) {
            _ = try await Self.agent(.init(resolve: .zero)).get(server.url)
        }
    }

    @Test("await100: a silent server gets the body after the wait")
    func await100Silent() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, _ in
                var got: [UInt8] = []
                while got.count < 2, let more = try? await stream.read(), !more.isEmpty { got += more.storage }
                try? await stream.write(response("200 OK", String(decoding: got, as: UTF8.self)))
            }
        }
        var head = RequestHead(method: .post, uri: try URI(server.url))
        _ = head.headers.insert(HeaderValue(static: "100-continue"), for: .expect)
        let res = try await Self.agent(.init(await100: .milliseconds(50))).send(head, body: .text("hi"))
        #expect(try await res.body.readString() == "hi")
    }

    @Test("cancelling the task throws cancelled")
    func cancel() async throws {
        let server = try TestServer { _, _ in .silence }
        let agent = Agent()
        let task = Task { () async throws -> Int in
            _ = try await agent.get(server.url)
            return 0
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: ClientError.cancelled) { _ = try await task.value }
    }
}
