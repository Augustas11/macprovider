import Foundation
import MacProviderCore

/// The runtime side of #2772: unload the served language model for an
/// operator pause and reload it through the verified restoration path.
protocol OperatorPauseReleasableRuntime: AnyObject, Sendable {
    /// True when this call released the weights.
    func releaseForOperatorPause() async throws -> Bool
    /// True when this call (or one it joined) reloaded weights a pause released.
    @discardableResult
    func restoreAfterOperatorPause() async throws -> Bool
    var isReleasedForOperatorPause: Bool { get async }
    var isLoaded: Bool { get async }
}

extension ModelRuntime: OperatorPauseReleasableRuntime {}

/// #2772: a paused provider returns its model memory. Pause releases the
/// weights once buyers have drained; a local request while paused reloads
/// them on demand (an operator pause stops network buyers only); a model
/// reloaded that way is released again once it has been idle for
/// `idleReleaseSeconds`; resume reloads before routing reopens.
///
/// Every release and reload runs one at a time, in call order.
actor OperatorPauseModelRelease {
    /// The warm set's primary of the moment (SPEC-011 R-3.10.3), else the boot runtime.
    private let currentRuntime: @Sendable () -> (any OperatorPauseReleasableRuntime)?
    /// The runtime this controller released; restoration targets it even if
    /// the primary changed since.
    private var releasedRuntime: (any OperatorPauseReleasableRuntime)?
    private let providerStatus: ProviderStatus
    private let idleReleaseSeconds: Double
    private let pollNanoseconds: UInt64
    private let restoreAttempts: Int
    private let retryNanoseconds: UInt64
    private let log: @Sendable ([String: Any]) -> Void
    private var paused = false
    /// The pause found work in flight; release as soon as it ends rather than
    /// after the idle threshold.
    private var releasePending = false
    private var releaseFailures = 0
    private static let maximumReleaseAttempts = 3
    private var tail: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?

    static let defaultIdleReleaseSeconds: Double = 300

    init(
        runtime: @escaping @Sendable () -> (any OperatorPauseReleasableRuntime)?,
        providerStatus: ProviderStatus,
        idleReleaseSeconds: Double = OperatorPauseModelRelease.defaultIdleReleaseSeconds,
        pollSeconds: Double = 30,
        restoreAttempts: Int = 3,
        retrySeconds: Double = 0.25,
        log: @escaping @Sendable ([String: Any]) -> Void
    ) {
        self.currentRuntime = runtime
        self.providerStatus = providerStatus
        self.idleReleaseSeconds = max(0, idleReleaseSeconds)
        self.pollNanoseconds = UInt64(max(0.001, pollSeconds) * 1_000_000_000)
        self.restoreAttempts = max(1, restoreAttempts)
        self.retryNanoseconds = UInt64(max(0, retrySeconds) * 1_000_000_000)
        self.log = log
    }

    /// Called once the pause is durable and buyers have drained.
    func operatorPaused() async {
        paused = true
        releaseFailures = 0
        startIdleReleaseLoop()
        await serialized { await $0.releaseIfStillPaused(trigger: "operator_paused") }
    }

    /// Called before the pause fence is cleared, so routing reopens only on a
    /// loaded model. False when the released model could not be reloaded:
    /// the provider then stays paused (the caller rejects the resume) and
    /// keeps the release so a later resume or local request retries.
    @discardableResult
    func operatorResuming() async -> Bool {
        await serialized { await $0.restoreForResume() }
    }

    /// Restores, then runs `base` (the resume that clears the pause fence) in
    /// the same serialized step, so no release can start in between.
    func operatorResume(
        through base: @escaping @Sendable () async -> ProviderControlCommandResult
    ) async -> ProviderControlCommandResult {
        await serialized { controller in
            guard await controller.restoreForResume() else { return .rejected("model_reload_failed") }
            return await base()
        }
    }

    private func restoreForResume() async -> Bool {
        await restore(trigger: "operator_resumed")
        if let pinned = releasedRuntime, await pinned.isReleasedForOperatorPause {
            return false
        }
        paused = false
        releasePending = false
        idleTask?.cancel()
        idleTask = nil
        return true
    }

    /// The pause-time local admission hook.
    func reloadForLocalUse() async {
        guard paused else { return }
        await serialized { controller in
            guard await controller.paused else { return }
            // Counts as activity, so the idle release cannot undo this reload
            // before the waiting local request is admitted.
            await controller.providerStatus.noteRealRequestStart()
            await controller.restore(trigger: "local_request_while_paused")
            // Again once loaded: a slow reload must not already look idle.
            await controller.providerStatus.noteRealRequestStart()
        }
    }

    func isPausedForTest() -> Bool { paused }

    func idleReleaseTickForTest() async {
        await idleReleaseTick()
    }

    // MARK: - Private

    @discardableResult
    private func serialized<T: Sendable>(
        _ body: @escaping @Sendable (OperatorPauseModelRelease) async -> T
    ) async -> T {
        let previous = tail
        let task = Task { [self] () -> T in
            await previous?.value
            return await body(self)
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private func releaseIfStillPaused(trigger: String) async {
        guard paused, await clearStaleRelease(), let runtime = currentRuntime() else { return }
        let alreadyReleased = await runtime.isReleasedForOperatorPause
        guard paused, !alreadyReleased else { return }
        // Local work keeps running through a pause; never unload under it.
        guard await providerStatus.beginOperatorPauseModelRelease() else {
            releasePending = true
            return
        }
        guard paused else {
            await providerStatus.endOperatorPauseModelRelease()
            return
        }
        do {
            let released = try await runtime.releaseForOperatorPause()
            await providerStatus.endOperatorPauseModelRelease()
            releasePending = false
            releaseFailures = 0
            if released {
                releasedRuntime = runtime
                log(["event": "operator_pause_model_released", "trigger": trigger])
            }
        } catch let error as APIError where error.code == "local_creative_hold_unavailable" {
            // Busy switching or draining: not a failure, retry when idle.
            await providerStatus.endOperatorPauseModelRelease()
            releasePending = true
        } catch {
            await providerStatus.endOperatorPauseModelRelease()
            // Retry from the idle loop a bounded number of times, so a model
            // that cannot be released does not log every poll.
            releaseFailures += 1
            releasePending = releaseFailures < Self.maximumReleaseAttempts
            log([
                "event": "operator_pause_model_release_failed",
                "trigger": trigger,
                "error_class": String(describing: type(of: error)),
            ])
        }
    }

    private func restore(trigger: String) async {
        guard let runtime = releasedRuntime else { return }
        let stillReleased = await runtime.isReleasedForOperatorPause
        guard stillReleased else {
            // A creative hold took over the restore target, or a switch reloaded.
            releasedRuntime = nil
            return
        }
        for attempt in 1...restoreAttempts {
            do {
                let restored = try await runtime.restoreAfterOperatorPause()
                releasedRuntime = nil
                if restored {
                    releaseFailures = 0
                    log(["event": "operator_pause_model_restored", "trigger": trigger])
                }
                return
            } catch {
                log([
                    "event": "operator_pause_model_restore_failed",
                    "trigger": trigger,
                    "attempt": attempt,
                    "error_class": String(describing: type(of: error)),
                ])
                if attempt < restoreAttempts {
                    try? await Task.sleep(nanoseconds: retryNanoseconds)
                }
            }
        }
    }

    /// True when nothing this controller released is still unloaded. A
    /// creative hold that took over the restore target, or a model switch,
    /// reloads the weights without this controller; forget that release.
    private func clearStaleRelease() async -> Bool {
        guard let pinned = releasedRuntime else { return true }
        let stillReleased = await pinned.isReleasedForOperatorPause
        if stillReleased { return false }
        if releasedRuntime === pinned { releasedRuntime = nil }
        return releasedRuntime == nil
    }

    private func startIdleReleaseLoop() {
        guard idleTask == nil else { return }
        let interval = pollNanoseconds
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
                await self?.idleReleaseTick()
            }
        }
    }

    /// Releases the model once nothing is using it: as soon as work in flight
    /// at pause ends, or after `idleReleaseSeconds` for a model a local
    /// request (or a finished image hold) reloaded while paused.
    private func idleReleaseTick() async {
        guard paused else { return }
        let fenced = await providerStatus.operatorPauseFence
        let creativeHold = await providerStatus.localCreativeHold
        let busy = await providerStatus.hasInferenceWork()
        let idleSeconds = await providerStatus.secondsSinceLastActivityOrPrewarm(now: Date())
        guard await clearStaleRelease(), let runtime = currentRuntime() else { return }
        let released = await runtime.isReleasedForOperatorPause
        let loaded = await runtime.isLoaded
        guard paused, fenced, !creativeHold, !busy, !released, loaded,
              releaseFailures < Self.maximumReleaseAttempts,
              releasePending || idleSeconds >= idleReleaseSeconds else { return }
        await serialized { await $0.releaseIfStillPaused(trigger: "operator_pause_idle") }
    }
}
