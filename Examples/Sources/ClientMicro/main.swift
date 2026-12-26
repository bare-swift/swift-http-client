// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// ClientMicro: the CPU cost of each step of one request, with no sockets.
// Run `swift run -c release ClientMicro [iterations]`; profile it with
// callgrind (single-threaded, so it works where the load test doesn't).
import Bytes
import HTTP
import HTTP1
import HTTPClient

let n = Int(CommandLine.arguments.dropFirst().first ?? "200000")!
let clock = ContinuousClock()
func bench(_ name: String, _ body: () throws -> Void) rethrows {
    let start = clock.now
    for _ in 0..<n { try body() }
    let d = clock.now - start
    let ns = (d.components.seconds * 1_000_000_000 + d.components.attoseconds / 1_000_000_000) / Int64(n)
    print("\(name): \(ns) ns")
}
let urlString = "http://127.0.0.1:8080/"
let uri = try URI(urlString)
try bench("URI parse") { _ = try URI(urlString) }
var head = RequestHead(method: .get, uri: uri)
_ = head.headers.insert(try HeaderValue("bare-swift-http-client/0.1.0"), for: .userAgent)
_ = head.headers.insert(try HeaderValue("*/*"), for: .accept)
_ = head.headers.insert(try HeaderValue("gzip, deflate, br"), for: .acceptEncoding)
try bench("Call + write head") {
    var out: [UInt8] = []
    var s = Call(request: head).proceed()
    _ = try s.write(into: &out)
    _ = try s.proceed()
}
let reply = Array("HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 1024\r\ndate: Wed, 23 Dec 2026 05:00:00 GMT\r\n\r\n".utf8) + [UInt8](repeating: 0x61, count: 1024)
try bench("full call: head + parse + body") {
    var out: [UInt8] = []
    var s = Call(request: head).proceed()
    _ = try s.write(into: &out)
    guard case .recvResponse(var r)? = try s.proceed() else { fatalError() }
    let (used, resp) = try r.tryResponse(reply[...], allowPartialRedirect: false)
    precondition(resp != nil)
    guard case .recvBody(var b)? = r.proceed() else { fatalError() }
    var body: [UInt8] = []
    _ = try b.read(reply[used...], into: &body)
    _ = b.proceed()
}
try bench("parse response head only") {
    _ = try HTTP1Parser.tryParseResponse(reply[...], maxHeaders: 128, maxHeadBytes: 65536)
}
