// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

import TLS
import WebPKI

/// Tests/HTTPClientTests/Fixtures/tls, from scripts/generate-tls-fixtures.py.
let tlsFixtures: String = {
    var path = #filePath
    while let last = path.last, last != "/" { path.removeLast() }
    return path + "Fixtures/tls/"
}()

/// The fixtures' CA, as the only trust anchor.
let testCA: TrustAnchor = {
    let fd = open(tlsFixtures + "ca.der", O_RDONLY)
    precondition(fd >= 0, "missing fixture ca.der")
    defer { close(fd) }
    var bytes: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        bytes += buf[0..<n]
    }
    return try! TrustAnchor(trustedCertificate: bytes)
}()

/// TLS settings that trust only the test CA.
func testTLS() -> TLS.ClientConfig {
    TLS.ClientConfig(trustAnchors: [testCA])
}

private let python3: String? = ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
    .first { access($0, X_OK) == 0 }

/// Whether the TLS server can run: python3 with TLS 1.3.
let tlsServerAvailable: Bool = {
    guard let python3 else { return false }
    return (try? TLSTestServer.run([python3, "-c", "import ssl; assert ssl.HAS_TLSv1_3"])) == 0
}()

// Darwin declares posix_spawn_file_actions_t as an optional opaque pointer
// that init fills in; Glibc declares it as a struct.
#if canImport(Darwin)
private typealias FileActions = posix_spawn_file_actions_t?
private func makeFileActions() -> FileActions { nil }
#else
private typealias FileActions = posix_spawn_file_actions_t
private func makeFileActions() -> FileActions { posix_spawn_file_actions_t() }
#endif

private struct SpawnFailure: Error {
    var what: String
}

/// Fixtures/tls/server.py with one of the fixture certificates, on a
/// kernel-assigned port of 127.0.0.1.
final class TLSTestServer: Sendable {
    let pid: pid_t
    let port: UInt16

    init(cert: String = "server") throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw SpawnFailure(what: "pipe") }
        var actions = makeFileActions()
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
        posix_spawn_file_actions_addclose(&actions, fds[0])
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        pid = try Self.spawn(
            [python3!, tlsFixtures + "server.py", tlsFixtures + cert + ".pem", tlsFixtures + cert + ".key"], &actions)
        posix_spawn_file_actions_destroy(&actions)
        close(fds[1])
        // The first line of output is the port.
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while read(fds[0], &byte, 1) == 1, byte != 10 { line.append(byte) }
        close(fds[0])
        guard let port = UInt16(String(decoding: line, as: UTF8.self)) else {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            throw SpawnFailure(what: "server.py printed no port")
        }
        self.port = port
    }

    deinit {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }

    /// `https://localhost:<port>`.
    var url: String { "https://localhost:\(port)" }

    private static func spawn(_ argv: [String], _ actions: inout FileActions) throws -> pid_t {
        var pid: pid_t = 0
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { for p in cargs { free(p) } }
        guard posix_spawn(&pid, argv[0], &actions, nil, &cargs, environ) == 0 else {
            throw SpawnFailure(what: "posix_spawn \(argv[0])")
        }
        return pid
    }

    /// Runs `argv` with no output and returns its exit status.
    static func run(_ argv: [String]) throws -> Int32 {
        var actions = makeFileActions()
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let pid = try spawn(argv, &actions)
        posix_spawn_file_actions_destroy(&actions)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return (status >> 8) & 0xff
    }
}
