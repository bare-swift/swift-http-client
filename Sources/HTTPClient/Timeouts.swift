// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Net

/// The deadlines that outlive one phase: the whole call and the current request.
struct Deadlines: Sendable {
    var global: ContinuousClock.Instant?
    var perCall: ContinuousClock.Instant?
}

/// Runs a socket operation under the tightest of the deadlines that apply.
///
/// With no deadline, the operation runs directly; the task group costs
/// something on every read, and the defaults set no timeouts.
func run<T: Sendable>(
    _ phase: TimeoutPhase,
    until phaseDeadline: ContinuousClock.Instant?,
    _ deadlines: Deadlines,
    _ operation: @escaping @Sendable () async throws(NetError) -> T
) async throws(ClientError) -> T {
    try await run(phase, until: phaseDeadline, deadlines) { () throws(TransportError) in
        do throws(NetError) { return try await operation() } catch { throw .net(error) }
    }
}

/// ``run(_:until:_:_:)`` for an operation on a ``Connection``, which can
/// also fail in TLS.
func run<T: Sendable>(
    _ phase: TimeoutPhase,
    until phaseDeadline: ContinuousClock.Instant?,
    _ deadlines: Deadlines,
    _ operation: @escaping @Sendable () async throws(TransportError) -> T
) async throws(ClientError) -> T {
    if phaseDeadline == nil && deadlines.perCall == nil && deadlines.global == nil {
        // The default: no timeouts, no task group.
        do {
            return try await operation()
        } catch {
            throw error.clientError
        }
    }
    var tightest: (TimeoutPhase, ContinuousClock.Instant)?
    func consider(_ p: TimeoutPhase, _ d: ContinuousClock.Instant?) {
        guard let d else { return }
        if tightest == nil || d < tightest!.1 { tightest = (p, d) }
    }
    consider(phase, phaseDeadline)
    consider(.perCall, deadlines.perCall)
    consider(.global, deadlines.global)
    guard let (which, deadline) = tightest else {
        do { return try await operation() } catch { throw error.clientError }
    }
    let left = deadline - .now
    if left <= .zero { throw .timeout(which) }
    // Races the operation against a sleep, as Net's `withTimeout` does: a
    // timed-out operation is cancelled, and the socket stays open.
    do {
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try? await Task.sleep(for: left)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else {
                throw TimedOut(phase: which)
            }
            return value
        }
    } catch let error as TimedOut {
        throw .timeout(error.phase)
    } catch let error as TransportError {
        throw error.clientError
    } catch {
        if Task.isCancelled { throw .cancelled }
        throw .timeout(which)
    }
}

private struct TimedOut: Error {
    var phase: TimeoutPhase
}

extension Config.Timeouts {
    /// When `phase` runs out if it starts now.
    func deadline(_ phase: TimeoutPhase) -> ContinuousClock.Instant? {
        duration(phase).map { .now + $0 }
    }
}
