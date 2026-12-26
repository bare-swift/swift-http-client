// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import HTTP
import Testing
@testable import HTTPClient

/// ureq 3.6.0 `src/lib.rs` redirect tests. The server plays httpbin's
/// `/redirect-to?url=...`: it redirects to the decoded `url` parameter.
@Suite("Redirects")
struct RedirectTests {
    static func redirectServer(status: String = "302 Found") throws -> TestServer {
        try TestServer { request, _ in
            let target = String(request.requestLine.split(separator: " ")[1])
            if target.hasPrefix("/redirect-to?url=") {
                let url = percentDecode(String(target.dropFirst("/redirect-to?url=".count)))
                return .bytes(response(status, "You've been redirected", headers: ["Location: \(url)"]))
            }
            return .bytes(response("200 OK", target))
        }
    }

    static func percentDecode(_ s: String) -> String {
        var out: [UInt8] = []
        var bytes = Array(s.utf8)[...]
        while let b = bytes.popFirst() {
            if b == UInt8(ascii: "%"), bytes.count >= 2,
               let v = UInt8(String(decoding: bytes.prefix(2), as: UTF8.self), radix: 16) {
                out.append(v)
                bytes = bytes.dropFirst(2)
            } else {
                out.append(b)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static let threeDeep = "/redirect-to?url=%2Fredirect-to%3Furl%3D%2Fredirect-to%3Furl%3D%252Fredirect-to%253Furl%253D"

    @Test("redirect_no_follow: maxRedirects 0 returns the redirect and its body")
    func noFollow() async throws {
        let server = try Self.redirectServer()
        var config = Config()
        config.maxRedirects = 0
        let res = try await Agent(config: config).get(server.url + "/redirect-to?url=%2Fget")
        #expect(res.status.code == 302)
        #expect(try await res.body.readString() == "You've been redirected")
    }

    @Test("redirect_follow: the response's uri is the last request's")
    func follow() async throws {
        let server = try Self.redirectServer()
        let res = try await Agent().get(server.url + "/redirect-to?url=%2Fget")
        #expect(res.uri.path == "/get")
        #expect(try await res.body.readString() == "/get")
        // The redirect's body was read, so both requests used one connection.
        #expect(server.connections == 1)
    }

    @Test("redirect_max_with_error: a chain past maxRedirects throws")
    func maxWithError() async throws {
        let server = try Self.redirectServer()
        var config = Config()
        config.maxRedirects = 3
        await #expect(throws: ClientError.tooManyRedirects) {
            _ = try await Agent(config: config).get(server.url + Self.threeDeep)
        }
        #expect(ClientError.tooManyRedirects.description == "too many redirects")
    }

    @Test("redirect_max_without_error: returns the last redirect")
    func maxWithoutError() async throws {
        let server = try Self.redirectServer()
        var config = Config()
        config.maxRedirects = 3
        config.maxRedirectsWillError = false
        let res = try await Agent(config: config).get(server.url + Self.threeDeep)
        #expect(res.status.code == 302)
    }

    @Test("redirect_history_none: no history unless asked")
    func historyNone() async throws {
        let server = try Self.redirectServer()
        let res = try await Agent().get(server.url + "/redirect-to?url=%2Fget")
        #expect(res.redirectHistory == nil)
    }

    @Test("redirect_history_some: every URI of the chain, the first included")
    func historySome() async throws {
        let server = try Self.redirectServer()
        var config = Config()
        config.maxRedirects = 3
        config.maxRedirectsWillError = false
        config.saveRedirectHistory = true
        let agent = Agent(config: config)
        let base = server.url
        let res = try await agent.get(base + "/redirect-to?url=%2Fget")
        #expect(res.redirectHistory == [try URI(base + "/redirect-to?url=%2Fget"), try URI(base + "/get")])

        let deep = try await agent.get(base + Self.threeDeep)
        #expect(deep.redirectHistory == [
            try URI(base + Self.threeDeep),
            try URI(base + "/redirect-to?url=/redirect-to?url=%2Fredirect-to%3Furl%3D"),
            try URI(base + "/redirect-to?url=/redirect-to?url="),
            try URI(base + "/redirect-to?url="),
        ])

        let none = try await agent.get(base + "/plain")
        #expect(none.redirectHistory == [try URI(base + "/plain")])
    }

    @Test("a redirect loop stops at maxRedirects")
    func loop() async throws {
        let server = try TestServer { _, _ in .bytes(response("302 Found", headers: ["Location: /again"])) }
        await #expect(throws: ClientError.tooManyRedirects) { _ = try await Agent().get(server.url) }
        #expect(server.requests.count == 11)
    }

    @Test("303 after POST follows with GET and drops the body")
    func seeOther() async throws {
        let server = try TestServer { request, _ in
            if request.requestLine.hasPrefix("POST") {
                return .bytes(response("303 See Other", headers: ["Location: /result"]))
            }
            return .bytes(response("200 OK", request.requestLine))
        }
        let res = try await Agent().post(server.url + "/form", body: .text("a=1"))
        #expect(try await res.body.readString() == "GET /result HTTP/1.1")
        #expect(server.requests[1].header("content-length") == nil)
        #expect(server.requests[1].body.isEmpty)
    }

    @Test("307 after POST is returned, not followed")
    func temporaryWithBody() async throws {
        let server = try TestServer { _, _ in .bytes(response("307 Temporary Redirect", "moved", headers: ["Location: /x"])) }
        let res = try await Agent().post(server.url, body: .text("data"))
        #expect(res.status.code == 307)
        #expect(try await res.body.readString() == "moved")
        #expect(server.requests.count == 1)
    }

    @Test("Authorization is dropped on redirect unless asked, and kept on the same host with .sameHost")
    func authorization() async throws {
        let server = try TestServer { request, _ in
            if request.requestLine.contains("/start") {
                return .bytes(response("302 Found", headers: ["Location: /next"]))
            }
            return .bytes(response("200 OK", request.header("authorization") ?? "none"))
        }
        var head = RequestHead(uri: try URI(server.url + "/start"))
        _ = head.headers.insert(try HeaderValue("Bearer t"), for: .authorization)
        #expect(try await Agent().send(head).body.readString() == "none")
        var config = Config()
        config.redirectAuthHeaders = .sameHost
        #expect(try await Agent(config: config).send(head).body.readString() == "Bearer t")
    }

    @Test("a redirect to another port uses a new connection")
    func otherPort() async throws {
        let target = try TestServer(always: String(decoding: response("200 OK", "there"), as: UTF8.self))
        let origin = try TestServer { _, _ in .bytes(response("301 Moved Permanently", headers: ["Location: \(target.url)/x"])) }
        let res = try await Agent().get(origin.url)
        #expect(try await res.body.readString() == "there")
        #expect(res.uri.port == target.port)
    }

    @Test("a redirect to https throws httpsNotSupported")
    func toHTTPS() async throws {
        let server = try TestServer { _, _ in .bytes(response("301 Moved Permanently", headers: ["Location: https://example.com/"])) }
        await #expect(throws: ClientError.httpsNotSupported) { _ = try await Agent().get(server.url) }
    }
}
