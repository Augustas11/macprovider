import Foundation
import MacProviderCore
import MLX
import MLXLMCommon

/// SPEC-018 §3.12 (v0.3.30), issue #2677: GLM reasoning that collapses into
/// a short repeated cycle (`hmm hmm hmm`) runs to `max_tokens` and holds a
/// serving slot for minutes. This guard watches reasoning tokens only, from
/// the open `<think>` to the first `</think>`, and closes the block itself
/// when a cycle of period 1...8 keeps repeating, so the model answers.
///
/// A loop is a run of tokens that each equal the token `p` positions earlier.
/// When such a run reaches `repeatRunThreshold` tokens, the token
/// `forcedTokenDelay` positions later is replaced by the template's
/// `</think>` control token. The delay is the serial decoder's pipeline
/// depth: when a token reaches the host, the next position is already
/// queued. Every path a guarded request can take (the serial `TokenIterator`,
/// continuous batching and its native-MTP rounds) applies the same delay, so
/// one request yields the same tokens on each. The serial native-MTP and
/// draft-model iterators never serve one (SPEC-018 §3.12). The forced token lands
/// `256 + p` tokens after the loop began.
///
/// The guard is a pure value fed one committed token at a time. Content and
/// tool calls after `</think>` are never inspected.
struct ReasoningLoopGuard: Sendable, Equatable {
    static let maximumPeriod = 8
    static let repeatRunThreshold = 255
    static let forcedTokenDelay = 2

    /// Emergency kill switch, read once per process.
    static let disabledByEnvironment = ReasoningLoopGuard.isDisabled(environment: ProcessInfo.processInfo.environment)

    /// Whether `environment` turns the guard off
    /// (`MACPROVIDER_REASONING_LOOP_GUARD_OFF=1`, exactly).
    static func isDisabled(environment: [String: String]) -> Bool {
        environment["MACPROVIDER_REASONING_LOOP_GUARD_OFF"] == "1"
    }

    let closeTokenID: Int
    /// Output position of the next committed token.
    private(set) var position = 0
    /// Still inside the open think block.
    private(set) var reasoning = true
    /// Position that must carry `</think>`, once the guard has fired.
    private(set) var forcedPosition: Int?
    /// Position where the guard replaced a sampled token with `</think>`;
    /// nil when the model sampled `</think>` there itself.
    private(set) var cutPosition: Int?
    private var recent: [Int] = []
    private var runs = [Int](repeating: 0, count: ReasoningLoopGuard.maximumPeriod)

    init(closeTokenID: Int) {
        self.closeTokenID = closeTokenID
    }

    /// The guard for a request whose rendered prompt leaves a GLM `<think>`
    /// open and whose tokenizer has `</think>` as a control token; nil
    /// otherwise, and always nil when `disabled` (the kill switch).
    static func forRequest(
        _ request: ChatCompletionRequest,
        tokenizer: any MLXLMCommon.Tokenizer,
        disabled: Bool = ReasoningLoopGuard.disabledByEnvironment
    ) -> ReasoningLoopGuard? {
        guard !disabled,
              request.outputTraits.reasoningOpen,
              ModelRuntime.toolGrammar(for: request) == .glm,
              let closeTokenID = ControlTokenTable.of(tokenizer)?.idsByText["</think>"]
        else { return nil }
        return ReasoningLoopGuard(closeTokenID: closeTokenID)
    }

    /// Commits the token sampled at the next position and returns the token
    /// the position carries: `</think>` at the forced position, the sampled
    /// token everywhere else.
    mutating func commit(_ sampled: Int) -> Int {
        let index = position
        position += 1
        guard reasoning else { return sampled }
        var token = sampled
        if forcedPosition == index {
            if sampled != closeTokenID { cutPosition = index }
            token = closeTokenID
        }
        if token == closeTokenID {
            reasoning = false
            forcedPosition = nil
            recent = []
            return token
        }
        for period in 1 ... Self.maximumPeriod {
            if recent.count >= period, recent[recent.count - period] == token {
                runs[period - 1] += 1
            } else {
                runs[period - 1] = 0
            }
        }
        recent.append(token)
        if recent.count > Self.maximumPeriod { recent.removeFirst() }
        if forcedPosition == nil, runs.contains(where: { $0 >= Self.repeatRunThreshold }) {
            forcedPosition = index + Self.forcedTokenDelay
        }
        return token
    }

    /// The most tokens a decoder may sample ahead of this guard such that a
    /// forced token can only fall on the last of them; nil once reasoning has
    /// ended. A batched window or prefill pause takes at most this many steps,
    /// so the scheduler replaces a forced token before any later step reads it.
    var maximumSampledRun: Int? {
        guard reasoning else { return nil }
        if let forcedPosition { return max(1, forcedPosition - position + 1) }
        let longest = runs.max() ?? 0
        return max(1, Self.repeatRunThreshold - longest + Self.forcedTokenDelay)
    }

    /// One native-MTP candidate (SPEC-048) committed at `roundIndex` of its
    /// round. A forced token replaces the candidate as a correction that
    /// commits only the proposals before it, so its own target column is not
    /// kept and the round ends there; the forced token is the next round's
    /// input, as any correction is.
    mutating func committing(
        _ candidate: NativeMTPTokenCandidate,
        roundIndex: Int
    ) -> (candidate: NativeMTPTokenCandidate, endsRound: Bool) {
        let token = commit(candidate.tokenID)
        guard token != candidate.tokenID else { return (candidate, false) }
        return (NativeMTPTokenCandidate(
            tokenID: token,
            source: .correction,
            cumulativeProposalCommitCount: roundIndex
        ), true)
    }

    /// The forced position of a finished output, by replaying it: where the
    /// guard requires `</think>` and the output carries it; nil when the
    /// guard never fired, or the block closed before the forced position.
    /// A replay cannot tell a forced `</think>` from one the model sampled
    /// there itself; the caller rules that out (`ReasoningLoopSerialReport`).
    func cutPosition(replaying tokens: [Int]) -> Int? {
        var replay = ReasoningLoopGuard(closeTokenID: closeTokenID)
        for (index, token) in tokens.enumerated() {
            let forced = replay.forcedPosition == index
            _ = replay.commit(token)
            guard replay.reasoning else { return forced && token == closeTokenID ? index : nil }
        }
        return nil
    }
}

/// The serial path's guard state (`TokenIterator`). The iterator queues the
/// next position before it reads the previous token on the host, so when
/// position `k` is processed only tokens up to `k - 2` are known. The guard
/// commits those, and at the forced position masks the logits to
/// `</think>` unless the still-pending token `k - 1` already is `</think>`;
/// that test runs on the device, so the pipeline never waits.
final class ReasoningLoopGuardSerialState: @unchecked Sendable {
    private let lock = NSLock()
    private var loopGuard: ReasoningLoopGuard
    /// Where the forced position's own choice is recorded for usage.
    private let report: ReasoningLoopSerialReport?
    /// Sampled tokens not yet committed to the guard, oldest first.
    private var pending: [MLXArray] = []
    private var sampledCount = 0

    init(_ loopGuard: ReasoningLoopGuard, report: ReasoningLoopSerialReport? = nil) {
        self.loopGuard = loopGuard
        self.report = report
    }

    func process(logits: MLXArray) -> MLXArray {
        lock.lock()
        defer { lock.unlock() }
        // Every pending token but the last was returned by the iterator, so
        // reading it does not wait on the device.
        while pending.count > 1, loopGuard.reasoning {
            _ = loopGuard.commit(pending.removeFirst().item(Int.self))
        }
        // After `</think>` the guard is done; stop reading tokens back.
        guard loopGuard.reasoning else {
            pending.removeAll()
            return logits
        }
        let closeTokenID = loopGuard.closeTokenID
        let vocabulary = logits.dim(-1)
        guard loopGuard.forcedPosition == sampledCount,
              let previous = pending.last,
              closeTokenID >= 0, closeTokenID < vocabulary
        else { return logits }
        // Whether the model's own most likely token here is `</think>`, kept
        // on the device until the request ends (SPEC-018 §3.12 usage).
        report?.noteForcedPosition(modelChoice: argMax(logits, axis: -1) .== MLXArray([Int32(closeTokenID)]))
        var values = [Float](repeating: -.infinity, count: vocabulary)
        values[closeTokenID] = 0
        let alreadyClosed = previous.reshaped([-1, 1]) .== MLXArray([Int32(closeTokenID)])
        return MLX.where(alreadyClosed, logits, MLXArray(values)).asType(logits.dtype)
    }

    func didSample(token: MLXArray) {
        lock.lock()
        defer { lock.unlock() }
        sampledCount += 1
        if loopGuard.reasoning { pending.append(token) }
    }

    /// An independent copy, for an iterator that runs a processor ahead and
    /// discards it (`LogitProcessor.copy()`).
    func copy() -> ReasoningLoopGuardSerialState {
        lock.lock()
        defer { lock.unlock() }
        let clone = ReasoningLoopGuardSerialState(loopGuard, report: report)
        clone.pending = pending
        clone.sampledCount = sampledCount
        return clone
    }
}

struct ReasoningLoopGuardLogitProcessor: LogitProcessor {
    let state: ReasoningLoopGuardSerialState

    mutating func prompt(_ prompt: MLXArray) {}

    func process(logits: MLXArray) -> MLXArray {
        state.process(logits: logits)
    }

    mutating func didSample(token: MLXArray) {
        state.didSample(token: token)
    }

    func copy() -> ReasoningLoopGuardLogitProcessor {
        ReasoningLoopGuardLogitProcessor(state: state.copy())
    }
}

/// One serial request's guard and what its processor saw at the forced
/// position, read when the request ends. The serial processor masks the
/// forced position before sampling, so the usage cut is ruled out there when
/// the model's own most likely token was already `</think>` (exactly the
/// model's own token under greedy decoding).
final class ReasoningLoopSerialReport: @unchecked Sendable {
    let loopGuard: ReasoningLoopGuard
    private let lock = NSLock()
    private var modelChoice: MLXArray?

    init(_ loopGuard: ReasoningLoopGuard) {
        self.loopGuard = loopGuard
    }

    func noteForcedPosition(modelChoice: MLXArray) {
        lock.lock()
        self.modelChoice = modelChoice
        lock.unlock()
    }

    /// The output position where the guard closed the block of the finished
    /// `generatedTokens`; nil when it never did, or when the model's own
    /// choice there was `</think>`.
    func cutPosition(generatedTokens: [Int]) -> Int? {
        guard let cut = loopGuard.cutPosition(replaying: generatedTokens) else { return nil }
        lock.lock()
        let choice = modelChoice
        lock.unlock()
        if let choice, choice.asArray(Bool.self).contains(true) { return nil }
        return cut
    }
}

extension GenerationComponents {
    /// The ordinary serial iterator's components with the request's loop
    /// guard appended, after every other processor. A fresh guard state per
    /// generation; every one reports to `report`.
    func appendingReasoningLoopGuard(_ report: ReasoningLoopSerialReport?) -> GenerationComponents {
        guard let report else { return self }
        return appendingLogitProcessor {
            ReasoningLoopGuardLogitProcessor(state: ReasoningLoopGuardSerialState(report.loopGuard, report: report))
        }
    }
}

extension ModelRuntime {
    /// Records where the loop guard closed a finished request's think block
    /// (usage `macprovider_reasoning_loop_cut`) and logs it once; nothing
    /// when `cut` is nil.
    static func noteReasoningLoopCut(at cut: Int?, path: String, on timeline: RequestTimeline) {
        guard let cut else { return }
        timeline.noteReasoningLoopCut(at: cut)
        FileHandle.standardError.write(Data("event=reasoning_loop_guard_cut path=\(path) position=\(cut)\n".utf8))
    }
}
