// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes

/// What a request sends after its head: nothing, a buffer, or a stream.
///
/// The port of ureq's `SendBody`.
public struct RequestBody: Sendable {
    enum Kind: Sendable {
        case empty
        case bytes(Bytes)
        case stream(length: Int?, next: @Sendable () async throws -> Bytes?)
    }

    let kind: Kind
    let contentType: String?

    /// No body. `POST`, `PUT` and `PATCH` send `Content-Length: 0`.
    public static let empty = RequestBody(kind: .empty, contentType: nil)

    /// A body held in memory, sent with `Content-Length`. `contentType` is
    /// sent as `Content-Type` when the request has none.
    public static func bytes(_ bytes: Bytes, contentType: String? = nil) -> RequestBody {
        RequestBody(kind: .bytes(bytes), contentType: contentType)
    }

    /// A body sent as `UTF-8` text.
    public static func text(_ string: String, contentType: String? = "text/plain; charset=utf-8") -> RequestBody {
        RequestBody(kind: .bytes(Bytes(Array(string.utf8))), contentType: contentType)
    }

    /// A body produced piece by piece: `next` returns the next piece, or `nil`
    /// at the end. With a `length`, it is sent with `Content-Length` and must
    /// produce exactly that many bytes; without one, it is sent with chunked
    /// transfer coding.
    ///
    /// A stream can be sent once. A redirect that would resend it, or a retry
    /// on a stale pooled connection, is not attempted.
    public static func stream(
        length: Int?, contentType: String? = nil, _ next: @escaping @Sendable () async throws -> Bytes?
    ) -> RequestBody {
        RequestBody(kind: .stream(length: length, next: next), contentType: contentType)
    }

    /// Whether the body can be sent again, for a retry.
    var isReplayable: Bool {
        if case .stream = kind { return false }
        return true
    }

    var isEmpty: Bool {
        switch kind {
        case .empty: true
        case .bytes(let b): b.isEmpty
        case .stream(let length, _): length == 0
        }
    }
}
