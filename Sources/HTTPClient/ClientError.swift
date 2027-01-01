// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP1
import Net
import TLS

/// Every error the client throws (RFC-0056 D6).
///
/// The enum is not frozen: later releases may add cases, so a `switch` over
/// it needs a `default` branch.
public enum ClientError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The response status was 4xx or 5xx and ``Config/httpStatusAsError`` is on.
    case status(Int)
    /// The URI could not be parsed, or has no host, or a scheme other than
    /// `http` or `https`.
    case badURI(String)
    /// The TLS connection failed: the handshake, the server's certificate,
    /// or a record from the server. `TLSError.invalidCertificate`
    /// says why a certificate was refused.
    case tls(TLSError)
    /// The host name doesn't resolve.
    case hostNotFound(String)
    /// A socket operation failed.
    case net(NetError)
    /// The server's response broke HTTP/1.1, or the request could not be encoded.
    case http(HTTP1Error)
    /// A timeout ran out. The phase says which.
    case timeout(TimeoutPhase)
    /// The server redirected more than ``Config/maxRedirects`` times, and
    /// ``Config/maxRedirectsWillError`` is on.
    case tooManyRedirects
    /// The decoded response body is longer than `limit` bytes.
    case bodyTooLarge(limit: Int)
    /// The response body could not be decompressed.
    case decompression(String)
    /// The server closed the connection before the response was complete.
    case connectionClosed
    /// The calling task was cancelled.
    case cancelled
    /// A ``RequestBody/stream(length:contentType:_:)`` closure threw, or produced a
    /// different number of bytes than its `length`.
    case requestBody(String)

    public var description: String {
        switch self {
        case .status(let code): "http status: \(code)"
        case .badURI(let why): "bad uri: \(why)"
        case .tls(let error): "tls: \(error)"
        case .hostNotFound(let host): "host not found: \(host)"
        case .net(let error): "\(error)"
        case .http(let error): "\(error)"
        case .timeout(let phase): "timeout: \(phase)"
        case .tooManyRedirects: "too many redirects"
        case .bodyTooLarge(let limit): "body larger than limit: \(limit)"
        case .decompression(let why): "decompression failed: \(why)"
        case .connectionClosed: "connection closed before the response was complete"
        case .cancelled: "cancelled"
        case .requestBody(let why): "request body: \(why)"
        }
    }

    init(_ error: NetError) {
        switch error {
        case .cancelled: self = .cancelled
        case .hostNotFound(let host): self = .hostNotFound(host)
        default: self = .net(error)
        }
    }
}

/// The phase a ``ClientError/timeout(_:)`` ran out in, matching ureq's `Timeout`.
public enum TimeoutPhase: Sendable, Hashable, CustomStringConvertible {
    /// ``Config/Timeouts/global``: the whole call, from the first request to the end of the body.
    case global
    /// ``Config/Timeouts/perCall``: one request and response in a redirect chain.
    case perCall
    /// Resolving the host name.
    case resolve
    /// Opening the TCP connection.
    case connect
    /// Writing the request head.
    case sendRequest
    /// Waiting for `100 Continue` before sending the body.
    case await100
    /// Writing the request body.
    case sendBody
    /// Reading the response head.
    case recvResponse
    /// Reading the response body, in total.
    case recvBody

    public var description: String {
        switch self {
        case .global: "global"
        case .perCall: "per call"
        case .resolve: "resolve"
        case .connect: "connect"
        case .sendRequest: "send request"
        case .await100: "await 100"
        case .sendBody: "send body"
        case .recvResponse: "receive response"
        case .recvBody: "receive body"
        }
    }
}
