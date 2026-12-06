import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class SerialToolTurnTests: XCTestCase {
    private let twoCalls = #"""
    <tool_call>{"name":"find_definition","arguments":{"symbol":"ToolCallParser"}}</tool_call>
    leftover junk
    <tool_call>{"name":"list_references","arguments":{"symbol":"ToolCallParser"}}</tool_call>
    """#

    /// #2107: omitted parallel_tool_calls is parallel (the OpenAI default).
    func testOmittedParallelPreservesEveryTool() throws {
        let parsed = try ModelRuntime.parseGeneratedOutput(
            filteredText: twoCalls, generatedTokenIDs: [], decode: { _ in "" },
            request: try request(parallelToolCalls: nil),
            mode: .complete(finishReason: "stop"), defaultCompletionTokens: 12, toolCallPrefill: nil
        )
        XCTAssertEqual(parsed.toolCalls.map(\.functionName), ["find_definition", "list_references"])
    }

    func testExplicitFalseKeepsOnlyFirstTool() throws {
        let parsed = try ModelRuntime.parseGeneratedOutput(
            filteredText: twoCalls,
            generatedTokenIDs: [],
            decode: { _ in "" },
            request: try request(parallelToolCalls: false),
            mode: .complete(finishReason: "stop"),
            defaultCompletionTokens: 12, toolCallPrefill: nil
        )
        XCTAssertEqual(parsed.toolCalls.map(\.functionName), ["find_definition"])
        XCTAssertEqual(parsed.generatedCompletionTokens, 12)
        XCTAssertEqual(parsed.content, "")
    }

    func testParallelTruePreservesBothToolsInOrder() throws {
        let parsed = try ModelRuntime.parseGeneratedOutput(
            filteredText: twoCalls,
            generatedTokenIDs: [],
            decode: { _ in "" },
            request: try request(parallelToolCalls: true),
            mode: .complete(finishReason: "stop"),
            defaultCompletionTokens: 12, toolCallPrefill: nil
        )
        XCTAssertEqual(
            parsed.toolCalls.map(\.functionName),
            ["find_definition", "list_references"]
        )
    }

    func testSerialStopPredicateRequiresCompletedCall() throws {
        var emitter = NativeToolCallStreamEmitter(
            modelID: "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit",
            allowedFunctionNames: ["read"]
        )
        let serial = try request(parallelToolCalls: false)
        XCTAssertFalse(serial.stopsAfterFirstCompleteToolCall && emitter.hasCompletedValidToolCall)
        _ = emitter.observe(#"<tool_call>{"name":"read","arguments":{"path":"Makefile"}}"#)
        XCTAssertTrue(serial.stopsAfterFirstCompleteToolCall && emitter.hasCompletedValidToolCall)
        let parallel = try request(parallelToolCalls: true)
        XCTAssertFalse(parallel.stopsAfterFirstCompleteToolCall && emitter.hasCompletedValidToolCall)
    }

    private func request(parallelToolCalls: Bool?) throws -> ChatCompletionRequest {
        var body: [String: Any] = [
            "model": "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit",
            "messages": [["role": "user", "content": "hi"]],
            "tools": [
                functionTool("find_definition"),
                functionTool("list_references"),
                functionTool("read"),
            ],
        ]
        if let parallelToolCalls {
            body["parallel_tool_calls"] = parallelToolCalls
        }
        return try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: body))
    }

    private func functionTool(_ name: String) -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "parameters": ["type": "object", "properties": [:] as [String: Any]],
            ],
        ]
    }
}
