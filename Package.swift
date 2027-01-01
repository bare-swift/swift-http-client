// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import PackageDescription

let package = Package(
    name: "swift-http-client",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HTTPClient", targets: ["HTTPClient"])
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-docc-plugin.git", from: "1.4.0"),
        .package(url: "https://github.com/bare-swift/swift-bytes.git", from: "1.0.0"),
        .package(url: "https://github.com/bare-swift/swift-http.git", from: "0.1.1"),
        .package(url: "https://github.com/bare-swift/swift-http1.git", from: "0.1.1"),
        .package(url: "https://github.com/bare-swift/swift-net.git", from: "0.4.0"),
        .package(url: "https://github.com/bare-swift/swift-content-encoding.git", from: "0.12.0"),
        .package(url: "https://github.com/bare-swift/swift-webpki.git", from: "0.1.0"),
        .package(url: "https://github.com/bare-swift/swift-webpki-roots.git", from: "0.1.0"),
        .package(url: "https://github.com/bare-swift/swift-tls.git", from: "0.1.0")
    ],
    targets: [
        .target(
            name: "HTTPClient",
            dependencies: [
                .product(name: "Bytes", package: "swift-bytes"),
                .product(name: "HTTP", package: "swift-http"),
                .product(name: "HTTP1", package: "swift-http1"),
                .product(name: "Net", package: "swift-net"),
                .product(name: "ContentEncoding", package: "swift-content-encoding"),
                .product(name: "WebPKI", package: "swift-webpki"),
                .product(name: "WebPKIRoots", package: "swift-webpki-roots"),
                .product(name: "TLS", package: "swift-tls")
            ]
        ),
        .testTarget(
            name: "HTTPClientTests",
            dependencies: [
                "HTTPClient",
                .product(name: "ContentEncoding", package: "swift-content-encoding"),
                .product(name: "WebPKI", package: "swift-webpki"),
                .product(name: "TLS", package: "swift-tls")
            ],
            exclude: ["Fixtures"]
        )
    ]
)
