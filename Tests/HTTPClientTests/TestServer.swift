// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

import Bytes
import Net
@testable import HTTPClient

/// A request as the test server read it.
struct SeenRequest: Sendable {
    var head: String
    var body: [UInt8]
    /// Which connection carried it, counting from 0.
    var connection: Int

    var requestLine: String { String(head.split(separator: "\r\n", omittingEmptySubsequences: false).first ?? "") }

    /// The value of the first header named `name`, case-insensitively.
    func header(_ name: String) -> String? {
        for line in head.split(separator: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            if line[..<colon].lowercased() == name.lowercased() {
                return line[line.index(after: colon)...].trimmingCharacters(in: " ")
            }
        }
        return nil
    }

    var bodyString: String { String(decoding: body, as: UTF8.self) }
}

extension Substring {
    func trimmingCharacters(in set: Character) -> String {
        var s = self
        while s.first == set { s.removeFirst() }
        while s.last == set { s.removeLast() }
        return String(s)
    }
}

/// What the server does with a request.
enum Reply: Sendable {
    /// Writes `bytes`, then keeps reading requests on the connection unless `close`.
    case bytes([UInt8], close: Bool = false)
    /// Hands the stream to `body`, then closes it.
    case custom(@Sendable (TCPStream, SeenRequest) async -> Void)
    /// Reads nothing more and never answers.
    case silence
}

/// A scripted HTTP/1.1 server on 127.0.0.1, standing in for ureq's test transport.
final class TestServer: Sendable {
    let listener: TCPListener
    let port: UInt16
    private let seen = Lock<[SeenRequest]>([])
    private let accepted = Lock(0)
    private let handler: @Sendable (SeenRequest, Int) -> Reply

    /// `handler` gets each request and its index among all requests.
    init(_ handler: @escaping @Sendable (SeenRequest, Int) -> Reply) throws {
        listener = try TCPListener.bind(.v4(.loopback, port: 0))
        port = try listener.localAddress.port
        self.handler = handler
        let me = self
        Task.detached { await me.acceptLoop() }
    }

    /// A server that answers every request with `bytes`.
    convenience init(always bytes: String) throws {
        try self.init { _, _ in .bytes(Array(bytes.utf8)) }
    }

    deinit { listener.close() }

    var url: String { "http://127.0.0.1:\(port)" }
    var requests: [SeenRequest] { seen.withLock { $0 } }
    var connections: Int { accepted.withLock { $0 } }

    func close() { listener.close() }

    private func acceptLoop() async {
        while true {
            guard let (stream, _) = try? await listener.accept() else { return }
            let id = accepted.withLock { n in
                defer { n += 1 }
                return n
            }
            let me = self
            Task.detached { await me.serve(stream, id) }
        }
    }

    private func serve(_ stream: TCPStream, _ id: Int) async {
        var buffer: [UInt8] = []
        defer { stream.close() }
        while true {
            guard let request = await readRequest(stream, &buffer, id) else { return }
            let index = seen.withLock { s in
                s.append(request)
                return s.count - 1
            }
            switch handler(request, index) {
            case .bytes(let bytes, let close):
                do { try await stream.write(bytes) } catch { return }
                if close { return }
            case .custom(let body):
                await body(stream, request)
                return
            case .silence:
                try? await Task.sleep(for: .seconds(30))
                return
            }
        }
    }

    private func readRequest(_ stream: TCPStream, _ buffer: inout [UInt8], _ id: Int) async -> SeenRequest? {
        func fill() async -> Bool {
            guard let more = try? await stream.read(), !more.isEmpty else { return false }
            buffer.append(contentsOf: more.storage)
            return true
        }
        var end: Int?
        while end == nil {
            end = find(buffer, Array("\r\n\r\n".utf8))
            if end == nil { guard await fill() else { return nil } }
        }
        let headEnd = end! + 4
        let head = String(decoding: buffer[..<end!], as: UTF8.self)
        buffer.removeFirst(headEnd)
        var request = SeenRequest(head: head, body: [], connection: id)
        if request.header("expect")?.lowercased() == "100-continue" {
            // The reply decides whether a body follows; `.custom` reads it.
            return request
        }
        if let length = request.header("content-length").flatMap({ Int($0) }) {
            while buffer.count < length { guard await fill() else { return nil } }
            request.body = Array(buffer[..<length])
            buffer.removeFirst(length)
        } else if request.header("transfer-encoding")?.lowercased() == "chunked" {
            while true {
                var lineEnd = find(buffer, [13, 10])
                while lineEnd == nil {
                    guard await fill() else { return nil }
                    lineEnd = find(buffer, [13, 10])
                }
                let size = Int(String(decoding: buffer[..<lineEnd!], as: UTF8.self), radix: 16) ?? 0
                buffer.removeFirst(lineEnd! + 2)
                while buffer.count < size + 2 { guard await fill() else { return nil } }
                request.body += buffer[..<size]
                buffer.removeFirst(size + 2)
                if size == 0 { break }
            }
        }
        return request
    }
}

func find(_ haystack: [UInt8], _ needle: [UInt8]) -> Int? {
    guard haystack.count >= needle.count else { return nil }
    for i in 0...(haystack.count - needle.count) where haystack[i] == needle[0] {
        if Array(haystack[i..<(i + needle.count)]) == needle { return i }
    }
    return nil
}

/// A full response with a `Content-Length` body.
func response(_ status: String = "200 OK", _ body: String = "", headers: [String] = []) -> [UInt8] {
    response(status, Array(body.utf8), headers: headers)
}

func response(_ status: String, _ body: [UInt8], headers: [String] = []) -> [UInt8] {
    var head = "HTTP/1.1 \(status)\r\n"
    for h in headers { head += h + "\r\n" }
    if !headers.contains(where: { $0.lowercased().hasPrefix("content-length") || $0.lowercased().hasPrefix("transfer-encoding") }) {
        head += "Content-Length: \(body.count)\r\n"
    }
    head += "\r\n"
    return Array(head.utf8) + body
}
