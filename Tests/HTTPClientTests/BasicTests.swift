// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import HTTP
import Net
import Testing
@testable import HTTPClient

/// ureq 3.6.0 `src/lib.rs` tests, against the scripted server.
@Suite("Requests")
struct BasicTests {
    @Test("simple_get: body, status and default headers")
    func simpleGet() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "hello"), as: UTF8.self))
        let agent = Agent()
        let res = try await agent.get(server.url + "/get")
        #expect(res.status == .ok)
        #expect(try await res.body.readString() == "hello")
        let req = try #require(server.requests.first)
        #expect(req.requestLine == "GET /get HTTP/1.1")
        #expect(req.header("host") == "127.0.0.1:\(server.port)")
        #expect(req.header("user-agent") == "bare-swift-http-client/\(HTTPClientVersion.current)")
        #expect(req.header("accept") == "*/*")
        #expect(req.header("accept-encoding") == "gzip, deflate, br")
    }

    @Test("query_no_slash: a query with no path sends /?query")
    func queryNoSlash() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        let res = try await Agent().get(server.url + "?query=foo")
        _ = try await res.body.readAll()
        #expect(server.requests.first?.requestLine == "GET /?query=foo HTTP/1.1")
    }

    @Test("simple_put_content_len: a buffered body is sent with Content-Length")
    func putContentLength() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        let res = try await Agent().put(server.url + "/put", body: .bytes(Bytes(Array(repeating: 0, count: 100))))
        _ = try await res.body.readAll()
        let req = try #require(server.requests.first)
        #expect(req.header("content-length") == "100")
        #expect(req.header("transfer-encoding") == nil)
        #expect(req.body == Array(repeating: 0, count: 100))
    }

    @Test("simple_put_chunked: an explicit transfer-encoding header is honoured")
    func putChunked() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        var head = RequestHead(method: .put, uri: try URI(server.url + "/put"))
        _ = head.headers.insert(HeaderValue(static: "chunked"), for: .transferEncoding)
        let res = try await Agent().send(head, body: .bytes(Bytes(Array(repeating: 7, count: 100))))
        _ = try await res.body.readAll()
        let req = try #require(server.requests.first)
        #expect(req.header("transfer-encoding") == "chunked")
        #expect(req.header("content-length") == nil)
        #expect(req.body == Array(repeating: 7, count: 100))
    }

    @Test("post_big_body_chunked: a stream without a length is sent chunked")
    func postBigBodyChunked() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        let pieces = Lock(Array(repeating: Bytes(Array(repeating: 42, count: 15_360)), count: 10))
        let body = RequestBody.stream(length: nil, contentType: "application/octet-stream") {
            pieces.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let res = try await Agent().post(server.url + "/post", body: body)
        _ = try await res.body.readAll()
        let req = try #require(server.requests.first)
        #expect(req.header("transfer-encoding") == "chunked")
        #expect(req.header("content-type") == "application/octet-stream")
        #expect(req.body.count == 153_600)
        #expect(req.body.allSatisfy { $0 == 42 })
    }

    @Test("a stream with a length is sent with Content-Length, and must match it")
    func streamWithLength() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        let left = Lock(3)
        let res = try await Agent().post(server.url, body: .stream(length: 6) {
            left.withLock { n in
                defer { n -= 1 }
                return n > 0 ? Bytes(Array("ab".utf8)) : nil
            }
        })
        _ = try await res.body.readAll()
        #expect(server.requests.first?.header("content-length") == "6")
        #expect(server.requests.first?.bodyString == "ababab")

        let short = Lock(1)
        await #expect(throws: ClientError.requestBody("stream produced 2 of 6 bytes")) {
            _ = try await Agent().post(server.url, body: .stream(length: 6) {
                short.withLock { n in
                    defer { n -= 1 }
                    return n > 0 ? Bytes(Array("ab".utf8)) : nil
                }
            })
        }
    }

    @Test("POST with no body sends Content-Length: 0")
    func emptyPost() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        _ = try await Agent().post(server.url, body: .empty).body.readAll()
        #expect(server.requests.first?.header("content-length") == "0")
    }

    @Test("simple_head: HEAD reads no body even with a Content-Length")
    func simpleHead() async throws {
        let server = try TestServer { _, _ in .bytes(Array("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n".utf8)) }
        let agent = Agent()
        let res = try await agent.head(server.url + "/get")
        #expect(res.status == .ok)
        #expect(try await res.body.readAll() == Bytes())
        // The connection is clean, so the next request reuses it.
        _ = try await agent.head(server.url + "/get")
        #expect(server.connections == 1)
    }

    @Test("headers set on the request win over the defaults")
    func requestHeadersWin() async throws {
        let server = try TestServer(always: String(decoding: response(), as: UTF8.self))
        var head = RequestHead(uri: try URI(server.url))
        _ = head.headers.insert(try HeaderValue("custom/1"), for: .userAgent)
        _ = head.headers.insert(try HeaderValue("text/html"), for: .accept)
        var config = Config()
        config.acceptEncoding = nil
        _ = try await Agent(config: config).send(head).body.readAll()
        let req = try #require(server.requests.first)
        #expect(req.header("user-agent") == "custom/1")
        #expect(req.header("accept") == "text/html")
        #expect(req.header("accept-encoding") == nil)
    }

    @Test("4xx and 5xx throw by default, and return when httpStatusAsError is off")
    func statusAsError() async throws {
        let server = try TestServer { _, _ in .bytes(response("404 Not Found", "nope")) }
        await #expect(throws: ClientError.status(404)) { _ = try await Agent().get(server.url) }
        var config = Config()
        config.httpStatusAsError = false
        let res = try await Agent(config: config).get(server.url)
        #expect(res.status.code == 404)
        #expect(try await res.body.readString() == "nope")
    }

    @Test("connect_https_invalid_name and bad URIs fail before any I/O")
    func badURIs() async throws {
        // Not a DNS name (the last label is all digits) and not an IPv4 address.
        await #expect {
            _ = try await Agent().get("https://1.2.3/")
        } throws: { error in
            guard case .badURI = error as? ClientError else { return false }
            return true
        }
        await #expect {
            _ = try await Agent().get("ftp://example.com/")
        } throws: { error in
            guard case .badURI = error as? ClientError else { return false }
            return true
        }
        await #expect {
            _ = try await Agent().get("/relative")
        } throws: { error in
            guard case .badURI = error as? ClientError else { return false }
            return true
        }
    }

    @Test("1xx informational responses before the final one are skipped")
    func informational() async throws {
        let server = try TestServer { _, _ in
            .bytes(Array("HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\n".utf8) + response("200 OK", "final"))
        }
        let res = try await Agent().get(server.url)
        #expect(res.status == .ok)
        #expect(try await res.body.readString() == "final")
    }

    @Test("a chunked response body is decoded")
    func chunkedResponse() async throws {
        let server = try TestServer { _, _ in
            .bytes(Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8))
        }
        let agent = Agent()
        #expect(try await agent.get(server.url).body.readString() == "hello world")
        #expect(try await agent.get(server.url).body.readString() == "hello world")
        #expect(server.connections == 1)
    }

    @Test("a close-delimited body ends when the server closes")
    func closeDelimited() async throws {
        let server = try TestServer { _, _ in .bytes(Array("HTTP/1.1 200 OK\r\n\r\nuntil close".utf8), close: true) }
        let agent = Agent()
        #expect(try await agent.get(server.url).body.readString() == "until close")
        _ = try await agent.get(server.url).body.readAll()
        #expect(server.connections == 2)
    }

    @Test("Expect: 100-continue sends the body after 100 Continue")
    func expectContinue() async throws {
        let server = try TestServer { _, _ in
            .custom { stream, request in
                try? await stream.write(Array("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                var got: [UInt8] = []
                while got.count < 5, let more = try? await stream.read(), !more.isEmpty { got += more.storage }
                try? await stream.write(response("200 OK", "got " + String(decoding: got, as: UTF8.self)))
            }
        }
        var head = RequestHead(method: .post, uri: try URI(server.url))
        _ = head.headers.insert(HeaderValue(static: "100-continue"), for: .expect)
        let res = try await Agent().send(head, body: .text("hello"))
        #expect(try await res.body.readString() == "got hello")
    }

    @Test("Expect: 100-continue skips the body when the server answers first")
    func expectRejected() async throws {
        let server = try TestServer { _, _ in .bytes(response("417 Expectation Failed"), close: true) }
        var head = RequestHead(method: .post, uri: try URI(server.url))
        _ = head.headers.insert(HeaderValue(static: "100-continue"), for: .expect)
        var config = Config()
        config.httpStatusAsError = false
        let res = try await Agent(config: config).send(head, body: .text("hello"))
        #expect(res.status.code == 417)
    }

    @Test("the resolver: localhost connects")
    func localhost() async throws {
        let server = try TestServer(always: String(decoding: response("200 OK", "local"), as: UTF8.self))
        var config = Config()
        config.ipFamily = .ipv4Only
        let res = try await Agent(config: config).get("http://localhost:\(server.port)/")
        #expect(try await res.body.readString() == "local")
    }

    @Test("connection refused is a net error")
    func refused() async throws {
        let server = try TestServer(always: "")
        let url = server.url
        server.close()
        try await Task.sleep(for: .milliseconds(20))
        await #expect {
            _ = try await Agent().get(url)
        } throws: { error in
            guard case .net(.system(_, "connect")) = error as? ClientError else { return false }
            return true
        }
    }

    @Test("an agent is shared by concurrent tasks")
    func concurrent() async throws {
        let server = try TestServer { request, _ in .bytes(response("200 OK", request.requestLine)) }
        let agent = Agent()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<32 {
                group.addTask {
                    let text = try await agent.get(server.url + "/\(i)").body.readString()
                    #expect(text == "GET /\(i) HTTP/1.1")
                }
            }
            try await group.waitForAll()
        }
        #expect(server.requests.count == 32)
        #expect(server.connections <= 32)
    }
}
