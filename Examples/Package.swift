// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// ClientLoad: the RFC-0056 D8 load test, against swift-http-server in the same
// process. ClientMicro: per-step CPU cost of one request, for profiling.
// Examples, not published products.

import PackageDescription

let package = Package(
    name: "HTTPClientExamples",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: ".."),
        .package(url: "https://github.com/bare-swift/swift-http-server.git", from: "0.2.0"),
        .package(url: "https://github.com/bare-swift/swift-http.git", from: "0.1.1"),
        .package(url: "https://github.com/bare-swift/swift-net.git", from: "0.4.0"),
        .package(url: "https://github.com/bare-swift/swift-bytes.git", from: "1.0.0"),
        .package(url: "https://github.com/bare-swift/swift-http1.git", from: "0.1.1")
    ],
    targets: [
        .executableTarget(
            name: "ClientMicro",
            dependencies: [
                .product(name: "HTTPClient", package: "swift-http-client"),
                .product(name: "HTTP", package: "swift-http"),
                .product(name: "Bytes", package: "swift-bytes"),
                .product(name: "HTTP1", package: "swift-http1")
            ]
        ),
        .executableTarget(
            name: "ClientLoad",
            dependencies: [
                .product(name: "HTTPClient", package: "swift-http-client"),
                .product(name: "HTTPServer", package: "swift-http-server"),
                .product(name: "HTTP", package: "swift-http"),
                .product(name: "Net", package: "swift-net"),
                .product(name: "Bytes", package: "swift-bytes")
            ]
        )
    ]
)
