import Foundation

/// Phase machine for `HarmonyResponseParser.StreamingParser`.
/// The parser records one step per token when `recordTrace` is set.
/// `allows` is the relation those steps have to satisfy.
enum HarmonyParserFSM {
    enum State: String, Equatable {
        case preamble, roleHeader, header, constrain, body, terminal, failed
    }

    enum Token: String, Equatable {
        case ordinary, start, channel, message, constrain, end, returnToken, call
    }

    static func classify(_ tokenID: Int) -> Token {
        switch tokenID {
        case HarmonyResponseParser.startTokenID: return .start
        case HarmonyResponseParser.channelTokenID: return .channel
        case HarmonyResponseParser.messageTokenID: return .message
        case HarmonyResponseParser.constrainTokenID: return .constrain
        case HarmonyResponseParser.endTokenID: return .end
        case HarmonyResponseParser.returnTokenID: return .returnToken
        case HarmonyResponseParser.callTokenID: return .call
        default: return .ordinary
        }
    }

    /// Ordinary header and body bytes may fail closed when a stop candidate
    /// matches. A terminator leaves the body only when the channel accepts it.
    static func allows(from: State, token: Token, to: State) -> Bool {
        if from == .failed { return false }
        if from == .terminal { return to == .failed }
        switch (from, token, to) {
        case (.preamble, .start, .roleHeader),
             (.preamble, .channel, .header),
             (.preamble, .ordinary, .preamble):
            return true
        case (.preamble, _, .failed):
            return true
        case (.roleHeader, .channel, .header),
             (.roleHeader, .ordinary, .roleHeader),
             (.roleHeader, .ordinary, .failed):
            return true
        case (.roleHeader, _, .failed):
            return true
        case (.header, .message, .body),
             (.header, .constrain, .constrain),
             (.header, .ordinary, .header),
             (.header, .ordinary, .failed):
            return true
        case (.header, _, .failed):
            return true
        case (.constrain, .message, .body),
             (.constrain, .ordinary, .constrain),
             (.constrain, .ordinary, .failed):
            return true
        case (.constrain, _, .failed):
            return true
        case (.body, .ordinary, .body),
             (.body, .ordinary, .failed),
             (.body, .end, .preamble),
             (.body, .end, .failed),
             (.body, .returnToken, .terminal),
             (.body, .returnToken, .failed),
             (.body, .call, .preamble),
             (.body, .call, .failed):
            return true
        case (.body, _, .failed):
            return true
        default:
            return false
        }
    }
}

struct HarmonyParserTransition: Equatable {
    var from: HarmonyParserFSM.State
    var token: HarmonyParserFSM.Token
    var to: HarmonyParserFSM.State
}

/// Test hook the scheduler calls at cancel, KV release, and native-MTP round
/// boundaries. Nil in production, so the call is a single compare.
enum RowLifecycleTrace {
    nonisolated(unsafe) static var sink: ((String?, String) -> Void)?

    static func note(_ requestID: String?, _ event: String) {
        sink?(requestID, event)
    }
}

/// Eight-slot unit model. Counts match `RowKVMTP.tla`: one unit while
/// admitted, a second borrowed for an open proposal, returned on accept,
/// reject, or cancel. This is not `PagedKVEngine.reservedBlocks`.
/// Proposal scratch is 0 tokens, and a preempted scheduler row has already
/// released its blocks. The trace tests drive this pool. The scheduler
/// only emits event names.
struct RowLifecyclePool {
    static let slotCount = 8

    enum Phase: String, Equatable {
        case empty = "e"
        case admitted = "a"
        case prefilling = "f"
        case decoding = "d"
        case mtp = "m"
        case rewinding = "w"
        case preempted = "p"
        case cancelling = "c"
        case released = "z"
    }

    enum Event: String, Equatable {
        case admit, beginPrefill, prefillDone, propose, accept, reject
        case rewindDone, preempt, resume, cancel, release
    }

    struct Row: Equatable {
        var phase: Phase = .empty
        var blocks = 0
        var prefixRefs = 0
        /// NativeMTPRoundMachine phase. "idle" except while a proposal is open.
        var round = "idle"
    }

    struct Step: Equatable {
        var slot: Int
        var from: Phase
        var event: Event
        var to: Phase
    }

    private(set) var rows: [Row]
    private(set) var freeBlocks: Int
    let totalBlocks: Int
    private(set) var trace: [Step] = []
    var recordTrace = true

    init(totalBlocks: Int = 8) {
        rows = Array(repeating: Row(), count: Self.slotCount)
        self.totalBlocks = totalBlocks
        freeBlocks = totalBlocks
    }

    static func allows(from: Phase, event: Event, to: Phase) -> Bool {
        switch (from, event, to) {
        case (.empty, .admit, .admitted), (.released, .admit, .admitted):
            return true
        case (.admitted, .beginPrefill, .prefilling):
            return true
        case (.prefilling, .prefillDone, .decoding):
            return true
        case (.decoding, .propose, .mtp):
            return true
        case (.mtp, .accept, .decoding):
            return true
        case (.mtp, .reject, .rewinding):
            return true
        case (.rewinding, .rewindDone, .decoding):
            return true
        case (.prefilling, .preempt, .preempted), (.decoding, .preempt, .preempted):
            return true
        case (.preempted, .resume, .decoding):
            return true
        case (.admitted, .cancel, .cancelling),
             (.prefilling, .cancel, .cancelling),
             (.decoding, .cancel, .cancelling),
             (.mtp, .cancel, .cancelling),
             (.rewinding, .cancel, .cancelling),
             (.preempted, .cancel, .cancelling):
            return true
        case (.cancelling, .release, .released):
            return true
        default:
            return false
        }
    }

    mutating func apply(slot: Int, _ event: Event) -> Bool {
        guard rows.indices.contains(slot) else { return false }
        let before = rows[slot]
        guard let after = Self.step(before, event, free: freeBlocks) else { return false }
        guard Self.allows(from: before.phase, event: event, to: after.phase) else { return false }
        freeBlocks -= after.blocks - before.blocks
        rows[slot] = after
        if recordTrace {
            trace.append(Step(slot: slot, from: before.phase, event: event, to: after.phase))
        }
        return true
    }

    func invariantsHold() -> Bool {
        let used = rows.reduce(0) { $0 + $1.blocks }
        if used + freeBlocks != totalBlocks || freeBlocks < 0 || used < 0 {
            return false
        }
        for row in rows {
            if row.blocks < 0 || row.prefixRefs < 0 { return false }
            switch row.phase {
            case .empty, .released:
                if row.blocks != 0 || row.prefixRefs != 0 || row.round != "idle" { return false }
            case .admitted, .prefilling, .rewinding:
                if row.blocks != 1 || row.prefixRefs != 1 || row.round != "idle" { return false }
            case .mtp:
                if row.blocks != 2 || row.prefixRefs != 1 || row.round != "proposed" { return false }
            case .decoding, .preempted, .cancelling:
                if row.blocks != 1 || row.prefixRefs != 1 || row.round != "idle" { return false }
            }
        }
        return true
    }

    private static func step(_ row: Row, _ event: Event, free: Int) -> Row? {
        var next = row
        switch event {
        case .admit:
            guard row.phase == .empty || row.phase == .released, row.blocks == 0, free >= 1 else { return nil }
            next.phase = .admitted
            next.blocks = 1
            next.prefixRefs = 1
        case .beginPrefill:
            guard row.phase == .admitted else { return nil }
            next.phase = .prefilling
        case .prefillDone:
            guard row.phase == .prefilling else { return nil }
            next.phase = .decoding
        case .propose:
            guard row.phase == .decoding, row.blocks == 1, free >= 1 else { return nil }
            guard NativeMTPRoundMachine.allows(from: row.round, event: "propose", to: "proposed") else { return nil }
            next.phase = .mtp
            next.blocks = 2
            next.round = "proposed"
        case .accept:
            guard row.phase == .mtp, row.blocks == 2 else { return nil }
            guard NativeMTPRoundMachine.allows(from: row.round, event: "verify", to: "verifying"),
                  NativeMTPRoundMachine.allows(from: "verifying", event: "accept", to: "accepted"),
                  NativeMTPRoundMachine.allows(from: "accepted", event: "reset", to: "idle") else { return nil }
            next.phase = .decoding
            next.blocks = 1
            next.round = "idle"
        case .reject:
            guard row.phase == .mtp, row.blocks == 2 else { return nil }
            guard NativeMTPRoundMachine.allows(from: row.round, event: "verify", to: "verifying"),
                  NativeMTPRoundMachine.allows(from: "verifying", event: "reject", to: "rewound"),
                  NativeMTPRoundMachine.allows(from: "rewound", event: "reset", to: "idle") else { return nil }
            next.phase = .rewinding
            next.blocks = 1
            next.round = "idle"
        case .rewindDone:
            guard row.phase == .rewinding, row.blocks == 1 else { return nil }
            next.phase = .decoding
        case .preempt:
            guard row.phase == .prefilling || row.phase == .decoding else { return nil }
            next.phase = .preempted
        case .resume:
            guard row.phase == .preempted else { return nil }
            next.phase = .decoding
        case .cancel:
            guard row.phase == .admitted || row.phase == .prefilling || row.phase == .decoding
                || row.phase == .mtp || row.phase == .rewinding || row.phase == .preempted else { return nil }
            if row.phase == .mtp {
                guard NativeMTPRoundMachine.allows(from: row.round, event: "cancel", to: "rewound") else { return nil }
                next.blocks = 1
                next.round = "idle"
            }
            next.phase = .cancelling
        case .release:
            guard row.phase == .cancelling else { return nil }
            next.phase = .released
            next.blocks = 0
            next.prefixRefs = 0
        }
        return next
    }
}
