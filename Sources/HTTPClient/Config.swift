// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP1
import Net
import TLS
import WebPKIRoots

/// How an ``Agent`` behaves. The defaults are ureq's (RFC-0056 D3).
public struct Config: Sendable {
    /// Throw ``ClientError/status(_:)`` for a 4xx or 5xx response. Default `true`.
    public var httpStatusAsError = true
    /// How many redirects to follow. `0` returns redirects instead of following them. Default 10.
    public var maxRedirects = 10
    /// Throw ``ClientError/tooManyRedirects`` when a chain is longer than
    /// ``maxRedirects``, rather than return its last redirect. Default `true`.
    public var maxRedirectsWillError = true
    /// Whether `Authorization` survives a redirect. Default `.never`.
    public var redirectAuthHeaders: RedirectAuthHeaders = .never
    /// Record every URI of a redirect chain in ``ClientResponse/redirectHistory``. Default `false`.
    public var saveRedirectHistory = false
    /// The `User-Agent` sent when the request has none. `nil` sends none.
    public var userAgent: String? = "bare-swift-http-client/\(HTTPClientVersion.current)"
    /// The `Accept` sent when the request has none. `nil` sends none. Default `*/*`.
    public var accept: String? = "*/*"
    /// The `Accept-Encoding` sent when the request has none. `nil` sends none.
    ///
    /// When the client adds this header, it also decodes the response body and
    /// removes `Content-Encoding` and `Content-Length` from the response head.
    /// When the request carries its own `Accept-Encoding`, the body is returned
    /// as the server sent it. Default `gzip, deflate, br`.
    public var acceptEncoding: String? = "gzip, deflate, br"
    /// Timeouts for each phase of a call. All `nil` by default.
    public var timeouts = Timeouts()
    /// The longest response head accepted, in bytes. Default 64 KiB.
    public var maxResponseHeaderSize = 64 * 1024
    /// The most idle connections kept in the pool. `0` turns pooling off. Default 10.
    public var maxIdleConnections = 10
    /// The most idle connections kept for one host and port. Default 3.
    public var maxIdleConnectionsPerHost = 3
    /// How long an idle connection may wait in the pool. Default 15 seconds.
    public var maxIdleAge: Duration = .seconds(15)
    /// Set `TCP_NODELAY` on new connections. Default `true`.
    public var noDelay = true
    /// Which address families to connect over. Default `.any`.
    public var ipFamily: IPFamily = .any
    /// Allow methods that HTTP/1.1 does not define, such as `PROPFIND`. Default `false`.
    public var allowNonStandardMethods = false
    /// The TLS settings for `https` URIs. The default trusts the Mozilla
    /// root store (swift-webpki-roots) and offers ALPN `http/1.1`.
    ///
    /// The agent always offers `http/1.1` over ALPN, whatever this sets:
    /// it speaks no other protocol.
    public var tls: TLS.ClientConfig = Config.defaultTLS

    /// TLS 1.3 against the Mozilla roots, built once.
    static let defaultTLS = TLS.ClientConfig(trustAnchors: WebPKIRoots.tlsServerRoots)

    /// The defaults.
    public init() {}

    /// Per-phase timeouts, as in ureq. `nil` means no limit.
    ///
    /// ``global`` covers the whole call, from the first byte sent to the last
    /// byte of the body read; ``perCall`` covers each request and response in
    /// a redirect chain. The phase timeouts cover one phase each. When several
    /// apply, the one that runs out first is reported.
    public struct Timeouts: Sendable, Hashable {
        public var global: Duration?
        public var perCall: Duration?
        public var resolve: Duration?
        public var connect: Duration?
        public var sendRequest: Duration?
        /// How long to wait for `100 Continue` before sending the body anyway.
        /// Default 1 second, as in ureq.
        public var await100: Duration? = .seconds(1)
        public var sendBody: Duration?
        public var recvResponse: Duration?
        /// The whole body, not each read.
        public var recvBody: Duration?

        public init(
            global: Duration? = nil, perCall: Duration? = nil, resolve: Duration? = nil,
            connect: Duration? = nil, sendRequest: Duration? = nil, await100: Duration? = .seconds(1),
            sendBody: Duration? = nil, recvResponse: Duration? = nil, recvBody: Duration? = nil
        ) {
            self.global = global
            self.perCall = perCall
            self.resolve = resolve
            self.connect = connect
            self.sendRequest = sendRequest
            self.await100 = await100
            self.sendBody = sendBody
            self.recvResponse = recvResponse
            self.recvBody = recvBody
        }

        func duration(_ phase: TimeoutPhase) -> Duration? {
            switch phase {
            case .global: global
            case .perCall: perCall
            case .resolve: resolve
            case .connect: connect
            case .sendRequest: sendRequest
            case .await100: await100
            case .sendBody: sendBody
            case .recvResponse: recvResponse
            case .recvBody: recvBody
            }
        }
    }
}

/// The package version, sent in the default `User-Agent`.
public enum HTTPClientVersion {
    /// `0.2.0`.
    public static let current = "0.2.0"
}
