// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import ContentEncoding
import HTTP
import Net
import Testing
@testable import HTTPClient

/// ureq 3.6.0 `src/body/limit.rs` tests, decompression, and RFC-0056 D7's
/// hostile servers (stability criterion S7).
@Suite("Limits and hostile servers")
struct LimitTests {
    static func agent(_ edit: (inout Config) -> Void = { _ in }) -> Agent {
        var config = Config()
        edit(&config)
        return Agent(config: config)
    }

    @Test("limit_below_size: readAll throws past the limit")
    func belowSize() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "0123456789"), as: UTF8.self))
        await #expect(throws: ClientError.bodyTooLarge(limit: 9)) {
            _ = try await Agent().get(server.url).body.readAll(limit: 9)
        }
    }

    @Test("limit_equal_to_size and limit_equal_to_size_chunked")
    func equalToSize() async throws {
        let sized = try TestServer(always: String(decoding: response("200 OK", "0123456789"), as: UTF8.self))
        #expect(try await Agent().get(sized.url).body.readAll(limit: 10).count == 10)
        let chunked = try TestServer { _, _ in
            .bytes(Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n0123\r\n6\r\n456789\r\n0\r\n\r\n".utf8))
        }
        #expect(try await Agent().get(chunked.url).body.readAll(limit: 10).count == 10)
    }

    @Test("zero_limit: an empty body passes a zero limit, a non-empty one doesn't")
    func zeroLimit() async throws {
        let empty = try TestServer(always: String(decoding: response("200 OK", ""), as: UTF8.self))
        #expect(try await Agent().get(empty.url).body.readAll(limit: 0).isEmpty)
        let one = try TestServer(always: String(decoding: response("200 OK", "x"), as: UTF8.self))
        await #expect(throws: ClientError.bodyTooLarge(limit: 0)) {
            _ = try await Agent().get(one.url).body.readAll(limit: 0)
        }
    }

    @Test("gzip, deflate and br bodies are decoded, and their headers removed",
          arguments: ["gzip", "deflate", "br"])
    func decodes(coding: String) async throws {
        let plain = Bytes(Array(String(repeating: "compress me ", count: 200).utf8))
        let wire = try ContentEncoding.encode(plain, contentEncoding: coding)
        let server = try TestServer { _, _ in .bytes(response("200 OK", Array(wire.storage), headers: ["Content-Encoding: \(coding)"])) }
        let res = try await Agent().get(server.url)
        #expect(res.headers.values(for: .contentEncoding).isEmpty)
        #expect(res.headers.values(for: .contentLength).isEmpty)
        #expect(try await res.body.readAll() == plain)
    }

    @Test("with the caller's own Accept-Encoding, the body comes back encoded")
    func callerEncoding() async throws {
        let plain = Bytes(Array("raw please".utf8))
        let wire = try ContentEncoding.encode(plain, contentEncoding: "gzip")
        let server = try TestServer { _, _ in .bytes(response("200 OK", Array(wire.storage), headers: ["Content-Encoding: gzip"])) }
        var head = RequestHead(uri: try URI(server.url))
        _ = head.headers.insert(HeaderValue(static: "gzip"), for: .acceptEncoding)
        let res = try await Agent().send(head)
        #expect(res.headers.values(for: .contentEncoding).count == 1)
        #expect(try await res.body.readAll() == wire)
    }

    @Test("a compression bomb stops at the limit instead of expanding",
          arguments: [("gzip", 12), ("deflate", 2), ("br", 2)])
    func bomb(coding: String, mib: Int) async throws {
        let wire = try ContentEncoding.encode(Bytes(ContiguousArray(repeating: 0, count: mib * 1024 * 1024)), contentEncoding: coding)
        #expect(wire.count < 64 * 1024)
        let server = try TestServer { _, _ in .bytes(response("200 OK", Array(wire.storage), headers: ["Content-Encoding: \(coding)"])) }
        await #expect(throws: ClientError.bodyTooLarge(limit: 1024 * 1024)) {
            _ = try await Agent().get(server.url).body.readAll(limit: 1024 * 1024)
        }
        if mib * 1024 * 1024 > ResponseBody.defaultLimit {
            // read() uses the 10 MiB default.
            await #expect(throws: ClientError.bodyTooLarge(limit: ResponseBody.defaultLimit)) {
                _ = try await Agent().get(server.url).body.read()
            }
        }
    }

    @Test("a corrupt compressed body is a decompression error")
    func corrupt() async throws {
        let server = try TestServer { _, _ in .bytes(response("200 OK", "not gzip at all", headers: ["Content-Encoding: gzip"])) }
        await #expect {
            _ = try await Agent().get(server.url).body.readAll()
        } throws: { error in
            guard case .decompression = error as? ClientError else { return false }
            return true
        }
    }

    @Test("an endless response head stops at maxResponseHeaderSize")
    func endlessHeader() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, _ in
                try? await stream.write(Array("HTTP/1.1 200 OK\r\n".utf8))
                let line = Array("X-Filler: \(String(repeating: "a", count: 1000))\r\n".utf8)
                for _ in 0..<200 { guard (try? await stream.write(line)) != nil else { return } }
            }
        }
        let agent = Self.agent { $0.maxResponseHeaderSize = 16 * 1024 }
        await #expect {
            _ = try await agent.get(server.url)
        } throws: { error in
            guard case .http = error as? ClientError else { return false }
            return true
        }
    }

    @Test("an endless chunked body stops at the readAll limit")
    func endlessChunked() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, _ in
                try? await stream.write(Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
                let chunk = Array("400\r\n\(String(repeating: "z", count: 1024))\r\n".utf8)
                for _ in 0..<100_000 { guard (try? await stream.write(chunk)) != nil else { return } }
            }
        }
        await #expect(throws: ClientError.bodyTooLarge(limit: 256 * 1024)) {
            _ = try await Agent().get(server.url).body.readAll(limit: 256 * 1024)
        }
    }

    @Test("a connection closed mid-body is connectionClosed")
    func closedMidBody() async throws {
        let server = try TestServer { _, _ in .bytes(Array("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nshort".utf8), close: true) }
        await #expect(throws: ClientError.connectionClosed) {
            _ = try await Agent().get(server.url).body.readAll()
        }
    }

    @Test("a connection closed before the response is connectionClosed")
    func closedBeforeResponse() async throws {
        let server = try TestServer { _, _ in .bytes([], close: true) }
        await #expect(throws: ClientError.connectionClosed) { _ = try await Agent().get(server.url) }
    }

    @Test("a body over 1 MiB on a redirect is refused")
    func bigRedirectBody() async throws {
        let big = [UInt8](repeating: 0x61, count: 2 * 1024 * 1024)
        let server = try TestServer { _, _ in .bytes(response("302 Found", big, headers: ["Location: /x"])) }
        await #expect(throws: ClientError.bodyTooLarge(limit: Agent.maxRedirectBody)) { _ = try await Agent().get(server.url) }
    }
}
