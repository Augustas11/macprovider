import Foundation
import XCTest
import MacProviderCore
@testable import macprovider_cli

/// #2675 (SPEC-018 v0.3.29): MiniMax M3 and Inkling 2 drop calls as GLM
/// does, so a turn whose every call was dropped and that wrote no prose
/// fails the same way: `tool_selection_validation_failed`, HTTP 502, naming
/// each dropped call and why, streamed and not. A turn with prose keeps its
/// prose and no error. GLM's cases are in `GLMPartialToolCallTests`.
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

    private func request(model: String, grammar: ToolCallGrammar) throws -> ChatCompletionRequest {
        let body: [String: Any] = [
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
            XCTAssertEqual(apiError.code, "tool_selection_validation_failed", file: file, line: line)
            XCTAssertEqual(apiError.type, "upstream_provider_error", file: file, line: line)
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
            (cut, "read_file (truncated_call)"),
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
            // Cut before the object closes.
            (#"<|message_model|>read_file<|content_invoke_tool_json|>{"name":"read_file","args":{"path":"/etc/ho"#, "read_file (truncated_call)"),
        ]
        for (answer, dropped) in cases {
            assertTurnFails(think + answer, request, dropped: dropped, markup: "<|")
            // Prose keeps the v0.3.20 reply.
            let withProse = try parse(think + "<|message_model|><|content_text|>Sure.<|end_message|>" + answer, request)
            XCTAssertTrue(withProse.toolCalls.isEmpty, answer)
            XCTAssertEqual(withProse.content.trimmingCharacters(in: .whitespacesAndNewlines), "Sure.", answer)
        }
    }

    func testErrorNamesEveryDroppedCallInOrder() {
        let error = ModelRuntime.droppedToolCallsError([
            ToolCallParser.DroppedToolCall(name: "rm", reason: .undeclaredFunction),
            ToolCallParser.DroppedToolCall(name: nil, reason: .truncatedCall),
        ])
        XCTAssertEqual(error.status, 502)
        XCTAssertEqual(error.code, "tool_selection_validation_failed")
        XCTAssertTrue(error.message.contains("rm (undeclared_function), unnamed call (truncated_call)"), error.message)
        XCTAssertTrue(ModelRuntime.droppedToolCallsError([]).message.contains("(malformed_call)"))
    }
}
