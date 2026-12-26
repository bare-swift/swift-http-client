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
/// With no deadline, the operation runs directly; `withTimeout` and its task
/// group cost something on every read, and the defaults set no timeouts.
func run<T: Sendable>(
    _ phase: TimeoutPhase,
    until phaseDeadline: ContinuousClock.Instant?,
    _ deadlines: Deadlines,
    _ operation: @escaping @Sendable () async throws(NetError) -> T
) async throws(ClientError) -> T {
    if phaseDeadline == nil && deadlines.perCall == nil && deadlines.global == nil {
        // The default: no timeouts, no task group.
        do {
            return try await operation()
        } catch {
            throw ClientError(error)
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
    do {
        guard let (which, deadline) = tightest else { return try await operation() }
        let left = deadline - .now
        if left <= .zero { throw TimedOut(phase: which) }
        do {
            return try await withTimeout(left, operation: operation)
        } catch .timedOut {
            throw TimedOut(phase: which)
        }
    } catch let error as TimedOut {
        throw .timeout(error.phase)
    } catch let error as NetError {
        throw ClientError(error)
    } catch {
        throw .net(.timedOut)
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
