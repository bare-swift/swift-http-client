// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// RFC-0056 D8. Starts swift-http-server on a free port with a 1 KiB GET route,
// then runs three clients against it, one after another:
//
//   raw      keep-alive requests written straight to the socket (the ceiling)
//   pooled   Agent with its pool sized to `tasks`, all tasks sharing one agent
//   one-shot Agent with pooling off: a new connection per request, as the
//            old example client did
//
//   swift run -c release ClientLoad [tasks] [requests-per-task]

import Bytes
import HTTP
import HTTPClient
import HTTPServer
import Net

let arguments = CommandLine.arguments.dropFirst().compactMap { Int($0) }
let tasks = arguments.first ?? 64
let requestsPerTask = arguments.dropFirst().first ?? 500

let payload = [UInt8](repeating: 0x61, count: 1024)
let listener = try TCPListener.bind(.v4(.loopback, port: 0), backlog: 1024)
let port = try listener.localAddress.port
let server = Task {
    await Server.serve(listener) { _ in
        Server.Response(status: .ok, body: payload, contentType: HeaderValue(static: "text/plain"))
    }
}
let url = "http://127.0.0.1:\(port)/"
let clock = ContinuousClock()

func micros(_ d: Duration) -> Int64 { d.components.seconds * 1_000_000 + d.components.attoseconds / 1_000_000_000_000 }

func report(_ name: String, _ latencies: [Duration], _ elapsed: Duration) {
    let sorted = latencies.sorted()
    func percentile(_ p: Double) -> Duration { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
    let seconds = Double(micros(elapsed)) / 1_000_000
    let rps = Int(Double(sorted.count) / seconds)
    print("\(name): \(rps) req/s, p50 \(micros(percentile(0.5))) us, p99 \(micros(percentile(0.99))) us (\(sorted.count) requests, \(tasks) tasks)")
}

func measure(_ name: String, requests: Int, _ one: @escaping @Sendable () async throws -> Void) async throws {
    let start = clock.now
    let latencies = try await withThrowingTaskGroup(of: [Duration].self) { group in
        for _ in 0..<tasks {
            group.addTask {
                var samples: [Duration] = []
                samples.reserveCapacity(requests)
                for _ in 0..<requests {
                    let sent = clock.now
                    try await one()
                    samples.append(clock.now - sent)
                }
                return samples
            }
        }
        var all: [Duration] = []
        for try await s in group { all += s }
        return all
    }
    report(name, latencies, clock.now - start)
}

// raw: one keep-alive connection per task, requests written by hand.
do {
    let request = Array("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
    let start = clock.now
    let latencies = try await withThrowingTaskGroup(of: [Duration].self) { group in
        for _ in 0..<tasks {
            group.addTask {
                let stream = try await TCPStream.connect(to: .v4(.loopback, port: port))
                defer { stream.close() }
                try stream.setNoDelay(true)
                var samples: [Duration] = []
                var buffer = Bytes()
                for _ in 0..<requestsPerTask {
                    let sent = clock.now
                    try await stream.write(request)
                    buffer.removeAll(keepingCapacity: true)
                    // Headers end with CRLFCRLF, then 1024 body bytes.
                    while true {
                        guard try await stream.read(into: &buffer) > 0 else { throw NetError.closed }
                        if buffer.count > 1024, buffer.storage.suffix(1024).allSatisfy({ $0 == 0x61 }) { break }
                    }
                    samples.append(clock.now - sent)
                }
                return samples
            }
        }
        var all: [Duration] = []
        for try await s in group { all += s }
        return all
    }
    report("raw     ", latencies, clock.now - start)
}

// The default pool keeps 3 idle connections per host; with `tasks` requests
// in flight, keep one per task so the run measures reuse, not churn.
var pooledConfig = Config()
pooledConfig.maxIdleConnections = tasks
pooledConfig.maxIdleConnectionsPerHost = tasks
let pooled = Agent(config: pooledConfig)
try await measure("pooled  ", requests: requestsPerTask) {
    let body = try await pooled.get(url).body.readAll()
    precondition(body.count == 1024)
}

var config = Config()
config.maxIdleConnections = 0
let oneShot = Agent(config: config)
try await measure("one-shot", requests: max(1, requestsPerTask / 10)) {
    let body = try await oneShot.get(url).body.readAll()
    precondition(body.count == 1024)
}

listener.close()
_ = await server.value
