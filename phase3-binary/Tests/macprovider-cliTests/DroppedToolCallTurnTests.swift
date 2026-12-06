import Foundation
import XCTest
import MacProviderCore
@testable import MacProviderCLILib

/// #2675 (SPEC-018 v0.3.29): MiniMax M3 and Inkling 2 drop calls as GLM
/// does, so an auto-mode turn whose every call was dropped and that wrote no
/// prose fails the same way: `tool_calls_dropped`, HTTP 502, naming each
/// dropped call and why, streamed and not, with the turn's usage so it bills
/// like a completed reply. A turn with prose keeps its prose and no error.
/// GLM's cases are in `GLMPartialToolCallTests`.
final class DroppedToolCallTurnTests: XCTestCase {
    private static let ns = ToolCallParser.miniMaxNamespace

    private static func miniMaxInvoke(_ name: String, _ key: String, _ value: String) -> String {
        "\(ns)<invoke name=\"\(name)\">\(ns)<\(key)>\(value)\(ns)</\(key)>\(ns)</invoke>\n"
    }

    private static func miniMaxWrapper(_ invoke: String) -> String {
        "\(ns)<tool_call>\n\(invoke)\(ns)</tool_call>"
    }

    private static func inklingCall(_ name: String, _ args: String) -> String {
        "<|message_model|>\(name)<|content_invoke_tool_json|>{\"name\":\"\(name)\",\"args\":\(args)}<|end_message|>"
    }

    private func request(model: String, grammar: ToolCallGrammar, responseFormat: [String: Any]? = nil) throws -> ChatCompletionRequest {
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": "Read /etc/hosts."]],
            "stream": true,
            "tools": [
                ["type": "function", "function": [
                    "name": "read_file",
                    "parameters": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]],
                ]],
                ["type": "function", "function": [
                    "name": "search",
                    "parameters": ["type": "object", "properties": ["query": ["type": "string"], "limit": ["type": "integer"]]],
                ]],
            ],
        ]
        if let responseFormat { body["response_format"] = responseFormat }
        let request = try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: body))
        request.outputState.resolve(RequestOutputTraits(toolGrammar: grammar))
        return request
    }

    /// The final parse, streamed or not.
    private func parse(_ output: String, _ request: ChatCompletionRequest) throws -> ModelRuntime.ParsedGeneratedOutput {
        try ModelRuntime.parseGeneratedOutput(
            filteredText: output, generatedTokenIDs: [], decode: { _ in "" }, request: request,
            mode: .complete(finishReason: "stop"), defaultCompletionTokens: 9, toolCallPrefill: nil
        )
    }

    /// Streamed, no content and no call reaches the buyer before the final
    /// parse throws, so the stream ends with the error as its SSE error
    /// event; non-streamed, the same final parse throws it.
    private func assertTurnFails(
        _ output: String, _ request: ChatCompletionRequest, dropped: String, markup: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var emitter = SerialStreamingTextEmitter(request: request)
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
        XCTAssertThrowsError(try parse(output, request), file: file, line: line) { error in
            guard let apiError = error as? APIError else {
                return XCTFail("expected APIError, got \(error)", file: file, line: line)
            }
            XCTAssertEqual(apiError.status, 502, file: file, line: line)
            XCTAssertEqual(apiError.code, "tool_calls_dropped", file: file, line: line)
            XCTAssertEqual(apiError.type, "upstream_provider_error", file: file, line: line)
            XCTAssertEqual(apiError.billedUsage?.completionTokens, 9, file: file, line: line)
            XCTAssertTrue(apiError.message.contains(dropped), apiError.message, file: file, line: line)
            XCTAssertFalse(apiError.message.contains(markup), apiError.message, file: file, line: line)
        }
    }

    func testMiniMaxTurnWithEveryInvokeDroppedFails() throws {
        let request = try request(model: "mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp", grammar: .minimax)
        let think = "<mm:think>Plan.</mm:think>\n"
        // Cut inside the value; the wrapper never closed.
        let cut = "\(Self.ns)<tool_call>\n\(Self.ns)<invoke name=\"read_file\">\(Self.ns)<path>/etc/ho"
        let cases: [(String, String)] = [
            (Self.miniMaxWrapper(Self.miniMaxInvoke("rm_rf", "path", "/")), "rm_rf (undeclared_function)"),
            // `limit` is declared an integer.
            (Self.miniMaxWrapper(Self.miniMaxInvoke("search", "limit", "five")), "search (invalid_arguments)"),
            // Unclosed at the end of the turn, not at max_tokens.
            (cut, "read_file (malformed_call)"),
        ]
        for (answer, dropped) in cases {
            assertTurnFails(think + answer, request, dropped: dropped, markup: "]<]")
            assertTurnFails(answer, request, dropped: dropped, markup: "]<]")
            // Prose keeps the v0.3.18 reply.
            let withProse = try parse(think + "Sure. " + answer, request)
            XCTAssertTrue(withProse.toolCalls.isEmpty, answer)
            XCTAssertEqual(withProse.content.trimmingCharacters(in: .whitespacesAndNewlines), "Sure.", answer)
        }
    }

    func testInklingTurnWithEveryCallDroppedFails() throws {
        let request = try request(model: "mlx-community/Inkling-2-Mini-oQ4e-mtp", grammar: .inkling2)
        let think = "<|message_model|><|content_thinking|>Plan.<|end_message|>"
        let cases: [(String, String)] = [
            (Self.inklingCall("rm_rf", #"{"path":"/"}"#), "rm_rf (undeclared_function)"),
            // Arguments that are not an object.
            (Self.inklingCall("read_file", #""/etc/hosts""#), "read_file (malformed_call)"),
            // Unclosed at the end of the turn, not at max_tokens.
            (#"<|message_model|>read_file<|content_invoke_tool_json|>{"name":"read_file","args":{"path":"/etc/ho"#, "read_file (malformed_call)"),
        ]
        for (answer, dropped) in cases {
            assertTurnFails(think + answer, request, dropped: dropped, markup: "<|")
            // Prose keeps the v0.3.20 reply.
            let withProse = try parse(think + "<|message_model|><|content_text|>Sure.<|end_message|>" + answer, request)
            XCTAssertTrue(withProse.toolCalls.isEmpty, answer)
            XCTAssertEqual(withProse.content.trimmingCharacters(in: .whitespacesAndNewlines), "Sure.", answer)
        }
    }

    /// ADV-7: Inkling prose after a dropped call frame is prose, as GLM and
    /// MiniMax count it.
    func testInklingProseAfterADroppedCallKeepsTheProse() throws {
        let request = try request(model: "mlx-community/Inkling-2-Mini-oQ4e-mtp", grammar: .inkling2)
        let answer = Self.inklingCall("rm_rf", #"{"path":"/"}"#)
            + "<|message_model|><|content_text|>I cannot do that.<|end_message|>"
        let parsed = try parse(answer, request)
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.content.trimmingCharacters(in: .whitespacesAndNewlines), "I cannot do that.")
    }

    /// A-2: every call cut at `max_tokens` keeps the `length` reply with
    /// empty content, on every grammar that drops calls.
    func testCallsCutAtMaxTokensKeepTheLengthReply() throws {
        let miniMax = try request(model: "mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp", grammar: .minimax)
        let inkling = try request(model: "mlx-community/Inkling-2-Mini-oQ4e-mtp", grammar: .inkling2)
        let glm = try request(model: "Jundot/GLM-5.3-Flash-oQ4e-mtp", grammar: .glm)
        let cases: [(String, ChatCompletionRequest)] = [
            ("\(Self.ns)<tool_call>\n\(Self.ns)<invoke name=\"read_file\">\(Self.ns)<path>/etc/ho", miniMax),
            (#"<|message_model|>read_file<|content_invoke_tool_json|>{"name":"read_file","args":{"path":"/etc/ho"#, inkling),
            // ADV2-1: a GLM call cut inside its name reads as an undeclared
            // zero-argument call; cut at max_tokens it is truncated too.
            ("<tool_call>read_fi", glm),
            ("<tool_call>read_file<arg_key>path</arg_key><arg_value>/etc/ho", glm),
        ]
        for (answer, request) in cases {
            let parsed = try ModelRuntime.parseGeneratedOutput(
                filteredText: answer, generatedTokenIDs: [], decode: { _ in "" }, request: request,
                mode: .complete(finishReason: "length"), defaultCompletionTokens: 9, toolCallPrefill: nil
            )
            XCTAssertTrue(parsed.toolCalls.isEmpty, answer)
            XCTAssertEqual(parsed.content, "", answer)
        }
    }

    /// A structured response_format keeps the empty reply; its own output
    /// check reports it, so no billed dropped-call error (R2-SEC-2).
    func testStructuredResponseFormatKeepsTheEmptyReply() throws {
        let request = try request(
            model: "mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp", grammar: .minimax, responseFormat: ["type": "json_object"]
        )
        let parsed = try parse(Self.miniMaxWrapper(Self.miniMaxInvoke("rm_rf", "path", "/")), request)
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.content, "")
    }

    /// The caller adds the prompt counts the provider sends on the error end
    /// frame, so the turn bills like a completed reply (SEC-1).
    func testDroppedCallErrorCarriesTheTurnUsage() throws {
        let request = try request(model: "mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp", grammar: .minimax)
        let answer = Self.miniMaxWrapper(Self.miniMaxInvoke("rm_rf", "path", "/"))
        XCTAssertThrowsError(try ModelRuntime.withDroppedToolCallsPromptUsage(
            promptTokens: 120, cachedPromptTokens: 100, completionTokens: 1
        ) { try parse(answer, request) }) { error in
            guard let apiError = error as? APIError else { return XCTFail("expected APIError, got \(error)") }
            XCTAssertEqual(apiError.billedUsage, APIError.BilledUsage(
                promptTokens: 120, cachedPromptTokens: 100, completionTokens: 9, reasoningTokens: 0
            ))
            let frame = InferenceRelay.errorEndFrame(requestID: "r", error: apiError, chunksSent: 2)
            XCTAssertEqual(frame["status"] as? String, "tool_calls_dropped")
            XCTAssertEqual(frame["retryable"] as? Bool, false)
            XCTAssertEqual(frame["error"] as? String, apiError.message)
            let usage = frame["usage"] as? [String: Any]
            XCTAssertEqual(usage?["prompt_tokens"] as? Int, 120)
            XCTAssertEqual(usage?["cached_prompt_tokens"] as? Int, 100)
            XCTAssertEqual(usage?["completion_tokens"] as? Int, 9)
            XCTAssertEqual(usage?["total_tokens"] as? Int, 129)
        }
        // R2-SEC-1: with the result's settlement disposition the relay signs
        // the turn's receipt from the billed usage, over an empty output.
        XCTAssertThrowsError(try ModelRuntime.withDroppedToolCallsPromptUsage(
            promptTokens: 120, cachedPromptTokens: 100, completionTokens: 1, settlementDisposition: .eligibleOwner
        ) { try parse(answer, request) }) { error in
            guard let apiError = error as? APIError else { return XCTFail("expected APIError, got \(error)") }
            XCTAssertEqual(apiError.billedUsage?.settlementDisposition, "eligible_owner")
            guard let receipt = InferenceRelay.toolCallsDroppedReceiptCompletion(apiError) else {
                return XCTFail("expected a receipt completion")
            }
            XCTAssertEqual(receipt.content, "")
            XCTAssertEqual(receipt.finishReason, "")
            XCTAssertNil(receipt.toolCalls)
            XCTAssertEqual(receipt.promptTokens, 120)
            XCTAssertEqual(receipt.cachedPromptTokens, 100)
            XCTAssertEqual(receipt.generatedCompletionTokens, 9)
            XCTAssertEqual(receipt.settlementDisposition, .eligibleOwner)
        }
        // Without a disposition no receipt is signed (fail-safe).
        XCTAssertThrowsError(try ModelRuntime.withDroppedToolCallsPromptUsage(
            promptTokens: 120, cachedPromptTokens: 100, completionTokens: 1
        ) { try parse(answer, request) }) { error in
            XCTAssertNil(InferenceRelay.toolCallsDroppedReceiptCompletion(error as! APIError))
        }
        // Any other error is untouched and carries no usage.
        XCTAssertThrowsError(try ModelRuntime.withDroppedToolCallsPromptUsage(
            promptTokens: 120, cachedPromptTokens: 0, completionTokens: 1
        ) { () throws -> Int in throw ToolSelectionPolicy.outputError("x") }) { error in
            XCTAssertNil((error as? APIError)?.billedUsage)
            XCTAssertNil(InferenceRelay.errorEndFrame(requestID: "r", error: error as! APIError, chunksSent: 0)["usage"])
        }
    }

    func testErrorNamesEveryDroppedCallInOrder() {
        let error = ModelRuntime.droppedToolCallsError([
            ToolCallParser.DroppedToolCall(name: "rm", reason: .undeclaredFunction),
            ToolCallParser.DroppedToolCall(name: nil, reason: .truncatedCall),
        ], cutAtLength: true)
        XCTAssertEqual(error.status, 502)
        XCTAssertEqual(error.code, "tool_calls_dropped")
        XCTAssertEqual((error.envelope["error"] as? [String: Any])?["retryable"] as? Bool, false)
        XCTAssertTrue(error.message.contains("rm (undeclared_function), unnamed call (truncated_call)"), error.message)
        XCTAssertTrue(ModelRuntime.droppedToolCallsError([], cutAtLength: false).message.contains("(malformed_call)"))
    }

    /// SEC-2: the message names the first 16 calls and counts the rest.
    func testErrorMessageIsCapped() {
        let dropped = (0..<40).map { ToolCallParser.DroppedToolCall(name: "f\($0)", reason: .undeclaredFunction) }
        let message = ModelRuntime.droppedToolCallsError(dropped, cutAtLength: false).message
        XCTAssertTrue(message.contains("f0 (undeclared_function), f1 (undeclared_function)"), message)
        XCTAssertTrue(message.contains("f15 (undeclared_function), and 24 more"), message)
        XCTAssertFalse(message.contains("f16 "), message)
    }
}
