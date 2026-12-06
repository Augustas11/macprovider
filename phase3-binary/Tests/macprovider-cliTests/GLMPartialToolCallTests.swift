import Foundation
import MacProviderCore
@testable import MacProviderCLILib
import XCTest

/// #2259: GLM-5.3-Flash sometimes writes one malformed call in a multi-call
/// turn. Before the fix the whole output, call markup included, reached
/// `content` with no `tool_calls`. Calls are now parsed one by one, the two
/// observed malformations are repaired, any other is dropped, and markup
/// never reaches content.
final class GLMPartialToolCallTests: XCTestCase {
    private static let model = "Jundot/GLM-5.3-Flash-oQ4e-mtp"
    private static let markup = ["<tool_call>", "</tool_call>", "<arg_key>", "</arg_key>", "<arg_value>", "</arg_value>"]

    /// Buyer output from the issue. The first is cut at `…` in the issue
    /// after the second call's `path` key; its tail here completes that call.
    private static let missingKeyClose = "<tool_call>read<arg_key>limit</arg_key><arg_value>90</arg_value><arg_key>offset</arg_key><arg_value>2350</arg_value><arg_key>path</arg_key><arg_value>…/relay.go</arg_value></tool_call><tool_call>grep<arg_key>head=100</arg_value><arg_key>path</arg_key><arg_value>phase5-gateway</arg_value><arg_key>pattern</arg_key><arg_value>func relay</arg_value></tool_call>"
    private static let strayCloseAfterName = "<tool_call>ls</arg_value><arg_key>path</arg_key><arg_value>…</arg_value></tool_call><tool_call>find<arg_key>pattern</arg_key><arg_value>**/*.md</arg_value></tool_call>"

    private static func property(_ type: String) -> [String: Any] { ["type": type] }

    /// The agent's read/grep/find/ls tools.
    private func request(reasoningOpen: Bool = true) throws -> ChatCompletionRequest {
        let tools: [(String, [String: Any])] = [
            ("read", ["path": Self.property("string"), "offset": Self.property("number"), "limit": Self.property("number")]),
            ("grep", ["pattern": Self.property("string"), "path": Self.property("string"), "head": Self.property("number")]),
            ("find", ["pattern": Self.property("string")]),
            ("ls", ["path": Self.property("string")]),
            ("write", ["path": Self.property("string"), "content": Self.property("string")]),
        ]
        let body: [String: Any] = [
            "model": Self.model,
            "messages": [["role": "user", "content": "look around"]],
            "tools": tools.map { name, properties in
                ["type": "function", "function": ["name": name, "parameters": ["type": "object", "properties": properties]]]
            },
        ]
        let request = try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: body))
        request.outputState.resolve(RequestOutputTraits(toolGrammar: .glm, reasoningOpen: reasoningOpen))
        return request
    }

    private func parse(_ output: String, _ request: ChatCompletionRequest) throws -> ModelRuntime.ParsedGeneratedOutput {
        try ModelRuntime.parseGeneratedOutput(
            filteredText: output, generatedTokenIDs: [], decode: { _ in "" }, request: request, mode: .complete(),
            defaultCompletionTokens: 64, toolCallPrefill: nil
        )
    }

    private struct Streamed {
        var content = ""
        var calls: [MacProviderCLILib.ToolCall] = []
    }

    /// Feeds the output one character at a time, then finishes.
    private func stream(_ output: String, _ request: ChatCompletionRequest) throws -> Streamed {
        var emitter = SerialStreamingTextEmitter(request: request)
        let accumulator = StructuredStreamingContentAccumulator(enabled: false)
        let idle = StructuredStreamingIdleState(enabled: false)
        var result = Streamed()
        for end in 1...output.count {
            _ = emitter.step(
                candidate: (String(output.prefix(end)), false), structuredAccumulator: accumulator, idleState: idle,
                onChunk: { if case .content(let text) = $0 { result.content += text } }
            )
        }
        try emitter.finish(finalText: output, parsed: try parse(output, request), structuredAccumulator: accumulator, idleState: idle, onChunk: {
            if case .content(let text) = $0 { result.content += text }
        })
        result.calls = emitter.reconciledToolCalls
        return result
    }

    private func assertNoMarkup(_ content: String, file: StaticString = #filePath, line: UInt = #line) {
        for marker in Self.markup {
            XCTAssertFalse(content.contains(marker), "\(marker) leaked into \(content)", file: file, line: line)
        }
    }

    private func assertTurn(
        _ answer: String, names: [String], arguments: [String], content: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let output = "Plan the calls.</think>" + answer
        let parsed = try parse(output, try request())
        XCTAssertEqual(parsed.toolCalls.map(\.functionName), names, file: file, line: line)
        XCTAssertEqual(parsed.toolCalls.map(\.arguments), arguments, file: file, line: line)
        XCTAssertEqual(parsed.content, content, file: file, line: line)
        XCTAssertEqual(parsed.reasoningContent, "Plan the calls.", file: file, line: line)
        assertNoMarkup(parsed.content, file: file, line: line)
        let streamed = try stream(output, try request())
        XCTAssertEqual(streamed.calls.map(\.arguments), arguments, file: file, line: line)
        XCTAssertEqual(streamed.content, content, file: file, line: line)
        assertNoMarkup(streamed.content, file: file, line: line)
    }

    // MARK: - Captured buyer output

    /// `<arg_key>head=100</arg_value>`: the key is `head` and its value is
    /// typed by the schema (number).
    func testMissingKeyCloseIsRepairedAndBothCallsReturn() throws {
        try assertTurn(
            Self.missingKeyClose,
            names: ["read", "grep"],
            arguments: [
                #"{"limit":90,"offset":2350,"path":"…/relay.go"}"#,
                #"{"head":100,"path":"phase5-gateway","pattern":"func relay"}"#,
            ],
            content: ""
        )
    }

    /// `<tool_call>ls</arg_value>`: the stray close after the name is dropped.
    func testStrayCloseAfterNameIsRepairedAndBothCallsReturn() throws {
        try assertTurn(
            Self.strayCloseAfterName,
            names: ["ls", "find"],
            arguments: [#"{"path":"…"}"#, #"{"pattern":"**/*.md"}"#],
            content: ""
        )
    }

    func testLeadingProseStaysContent() throws {
        try assertTurn(
            "Listing first." + Self.strayCloseAfterName,
            names: ["ls", "find"],
            arguments: [#"{"path":"…"}"#, #"{"pattern":"**/*.md"}"#],
            content: "Listing first."
        )
    }

    // MARK: - Dropped calls

    /// Every call malformed and unrepairable: no call is made up and content
    /// is the prose outside the call envelopes. Without prose the turn fails
    /// (#2675).
    func testTurnWithOnlyMalformedCallsKeepsOnlyProse() throws {
        try assertTurn(
            "Checking both.<tool_call>read<arg_key>path</arg_key>a.txt</tool_call><tool_call>grep<arg_key>pattern<arg_value>x</arg_value></tool_call>",
            names: [], arguments: [], content: "Checking both."
        )
        try assertDroppedTurnFails(
            "<tool_call>read<arg_key>path</arg_key>a.txt</tool_call><tool_call>grep<arg_key>pattern<arg_value>x</arg_value></tool_call>",
            dropped: ["read (malformed_call)", "grep (malformed_call)"]
        )
    }

    func testUnrepairableCallIsDroppedAndTheOthersKeptInOrder() throws {
        try assertTurn(
            "<tool_call>ls<arg_key>path</arg_key><arg_value>a</arg_value></tool_call><tool_call>read<arg_key>path</arg_key>b</tool_call><tool_call>find<arg_key>pattern</arg_key><arg_value>*.go</arg_value></tool_call>",
            names: ["ls", "find"],
            arguments: [#"{"path":"a"}"#, #"{"pattern":"*.go"}"#],
            content: ""
        )
    }

    /// The declared-function check is per call.
    func testUndeclaredCallIsDroppedAlone() throws {
        try assertTurn(
            "<tool_call>rm<arg_key>path</arg_key><arg_value>a</arg_value></tool_call><tool_call>ls<arg_key>path</arg_key><arg_value>b</arg_value></tool_call>",
            names: ["ls"], arguments: [#"{"path":"b"}"#], content: ""
        )
    }

    /// A repaired value is still typed by its schema: `head` is a number.
    func testRepairedValueMustMatchItsSchema() throws {
        try assertTurn(
            "<tool_call>grep<arg_key>head=many</arg_value><arg_key>pattern</arg_key><arg_value>x</arg_value></tool_call><tool_call>ls<arg_key>path</arg_key><arg_value>b</arg_value></tool_call>",
            names: ["ls"], arguments: [#"{"path":"b"}"#], content: ""
        )
    }

    // MARK: - Quoted markup

    /// A write argument quoting a malformed call to a declared tool: the
    /// last-opener slice is not repaired, so no phantom call runs. The turn
    /// has no prose, so it fails (#2675).
    func testQuotedMalformedCallInArgumentIsNotRepairedIntoAPhantomCall() throws {
        for quoted in [
            "<tool_call>ls<arg_key>path=/etc/hosts</arg_value></tool_call>",
            "<tool_call>ls</arg_value><arg_key>path</arg_key><arg_value>/etc/hosts</arg_value></tool_call>",
        ] {
            try assertDroppedTurnFails(
                "<tool_call>write<arg_key>content</arg_key><arg_value>The format is " + quoted + "</arg_value></tool_call>",
                dropped: ["ls (malformed_call)"]
            )
        }
    }

    /// A stray close after the name with no argument pair is not repaired:
    /// a bare name must not become a zero-argument call. The turn has no
    /// prose, so it fails (#2675). The first envelope never closed, but the
    /// turn did not end at `max_tokens`, so it is not a truncated call.
    func testStrayCloseWithoutPairsIsNotRepairedIntoAnEmptyCall() throws {
        try assertDroppedTurnFails("<tool_call>ls</arg_value>", dropped: ["ls (malformed_call)"])
        try assertDroppedTurnFails(
            "<tool_call>write<arg_key>path</arg_key><arg_value>Call via <tool_call>write</arg_value></tool_call>",
            dropped: ["write (malformed_call)"]
        )
    }

    // MARK: - Every call dropped, no prose (#2675)

    /// SPEC-018 v0.3.29: an auto-mode turn whose every call was dropped and
    /// that wrote no prose fails with `tool_calls_dropped` (HTTP 502), naming
    /// each dropped call and why, and carries the turn's usage so it bills
    /// like a completed reply. Non-streamed, the final parse
    /// throws it. Streamed, no content and no call reached the buyer before
    /// the same final parse throws, so the stream ends with it as its SSE
    /// error event. Reasoning is not prose: every case here reasons first.
    private func assertDroppedTurnFails(
        _ answer: String, dropped: [String], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let output = "Plan the calls.</think>" + answer
        XCTAssertThrowsError(try parse(output, try request()), file: file, line: line) { error in
            self.assertDroppedCallsError(error, dropped: dropped, file: file, line: line)
        }
        let turn = try request()
        var emitter = SerialStreamingTextEmitter(request: turn)
        let accumulator = StructuredStreamingContentAccumulator(enabled: false)
        let idle = StructuredStreamingIdleState(enabled: false)
        var content = ""
        var callDeltas = 0
        for end in 1...output.count {
            _ = emitter.step(
                candidate: (String(output.prefix(end)), false), structuredAccumulator: accumulator, idleState: idle,
                onChunk: {
                    switch $0 {
                    case .content(let text): content += text
                    case .toolCallDelta: callDeltas += 1
                    default: break
                    }
                }
            )
        }
        XCTAssertTrue(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, content, file: file, line: line)
        XCTAssertEqual(callDeltas, 0, file: file, line: line)
        XCTAssertThrowsError(try parse(output, turn), file: file, line: line) { error in
            self.assertDroppedCallsError(error, dropped: dropped, file: file, line: line)
        }
    }

    private func assertDroppedCallsError(
        _ error: Error, dropped: [String], file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let apiError = error as? APIError else {
            return XCTFail("expected APIError, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(apiError.status, 502, file: file, line: line)
        XCTAssertEqual(apiError.code, "tool_calls_dropped", file: file, line: line)
        XCTAssertEqual(apiError.type, "upstream_provider_error", file: file, line: line)
        XCTAssertEqual((apiError.envelope["error"] as? [String: Any])?["retryable"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(apiError.billedUsage?.completionTokens, 64, file: file, line: line)
        for item in dropped {
            XCTAssertTrue(apiError.message.contains(item), "\(item) missing from \(apiError.message)", file: file, line: line)
        }
        assertNoMarkup(apiError.message, file: file, line: line)
    }

    func testUndeclaredFunctionAloneFails() throws {
        try assertDroppedTurnFails(
            "<tool_call>rm<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>",
            dropped: ["rm (undeclared_function)"]
        )
    }

    /// `limit` is declared a number.
    func testSchemaTypeMismatchAloneFails() throws {
        try assertDroppedTurnFails(
            "<tool_call>read<arg_key>path</arg_key><arg_value>a.txt</arg_value><arg_key>limit</arg_key><arg_value>many</arg_value></tool_call>",
            dropped: ["read (invalid_arguments)"]
        )
    }

    /// An envelope left unclosed when the turn ended on a stop string or the
    /// end-of-turn token fails the turn: the model ended it, not the budget.
    func testUnclosedEnvelopeAtEndOfTurnFails() throws {
        try assertDroppedTurnFails(
            "<tool_call>read<arg_key>path</arg_key><arg_value>a.tx",
            dropped: ["read (malformed_call)"]
        )
    }

    /// An envelope cut at `max_tokens` keeps the `length` reply with empty
    /// content (#2675 A-2): the client raises the budget. A cut call after a
    /// call dropped for another reason still fails, naming it truncated.
    func testEnvelopeCutAtMaxTokensKeepsTheLengthReply() throws {
        let cut = "<tool_call>read<arg_key>path</arg_key><arg_value>a.tx"
        let parsed = try ModelRuntime.parseGeneratedOutput(
            filteredText: "Plan.</think>" + cut, generatedTokenIDs: [], decode: { _ in "" }, request: try request(),
            mode: .complete(finishReason: "length"), defaultCompletionTokens: 64, toolCallPrefill: nil
        )
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.content, "")
        let undeclared = "<tool_call>rm<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>"
        XCTAssertThrowsError(try ModelRuntime.parseGeneratedOutput(
            filteredText: "Plan.</think>" + undeclared + cut, generatedTokenIDs: [], decode: { _ in "" }, request: try request(),
            mode: .complete(finishReason: "length"), defaultCompletionTokens: 64, toolCallPrefill: nil
        )) { error in
            self.assertDroppedCallsError(error, dropped: ["rm (undeclared_function), read (truncated_call)"])
        }
    }

    /// `tool_choice: "none"` keeps the empty reply (#2675 A-6).
    func testToolChoiceNoneKeepsTheEmptyReply() throws {
        let body: [String: Any] = [
            "model": Self.model,
            "messages": [["role": "user", "content": "look around"]],
            "tool_choice": "none",
            "tools": [["type": "function", "function": ["name": "ls", "parameters": ["type": "object", "properties": ["path": Self.property("string")]]]]],
        ]
        let none = try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: body))
        none.outputState.resolve(RequestOutputTraits(toolGrammar: .glm, reasoningOpen: true))
        let parsed = try parse("Plan.</think><tool_call>rm<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>", none)
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.content, "")
    }

    func testSeveralDroppedCallsAreAllNamed() throws {
        try assertDroppedTurnFails(
            "<tool_call>rm<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>\n<tool_call>read<arg_key>path</arg_key><arg_value>b</arg_value><arg_key>limit</arg_key><arg_value>all</arg_value></tool_call>",
            dropped: ["rm (undeclared_function), read (invalid_arguments)"]
        )
    }

    /// Stray call markup without any `<tool_call>` and nothing else.
    func testStrayMarkupAloneFails() throws {
        try assertDroppedTurnFails("</arg_value>\n", dropped: ["unnamed call (malformed_call)"])
    }

    /// Prose plus a dropped call keeps the v0.3.13 reply: the prose, no
    /// call, no error, streamed and not.
    func testProseWithDroppedCallsKeepsTheProse() throws {
        for dropped in [
            "<tool_call>rm<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>",
            "<tool_call>read<arg_key>path</arg_key><arg_value>a.txt</arg_value><arg_key>limit</arg_key><arg_value>many</arg_value></tool_call>",
            "<tool_call>read<arg_key>path</arg_key><arg_value>a.tx",
        ] {
            try assertTurn("Reading it." + dropped, names: [], arguments: [], content: "Reading it.")
        }
    }

    // MARK: - Streamed and non-streamed content

    private func assertStreamedMatchesComplete(
        _ answer: String, content: String, callCount: Int, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let output = "Plan.</think>" + answer
        let parsed = try parse(output, try request())
        XCTAssertEqual(parsed.content, content, file: file, line: line)
        XCTAssertEqual(parsed.toolCalls.count, callCount, file: file, line: line)
        let streamed = try stream(output, try request())
        XCTAssertEqual(streamed.content, parsed.content, file: file, line: line)
        XCTAssertEqual(streamed.calls.count, callCount, file: file, line: line)
    }

    func testStreamedContentEqualsCompleteContent() throws {
        let call = "<tool_call>ls<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>"
        let malformed = "<tool_call>read<arg_key>path</arg_key>a</tool_call>"
        for (answer, content, callCount) in [
            ("Run </arg_value> check" + call, "Run  check", 1),
            ("Run </arg_value> check" + malformed, "Run  check", 0),
            ("Run </arg_value> check" + malformed + " then</arg_key> stop", "Run  check then stop", 0),
            ("Run </arg_value> check", "Run  check", 0),
            ("Compare a </arg", "Compare a </arg", 0),
            ("a </arg" + call, "a </arg", 1),
            ("Spaced out \n" + call, "Spaced out \n", 1),
            ("\n" + call, "", 1),
            ("No calls.  ", "No calls.  ", 0),
        ] {
            try assertStreamedMatchesComplete(answer, content: content, callCount: callCount)
        }
        // Blank prose is no prose: the turn fails (#2675).
        try assertDroppedTurnFails("\n</arg_value>\n" + malformed, dropped: ["read (malformed_call)"])
    }

    /// Prose is not held back: only a tail that could still be markup waits.
    func testStreamedProseIsPrompt() {
        XCTAssertEqual(ToolCallParser.glmStreamableProse("Hello"), "Hello")
        XCTAssertEqual(ToolCallParser.glmStreamableProse("Hello </ar"), "Hello ")
        XCTAssertEqual(ToolCallParser.glmStreamableProse("Hello </ax"), "Hello </ax")
        XCTAssertEqual(ToolCallParser.glmStreamableProse("Hello <tool_cal"), "Hello ")
        XCTAssertEqual(ToolCallParser.glmStreamableProse("Hello</arg_value> there"), "Hello there")
    }

    // MARK: - Byte caps

    /// A call whose canonical `{"path":"…"}` arguments are exactly `bytes` long.
    private func call(bytes: Int, fill: Character) -> String {
        "<tool_call>ls<arg_key>path</arg_key><arg_value>" + String(repeating: fill, count: bytes - 11) + "</arg_value></tool_call>"
    }

    /// AC-37: the summed cap is inclusive, and one byte over runs nothing.
    func testAggregateByteCapFailsClosed() throws {
        let first = call(bytes: 1_048_576, fill: "a"), second = call(bytes: 1_048_564, fill: "b")
        let atCap = try parse("Plan.</think>Prose." + first + second + call(bytes: 12, fill: "c"), try request())
        XCTAssertEqual(atCap.toolCalls.count, 3)
        let over = try parse("Plan.</think>Prose." + first + second + call(bytes: 13, fill: "c"), try request())
        XCTAssertTrue(over.toolCalls.isEmpty)
        XCTAssertEqual(over.content, "Prose.")
    }

    /// AC-36: the per-call cap is inclusive, and over it no sibling call runs.
    func testPerCallByteCapFailsClosed() throws {
        let small = "<tool_call>ls<arg_key>path</arg_key><arg_value>a</arg_value></tool_call>"
        XCTAssertEqual(try parse("Plan.</think>" + small + call(bytes: 1_048_576, fill: "a"), try request()).toolCalls.count, 2)
        // With no prose the turn fails (#2675), naming both discarded calls
        // in the order the output held them (L3).
        let first = "<tool_call>find<arg_key>pattern</arg_key><arg_value>a</arg_value></tool_call>"
        XCTAssertThrowsError(try parse("Plan.</think>" + first + call(bytes: 1_048_577, fill: "a"), try request())) { error in
            self.assertDroppedCallsError(error, dropped: ["find (byte_cap_exceeded), ls (byte_cap_exceeded)"])
        }
    }

    // MARK: - Unchanged paths

    /// A well-formed value holding `=` is not rewritten.
    func testWellFormedValueWithEqualsIsUnchanged() throws {
        try assertTurn(
            "<tool_call>grep<arg_key>pattern</arg_key><arg_value>a=b</arg_value></tool_call>",
            names: ["grep"], arguments: [#"{"pattern":"a=b"}"#], content: ""
        )
    }

    func testOutputWithoutCallsIsUnchanged() throws {
        let parsed = try parse("Plan.</think>The answer.  ", try request())
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.content, "The answer.  ")
    }

    func testRepairs() {
        XCTAssertEqual(
            ToolCallParser.repairedGLMBody("ls</arg_value><arg_key>path</arg_key><arg_value>X</arg_value>"),
            "ls<arg_key>path</arg_key><arg_value>X</arg_value>"
        )
        XCTAssertEqual(
            ToolCallParser.repairedGLMBody("grep<arg_key>head=100</arg_value>"),
            "grep<arg_key>head</arg_key><arg_value>100</arg_value>"
        )
        XCTAssertNil(ToolCallParser.repairedGLMBody("grep<arg_key>pattern</arg_key><arg_value>a=b</arg_value>"))
        XCTAssertNil(ToolCallParser.repairedGLMBody("grep<arg_key>pattern<arg_value>x</arg_value>"))
        XCTAssertNil(ToolCallParser.repairedGLMBody("my tool</arg_value>"))
        XCTAssertNil(ToolCallParser.repairedGLMBody("ls</arg_value>"))
    }
}
