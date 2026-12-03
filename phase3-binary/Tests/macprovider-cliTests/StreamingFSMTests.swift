import XCTest
@testable import macprovider_cli

/// Replay the production parsers and the row machine against their transition
/// tables. Chunk splits of one token sequence must match a one-shot parse,
/// and every recorded step has to be a legal edge.
final class StreamingFSMTests: XCTestCase {
    private var decoded: [Int: String] = [:]
    private var nextID = 1_000

    override func setUp() {
        super.setUp()
        decoded = [:]
        nextID = 1_000
        RowLifecycleTrace.sink = nil
    }

    override func tearDown() {
        RowLifecycleTrace.sink = nil
        super.tearDown()
    }

    func testHarmonyChunkSplitsMatchOneShotAndStayInTable() {
        let ids = harmonyIDs()
        let once = parseHarmony(ids)
        XCTAssertEqual(once.status, .parsed)
        XCTAssertEqual(once.content, "Hello, world")
        XCTAssertEqual(once.toolCalls.map(\.functionName), ["lookup"])

        for cut in 0...ids.count {
            var parser = makeHarmonyParser()
            _ = parser.parse(newTokenIDs: Array(ids.prefix(cut)))
            let split = parser.parse(newTokenIDs: Array(ids.dropFirst(cut)))
            assertSameHarmony(split, once)
            assertHarmonyTrace(parser)
        }
    }

    func testHarmonyTokenAfterReturnFailsClosedWithNoToolCalls() {
        var ids = harmonyIDs()
        ids.append(text("more"))
        var parser = makeHarmonyParser()
        let parsed = parser.parse(newTokenIDs: ids)
        XCTAssertEqual(parsed.status, .malformed)
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertNil(parsed.content)
        assertHarmonyTrace(parser)
        XCTAssertEqual(parser.trace.last?.to, .failed)
        XCTAssertEqual(parser.trace.last?.from, .terminal)
    }

    func testHarmonyRandomTokensStayInTransitionTable() {
        let bag = [
            HarmonyResponseParser.startTokenID,
            HarmonyResponseParser.channelTokenID,
            HarmonyResponseParser.messageTokenID,
            HarmonyResponseParser.constrainTokenID,
            HarmonyResponseParser.endTokenID,
            HarmonyResponseParser.returnTokenID,
            HarmonyResponseParser.callTokenID,
            text("assistant"),
            text("final"),
            text("a"),
            text("commentary to=functions.lookup"),
            text("json"),
            text(#"{"query":"weather"}"#),
        ]
        var rng = SplitMix64(state: 2_583)
        for _ in 0..<80 {
            let count = Int(rng.next() % 16)
            var ids: [Int] = []
            ids.reserveCapacity(count)
            for _ in 0..<count {
                ids.append(bag[Int(rng.next() % UInt64(bag.count))])
            }
            var parser = makeHarmonyParser()
            _ = parser.parse(newTokenIDs: ids)
            assertHarmonyTrace(parser)
        }
    }

    func testLFMByteSplitsMatchWholeParse() throws {
        let frame = lfmFrame("[get_weather(city='Paris')]")
        let whole = try LFMToolCallParser.parse(frame)
        let bytes = Array(frame.utf8)
        for cut in 0...bytes.count {
            let left = String(decoding: bytes.prefix(cut), as: UTF8.self)
            let right = String(decoding: bytes.suffix(bytes.count - cut), as: UTF8.self)
            var framer = LFMToolCallParser.StreamingFramer()
            framer.recordTrace = true
            var calls = try framer.feed(left)
            if !right.isEmpty {
                calls = try framer.feed(right)
            }
            XCTAssertEqual(calls.map(\.functionName), whole.map(\.functionName), "cut \(cut)")
            XCTAssertEqual(calls.map(\.arguments), whole.map(\.arguments), "cut \(cut)")
            XCTAssertEqual(framer.phase, .closed, "cut \(cut)")
            assertLFMTrace(framer)
        }
    }

    func testLFMEndMarkerInsideArgumentMatchesWholeParse() throws {
        let frame = lfmFrame("[get_weather(city='<|tool_call_end|>')]")
        let whole = try LFMToolCallParser.parse(frame)
        XCTAssertEqual(whole.map(\.functionName), ["get_weather"])
        let bytes = Array(frame.utf8)
        for cut in 0...bytes.count {
            let left = String(decoding: bytes.prefix(cut), as: UTF8.self)
            let right = String(decoding: bytes.suffix(bytes.count - cut), as: UTF8.self)
            var framer = LFMToolCallParser.StreamingFramer()
            framer.recordTrace = true
            var calls = try framer.feed(left)
            if !right.isEmpty {
                calls = try framer.feed(right)
            }
            XCTAssertEqual(calls.map(\.functionName), whole.map(\.functionName), "cut \(cut)")
            XCTAssertEqual(calls.map(\.arguments), whole.map(\.arguments), "cut \(cut)")
            XCTAssertEqual(framer.phase, .closed, "cut \(cut)")
            assertLFMTrace(framer)
        }
    }

    func testLFMQuoteTheParserWouldNotOpenFailsClosed() throws {
        assertLFMSyntax(lfmFrame("[class()]"))
        assertLFMSyntax(lfmFrame("[get_wea'ther(city='Paris')]"))
        assertLFMSyntax(
            LFMToolCallParser.startMarker + "[get_weather(city='Paris')] '<|tool_call_end|>")
        assertLFMSyntax(graphemeQuoteFrame())

        var array = LFMToolCallParser.StreamingFramer()
        array.recordTrace = true
        let arrayFrame = lfmFrame("[foo(a=[1,'])]")
        XCTAssertThrowsError(try array.feed(arrayFrame))
        XCTAssertEqual(array.phase, .failed)
        XCTAssertThrowsError(try LFMToolCallParser.parse(arrayFrame))
        assertLFMTrace(array)

        var waiting = LFMToolCallParser.StreamingFramer()
        waiting.recordTrace = true
        let partial = LFMToolCallParser.startMarker + "[get_weather(city='<|tool_call_end|>"
        XCTAssertTrue(try waiting.feed(partial).isEmpty)
        XCTAssertEqual(waiting.phase, .inFrame)
        XCTAssertThrowsError(try LFMToolCallParser.parse(partial)) { error in
            guard case LFMToolCallParser.Invalid.syntax = error as? LFMToolCallParser.Invalid else {
                return XCTFail("one-shot end of input stays syntax, got \(error)")
            }
        }
        let calls = try waiting.feed("')]" + LFMToolCallParser.endMarker)
        XCTAssertEqual(calls.map(\.functionName), ["get_weather"])
        XCTAssertEqual(calls.map(\.arguments), [#"{"city":"<|tool_call_end|>"}"#])
        XCTAssertEqual(waiting.phase, .closed)
        assertLFMTrace(waiting)

        assertLFMSyntax(LFMToolCallParser.startMarker + "[foo(a=[1,'<|tool_call_end|>")
        assertLFMSyntax(LFMToolCallParser.startMarker + "[foo(a=1<|tool_call_end|>")
        assertLFMSyntax(LFMToolCallParser.startMarker + "[foo(a=1x")
        assertLFMSyntax(LFMToolCallParser.startMarker + "[foo(a=[T")
        assertLFMWaits(LFMToolCallParser.startMarker + "[run(a=1")
        assertLFMWaits(LFMToolCallParser.startMarker + "[run(a=1e")
        assertLFMWaits(LFMToolCallParser.startMarker + "[run(a=-")
        assertLFMWaits(LFMToolCallParser.startMarker + "[run(a=True")
        assertLFMWaits(LFMToolCallParser.startMarker + "[run(a=[t")
        assertLFMWaits(LFMToolCallParser.startMarker + "[classic")

        try assertLFMByteSplitsMatchParse(lfmFrame("[classic()]"))
        try assertLFMByteSplitsMatchParse(lfmFrame("[run(a=1)]"))
        try assertLFMByteSplitsMatchParse(lfmFrame("[run(a=1.5)]"))
        try assertLFMByteSplitsMatchParse(lfmFrame("[run(a=1e+2)]"))
        try assertLFMByteSplitsMatchParse(lfmFrame("[run(a=True)]"))
        try assertLFMByteSplitsMatchParse(lfmFrame(#"[run(text='it\'s <|tool_call_end|> x')]"#))
        try assertLFMByteSplitsMatchParse(lfmFrame(#"[run(text="say \"<|tool_call_end|>\" done")]"#))
        try assertLFMByteSplitsMatchParse(lfmFrame(#"[run(data=["<|tool_call_end|>"])]"#))
    }

    func testLFMPartialStartMarkerAssemblesAcrossChunks() throws {
        let marker = LFMToolCallParser.startMarker
        let splitAt = marker.index(marker.startIndex, offsetBy: 8)
        var framer = LFMToolCallParser.StreamingFramer()
        framer.recordTrace = true
        XCTAssertTrue(try framer.feed(String(marker[..<splitAt])).isEmpty)
        XCTAssertEqual(framer.phase, .scanning)
        let rest = String(marker[splitAt...]) + "[get_weather(city='Paris')]" + LFMToolCallParser.endMarker
        let calls = try framer.feed(rest)
        XCTAssertEqual(calls.map(\.functionName), ["get_weather"])
        XCTAssertEqual(calls.map(\.arguments), [#"{"city":"Paris"}"#])
        XCTAssertEqual(framer.phase, .closed)
        assertLFMTrace(framer)
    }

    func testLFMJunkAfterCloseAndOversizeBodyFailClosed() throws {
        var framer = LFMToolCallParser.StreamingFramer()
        framer.recordTrace = true
        let calls = try framer.feed(lfmFrame("[get_weather(city='Paris')]"))
        XCTAssertEqual(try framer.feed(" \n").map(\.functionName), calls.map(\.functionName))
        XCTAssertEqual(framer.phase, .closed)
        XCTAssertThrowsError(try framer.feed("x"))
        XCTAssertEqual(framer.phase, .failed)
        XCTAssertThrowsError(try framer.feed("y"))
        assertLFMTrace(framer)

        var junked = LFMToolCallParser.StreamingFramer()
        junked.recordTrace = true
        XCTAssertThrowsError(try junked.feed(lfmFrame("[get_weather(city='Paris')]") + "junk"))
        XCTAssertEqual(junked.phase, .failed)
        assertLFMTrace(junked)

        var syntax = LFMToolCallParser.StreamingFramer()
        syntax.recordTrace = true
        XCTAssertThrowsError(try syntax.feed(lfmFrame("[not a call]")))
        XCTAssertEqual(syntax.phase, .failed)
        XCTAssertThrowsError(try syntax.feed("z"))
        assertLFMTrace(syntax)

        var limited = LFMToolCallParser.StreamingFramer()
        limited.recordTrace = true
        let oversized = LFMToolCallParser.startMarker + String(
            repeating: "a",
            count: LFMToolCallParser.StreamingFramer.byteCap + 1
        )
        XCTAssertThrowsError(try limited.feed(oversized)) { error in
            guard let invalid = error as? LFMToolCallParser.Invalid else {
                return XCTFail("expected limit, got \(error)")
            }
            guard case .limit = invalid else {
                return XCTFail("expected limit, got \(invalid)")
            }
        }
        XCTAssertEqual(limited.phase, .failed)
        XCTAssertThrowsError(try limited.feed("a"))
        assertLFMTrace(limited)
    }

    func testEightSlotRowPoolReleasesBorrowedBlocks() {
        var pool = RowLifecyclePool()
        for slot in 0..<RowLifecyclePool.slotCount {
            XCTAssertTrue(pool.apply(slot: slot, .admit))
            XCTAssertTrue(pool.apply(slot: slot, .beginPrefill))
            XCTAssertTrue(pool.apply(slot: slot, .prefillDone))
            XCTAssertTrue(pool.invariantsHold())
        }
        XCTAssertFalse(pool.apply(slot: 0, .propose), "a full pool cannot borrow a second block")
        XCTAssertTrue(pool.apply(slot: 0, .cancel))
        XCTAssertEqual(pool.rows[0].prefixRefs, 1)
        XCTAssertTrue(pool.apply(slot: 0, .release))
        XCTAssertEqual(pool.rows[0].blocks, 0)
        XCTAssertEqual(pool.rows[0].prefixRefs, 0)
        XCTAssertFalse(pool.apply(slot: 0, .release))

        XCTAssertTrue(pool.apply(slot: 2, .propose))
        XCTAssertEqual(pool.rows[2].blocks, 2)
        XCTAssertEqual(pool.rows[2].round, "proposed")
        XCTAssertTrue(pool.apply(slot: 2, .accept))
        XCTAssertEqual(pool.rows[2].blocks, 1)
        XCTAssertEqual(pool.rows[2].phase, .decoding)
        XCTAssertEqual(pool.rows[2].round, "idle")
        XCTAssertTrue(pool.apply(slot: 2, .propose), "accept returns the borrowed block, so another round can start")
        XCTAssertTrue(pool.apply(slot: 2, .reject))

        XCTAssertTrue(pool.apply(slot: 1, .propose))
        XCTAssertEqual(pool.rows[1].blocks, 2)
        XCTAssertTrue(pool.apply(slot: 1, .reject))
        XCTAssertEqual(pool.rows[1].blocks, 1)
        XCTAssertEqual(pool.rows[1].phase, .rewinding)
        XCTAssertTrue(pool.apply(slot: 1, .rewindDone))

        XCTAssertTrue(pool.apply(slot: 1, .propose))
        XCTAssertTrue(pool.apply(slot: 1, .cancel))
        XCTAssertEqual(pool.rows[1].blocks, 1)
        XCTAssertEqual(pool.rows[1].phase, .cancelling)
        XCTAssertTrue(pool.apply(slot: 1, .release))
        XCTAssertTrue(pool.invariantsHold())
        for step in pool.trace {
            XCTAssertTrue(RowLifecyclePool.allows(from: step.from, event: step.event, to: step.to))
        }
    }

    func testRowPoolRandomEventsKeepInvariants() {
        var pool = RowLifecyclePool()
        let events: [RowLifecyclePool.Event] = [
            .admit, .beginPrefill, .prefillDone, .propose, .accept, .reject,
            .rewindDone, .preempt, .resume, .cancel, .release,
        ]
        var rng = SplitMix64(state: 2_583)
        for _ in 0..<2_000 {
            let slot = Int(rng.next() % UInt64(RowLifecyclePool.slotCount))
            let event = events[Int(rng.next() % UInt64(events.count))]
            let beforeRows = pool.rows
            let beforeFree = pool.freeBlocks
            let beforeCount = pool.trace.count
            let ok = pool.apply(slot: slot, event)
            if ok {
                XCTAssertEqual(pool.trace.count, beforeCount + 1)
                let step = pool.trace[pool.trace.count - 1]
                XCTAssertTrue(RowLifecyclePool.allows(from: step.from, event: step.event, to: step.to))
                XCTAssertTrue(pool.invariantsHold())
            } else {
                XCTAssertEqual(pool.rows, beforeRows)
                XCTAssertEqual(pool.freeBlocks, beforeFree)
                XCTAssertEqual(pool.trace.count, beforeCount)
            }
        }
    }

    func testNativeRoundRejectsProposeFromAccepted() {
        XCTAssertFalse(NativeMTPRoundMachine.allows(from: "accepted", event: "propose", to: "proposed"))
        XCTAssertTrue(NativeMTPRoundMachine.allows(from: "idle", event: "propose", to: "proposed"))
        XCTAssertTrue(NativeMTPRoundMachine.allows(from: "verifying", event: "reject", to: "rewound"))
        XCTAssertTrue(NativeMTPRoundMachine.allows(from: "proposed", event: "cancel", to: "rewound"))
        XCTAssertTrue(NativeMTPRoundMachine.allows(from: "rewound", event: "reset", to: "idle"))
    }

    func testRowLifecycleTraceSinkSeesSchedulerEvents() {
        var seen: [(String?, String)] = []
        RowLifecycleTrace.sink = { seen.append(($0, $1)) }
        RowLifecycleTrace.note("req-1", "cancel")
        RowLifecycleTrace.note(nil, "kv_release")
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0].0, "req-1")
        XCTAssertEqual(seen[0].1, "cancel")
        XCTAssertNil(seen[1].0)
        XCTAssertEqual(seen[1].1, "kv_release")
    }

    private func harmonyIDs() -> [Int] {
        [
            special(.start),
            text("assistant"),
            special(.channel),
            text("commentary to=functions.lookup"),
            special(.constrain),
            text("json"),
            special(.message),
            text(#"{"query":"weather"}"#),
            special(.call),
            special(.channel),
            text("final"),
            special(.message),
            text("Hello"),
            text(", world"),
            special(.return),
        ]
    }

    private func makeHarmonyParser() -> HarmonyResponseParser.StreamingParser {
        var parser = HarmonyResponseParser.StreamingParser(
            decode: { ids in
                ids.map { self.decoded[$0] ?? "" }.joined()
            },
            allowedFunctionNames: ["lookup"]
        )
        parser.recordTrace = true
        return parser
    }

    private func parseHarmony(_ ids: [Int]) -> HarmonyResponseParser.ParseResult {
        var parser = makeHarmonyParser()
        let parsed = parser.parse(newTokenIDs: ids)
        assertHarmonyTrace(parser)
        return parsed
    }

    private func assertSameHarmony(
        _ lhs: HarmonyResponseParser.ParseResult,
        _ rhs: HarmonyResponseParser.ParseResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lhs.status, rhs.status, file: file, line: line)
        XCTAssertEqual(lhs.content, rhs.content, file: file, line: line)
        XCTAssertEqual(lhs.toolCalls.map(\.functionName), rhs.toolCalls.map(\.functionName), file: file, line: line)
        XCTAssertEqual(lhs.toolCalls.map(\.arguments), rhs.toolCalls.map(\.arguments), file: file, line: line)
    }

    private func assertHarmonyTrace(
        _ parser: HarmonyResponseParser.StreamingParser,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for step in parser.trace {
            XCTAssertTrue(
                HarmonyParserFSM.allows(from: step.from, token: step.token, to: step.to),
                "\(step.from) \(step.token) -> \(step.to)",
                file: file,
                line: line
            )
        }
    }

    private func assertLFMWaits(
        _ text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var framer = LFMToolCallParser.StreamingFramer()
        framer.recordTrace = true
        XCTAssertTrue(try framer.feed(text).isEmpty, file: file, line: line)
        XCTAssertEqual(framer.phase, .inFrame, file: file, line: line)
        assertLFMTrace(framer, file: file, line: line)
        XCTAssertThrowsError(try LFMToolCallParser.parse(text), file: file, line: line) { error in
            guard case LFMToolCallParser.Invalid.syntax = error as? LFMToolCallParser.Invalid else {
                return XCTFail("one-shot end of input stays syntax, got \(error)", file: file, line: line)
            }
        }
    }

    private func assertLFMSyntax(
        _ text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var framer = LFMToolCallParser.StreamingFramer()
        framer.recordTrace = true
        XCTAssertThrowsError(try framer.feed(text), file: file, line: line) { error in
            guard case LFMToolCallParser.Invalid.syntax = error as? LFMToolCallParser.Invalid else {
                return XCTFail("expected syntax, got \(error)", file: file, line: line)
            }
        }
        XCTAssertEqual(framer.phase, .failed, file: file, line: line)
        assertLFMTrace(framer, file: file, line: line)
        XCTAssertThrowsError(try LFMToolCallParser.parse(text), file: file, line: line) { error in
            guard case LFMToolCallParser.Invalid.syntax = error as? LFMToolCallParser.Invalid else {
                return XCTFail("expected syntax, got \(error)", file: file, line: line)
            }
        }
    }

    private func assertLFMByteSplitsMatchParse(
        _ frame: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let whole = try LFMToolCallParser.parse(frame)
        let bytes = Array(frame.utf8)
        for cut in 0...bytes.count {
            let left = String(decoding: bytes.prefix(cut), as: UTF8.self)
            let right = String(decoding: bytes.suffix(bytes.count - cut), as: UTF8.self)
            var framer = LFMToolCallParser.StreamingFramer()
            framer.recordTrace = true
            var calls = try framer.feed(left)
            if !right.isEmpty {
                calls = try framer.feed(right)
            }
            XCTAssertEqual(calls.map(\.functionName), whole.map(\.functionName), "cut \(cut)", file: file, line: line)
            XCTAssertEqual(calls.map(\.arguments), whole.map(\.arguments), "cut \(cut)", file: file, line: line)
            XCTAssertEqual(framer.phase, .closed, "cut \(cut)", file: file, line: line)
            assertLFMTrace(framer, file: file, line: line)
        }
    }

    /// `"` plus U+0301 is one Swift Character and two UTF-8 sequences.
    /// The byte parser closes the string on 0x22 and then rejects the combiner.
    private func graphemeQuoteFrame() -> String {
        var bytes = Array((LFMToolCallParser.startMarker + "[foo(a=\"hi").utf8)
        bytes.append(0x22)
        bytes.append(contentsOf: [0xCC, 0x81])
        bytes.append(contentsOf: Array((")]" + LFMToolCallParser.endMarker).utf8))
        return String(decoding: bytes, as: UTF8.self)
    }

    private func assertLFMTrace(
        _ framer: LFMToolCallParser.StreamingFramer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for step in framer.trace {
            XCTAssertTrue(
                LFMToolCallParser.StreamingFramer.allows(from: step.from, to: step.to),
                "\(step.from) -> \(step.to)",
                file: file,
                line: line
            )
        }
    }

    private func lfmFrame(_ body: String) -> String {
        LFMToolCallParser.startMarker + body + LFMToolCallParser.endMarker
    }

    private func text(_ value: String) -> Int {
        let id = nextID
        nextID += 1
        decoded[id] = value
        return id
    }

    private enum Special {
        case start, channel, message, constrain, end, `return`, call

        var id: Int {
            switch self {
            case .start: return HarmonyResponseParser.startTokenID
            case .channel: return HarmonyResponseParser.channelTokenID
            case .message: return HarmonyResponseParser.messageTokenID
            case .constrain: return HarmonyResponseParser.constrainTokenID
            case .end: return HarmonyResponseParser.endTokenID
            case .return: return HarmonyResponseParser.returnTokenID
            case .call: return HarmonyResponseParser.callTokenID
            }
        }
    }

    private func special(_ kind: Special) -> Int {
        kind.id
    }
}

private struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
