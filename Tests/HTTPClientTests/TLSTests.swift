// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Testing
import TLS
import WebPKI
@testable import HTTPClient

/// `https` against a local TLS 1.3 server (Fixtures/tls/server.py), covering
/// ureq's `connect_https_*` tests without the network (RFC-0060 D4).
@Suite(.enabled(if: tlsServerAvailable, "needs python3 with TLS 1.3"), .serialized)
struct TLSTests {
    func agent(_ change: (inout Config) -> Void = { _ in }) -> Agent {
        var config = Config()
        config.tls = testTLS()
        change(&config)
        return Agent(config: config)
    }

    /// The certificate error a call failed with, if it was one.
    func certificateError(_ body: () async throws(ClientError) -> Void) async -> WebPKIError? {
        do {
            try await body()
        } catch {
            if case .tls(.invalidCertificate(.webPKI(let e))) = error { return e }
            Issue.record("expected a certificate error, got \(error)")
            return nil
        }
        Issue.record("expected a certificate error, got success")
        return nil
    }

    @Test func getOverTLS() async throws {
        let server = try TLSTestServer()
        let res = try await agent().get(server.url + "/hello")
        #expect(res.status == .ok)
        #expect(try await res.body.readString() == "hello")
    }

    @Test func ipAddressName() async throws {
        let server = try TLSTestServer()
        let res = try await agent().get("https://127.0.0.1:\(server.port)/hello")
        #expect(try await res.body.readString() == "hello")
    }

    @Test func postBodyOverTLS() async throws {
        let server = try TLSTestServer()
        let payload = String(repeating: "0123456789abcdef", count: 4096)  // 64 KiB: several records
        let res = try await agent().post(server.url + "/echo", body: .text(payload))
        #expect(try await res.body.readString() == payload)
    }

    @Test func connectionIsReused() async throws {
        let server = try TLSTestServer()
        let a = agent()
        #expect(try await a.get(server.url + "/count").body.readString() == "1")
        #expect(try await a.get(server.url + "/count").body.readString() == "2")
        #expect(a.pool.idleCount() == 1)
    }

    @Test func httpAndHttpsArePooledApart() async throws {
        let tls = try TLSTestServer()
        let plain = try TestServer(always: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        let a = agent()
        _ = try await a.get(tls.url + "/hello").body.readString()
        _ = try await a.get(plain.url + "/").body.readString()
        #expect(a.pool.idleCount() == 2)
    }

    @Test func bodyEndsWithCloseNotify() async throws {
        let server = try TLSTestServer()
        let res = try await agent().get(server.url + "/close")
        #expect(try await res.body.readString() == "closing")
    }

    @Test func truncatedBodyIsAnError() async throws {
        // No length and a TCP close without close_notify: the body may have
        // been cut short, as rustls reports.
        let server = try TLSTestServer()
        let res = try await agent().get(server.url + "/truncate")
        await #expect(throws: ClientError.tls(.unexpectedEOF)) { _ = try await res.body.readString() }
    }

    @Test func redirectFromHttpsToHttps() async throws {
        let server = try TLSTestServer()
        let res = try await agent().get(server.url + "/redirect?to=/hello")
        #expect(try await res.body.readString() == "hello")
    }

    @Test func redirectFromHttpToHttps() async throws {
        let tls = try TLSTestServer()
        let plain = try TestServer { _, _ in
            .bytes(Array("HTTP/1.1 301 Moved Permanently\r\nLocation: \(tls.url)/hello\r\nContent-Length: 0\r\n\r\n".utf8))
        }
        let res = try await agent().get(plain.url + "/")
        #expect(try await res.body.readString() == "hello")
        #expect(res.uri.scheme == .https)
    }

    @Test func untrustedIssuer() async throws {
        let server = try TLSTestServer(cert: "untrusted")
        let a = agent()
        let e = await certificateError { () throws(ClientError) in _ = try await a.get(server.url + "/hello") }
        #expect(e == .unknownIssuer)
    }

    @Test func mozillaRootsByDefault() async throws {
        // The default configuration doesn't know the test CA.
        let server = try TLSTestServer()
        let e = await certificateError { () throws(ClientError) in _ = try await Agent().get(server.url + "/hello") }
        #expect(e == .unknownIssuer)
    }

    @Test func expiredCertificate() async throws {
        let server = try TLSTestServer(cert: "expired")
        let a = agent()
        let e = await certificateError { () throws(ClientError) in _ = try await a.get(server.url + "/hello") }
        guard case .certExpired = e else {
            Issue.record("expected certExpired, got \(String(describing: e))")
            return
        }
    }

    @Test func wrongName() async throws {
        let server = try TLSTestServer(cert: "wrong-name")
        let a = agent()
        let e = await certificateError { () throws(ClientError) in _ = try await a.get(server.url + "/hello") }
        guard case .certNotValidForName = e else {
            Issue.record("expected certNotValidForName, got \(String(describing: e))")
            return
        }
    }

    @Test func failedHandshakeIsNotPooled() async throws {
        let server = try TLSTestServer(cert: "untrusted")
        let a = agent()
        _ = try? await a.get(server.url + "/hello")
        #expect(a.pool.idleCount() == 0)
    }

    @Test func handshakeCountsAgainstConnectTimeout() async throws {
        // A TCP listener that never speaks TLS.
        let silent = try TestServer { _, _ in .silence }
        let a = agent { $0.timeouts.connect = .milliseconds(200) }
        await #expect(throws: ClientError.timeout(.connect)) {
            _ = try await a.get("https://127.0.0.1:\(silent.port)/")
        }
    }
}
