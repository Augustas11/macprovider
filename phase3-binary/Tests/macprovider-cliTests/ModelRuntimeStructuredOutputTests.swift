import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class ModelRuntimeStructuredOutputTests: XCTestCase {
    func testJsonSchemaValidOutputReturnsOriginalJSONString() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: #"{"name":"Ada","age":37}"#, finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner))
        let result = try await runtime.complete(Self.request(responseFormat: Self.jsonSchemaResponseFormat()))

        XCTAssertEqual(result.content, #"{"name":"Ada","age":37}"#)
    }

    func testMalformedJsonResponseIs502RetryableAfterInference() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: "not json", finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: Self.jsonSchemaResponseFormat())),
            status: 502,
            code: "malformed_json_response",
            retryable: true
        )
    }

    func testEmptyStructuredOutputIsNotRetryable() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: "", finishReason: "stop", promptTokens: 1, completionTokens: 0, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: Self.jsonSchemaResponseFormat())),
            status: 502,
            code: "malformed_json_response",
            retryable: false
        )
    }

    func testWhitespaceOnlyStructuredOutputIsNotRetryable() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: "   \n\t", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: Self.jsonSchemaResponseFormat())),
            status: 502,
            code: "malformed_json_response",
            retryable: false
        )
    }

    func testJsonSchemaDepthOverflowReturnsStructuredEnvelope() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: Self.nestedArrayJSON(jsonDepth: 33), finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: Self.deepArrayResponseFormat())),
            status: 502,
            code: "json_schema_validation_failed",
            retryable: true
        )
    }

    func testIntegerSchemaRejectsDoubleOutput() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: #"{"age":1.0}"#, finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: Self.integerConstResponseFormat())),
            status: 502,
            code: "json_schema_validation_failed",
            retryable: true,
            param: "/age"
        )
    }

    func testJsonSchemaValidationFailureReportsPointer() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: #"{"name":"Ada","age":"old"}"#, finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: Self.jsonSchemaResponseFormat())),
            status: 502,
            code: "json_schema_validation_failed",
            retryable: true,
            param: "/age"
        )
    }

    func testStreamingJsonSchemaValidatesBuyerVisibleDeltasBeforeSuccess() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: #"{"name":"Ada","age":"old"}"#, finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner))
        let request = try Self.request(responseFormat: Self.jsonSchemaResponseFormat(), stream: true)
        let handle = try await runtime.acquireRequestHandle(request)
        let visible = LockedString()

        await XCTAssertAsyncAPIError(
            try await runtime.stream(request, with: handle) { chunk in
                if case .content(let text) = chunk {
                    visible.append(text)
                }
            },
            status: 502,
            code: "json_schema_validation_failed",
            retryable: true,
            param: "/age"
        )
        XCTAssertEqual(visible.value, "", "Rejected structured content must never reach the buyer")
    }

    // Non-strict schemas remain advisory; JSON syntax is still guaranteed.
    func testNonStrictJsonSchemaDoesNotValidateInstanceShape() async throws {
        for content in [#"{"name":"Ada","age":"old"}"#, "[]", "null"] {
            let runtime = Self.runtimeReturning(CompletionResult(content: content, finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner))
            let result = try await runtime.complete(Self.request(responseFormat: Self.nonStrictJsonSchemaResponseFormat()))
            XCTAssertEqual(result.content, content)

            let request = try Self.request(responseFormat: Self.nonStrictJsonSchemaResponseFormat(), stream: true)
            let handle = try await runtime.acquireRequestHandle(request)
            let visible = LockedString()
            _ = try await runtime.stream(request, with: handle) { chunk in
                if case .content(let text) = chunk {
                    visible.append(text)
                }
            }
            XCTAssertEqual(visible.value, content)
        }
        XCTAssertTrue(ModelRuntime.requiresStructuredValidation(try Self.request(responseFormat: Self.nonStrictJsonSchemaResponseFormat()).responseFormat))
        XCTAssertTrue(ModelRuntime.requiresStructuredValidation(try Self.request(responseFormat: Self.jsonSchemaResponseFormat()).responseFormat))
    }

    func testNonStrictJsonSchemaRejectsMalformedJSON() async throws {
        for content in ["not json", ""] {
            let runtime = Self.runtimeReturning(CompletionResult(content: content, finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner))
            await XCTAssertAsyncAPIError(
                try await runtime.complete(Self.request(responseFormat: Self.nonStrictJsonSchemaResponseFormat())),
                status: 502, code: "malformed_json_response", retryable: !content.isEmpty)
            let request = try Self.request(responseFormat: Self.nonStrictJsonSchemaResponseFormat(), stream: true)
            let handle = try await runtime.acquireRequestHandle(request)
            let visible = LockedString()
            await XCTAssertAsyncAPIError(
                try await runtime.stream(request, with: handle) { chunk in
                    if case .content(let text) = chunk { visible.append(text) }
                },
                status: 502, code: "malformed_json_response", retryable: !content.isEmpty)
            XCTAssertEqual(visible.value, "")
        }
    }

    func testStreamingJsonSchemaPreservesKVCacheReuseTelemetry() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(
            content: #"{"name":"Ada","age":37}"#,
            finishReason: "stop",
            promptTokens: 10,
            cachedPromptTokens: 4,
            kvCacheBytesReused: 128,
            completionTokens: 2,
            settlementDisposition: .eligibleOwner
        ))
        let request = try Self.request(responseFormat: Self.jsonSchemaResponseFormat(), stream: true)
        let handle = try await runtime.acquireRequestHandle(request)

        let result = try await runtime.stream(request, with: handle) { _ in }

        XCTAssertEqual(result.cachedPromptTokens, 4)
        XCTAssertEqual(result.kvCacheReuseRatio, 0.4, accuracy: 0.000_001)
        XCTAssertEqual(result.kvCacheBytesReused, 128)
    }

    func testStreamingJsonObjectWhitespaceOnlyIsTerminalMalformedJSON() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: " \n\t", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner))
        let request = try Self.request(responseFormat: ["type": "json_object"], stream: true)
        let handle = try await runtime.acquireRequestHandle(request)

        await XCTAssertAsyncAPIError(
            try await runtime.stream(request, with: handle) { _ in },
            status: 502,
            code: "malformed_json_response",
            retryable: false
        )
    }

    func testJsonObjectRequiresObjectOrArray() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: #""scalar""#, finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: ["type": "json_object"])),
            status: 502,
            code: "malformed_json_response",
            retryable: true,
            messageContains: #"response_format: {"type":"text"}"#
        )
    }

    func testJsonObjectScalarMessageIncludesMigrationHint() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(content: #"true"#, finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner))

        await XCTAssertAsyncAPIError(
            try await runtime.complete(Self.request(responseFormat: ["type": "json_object"])),
            status: 502,
            code: "malformed_json_response",
            retryable: true,
            messageContains: "omit the field"
        )
    }

    func testToolCallsSkipSchemaValidation() async throws {
        let runtime = Self.runtimeReturning(CompletionResult(
            content: "",
            finishReason: "tool_calls",
            promptTokens: 1,
            completionTokens: 2,
            toolCalls: [ToolCall(id: "call_0123456789abcdef", functionName: "lookup", arguments: #"{"id":"1"}"#)],
            settlementDisposition: .eligibleOwner
        ))
        let result = try await runtime.complete(Self.request(responseFormat: Self.jsonSchemaResponseFormat()))

        XCTAssertEqual(result.toolCalls?.first?.functionName, "lookup")
    }

    private static func runtimeReturning(_ completion: CompletionResult) -> ModelRuntime {
        ModelRuntime(
            modelID: "fixture-model",
            warmSwapEnabled: false,
            loader: { _ in throw TestError.unexpectedLoad },
            testCompletion: { _, _ in completion }
        )
    }

    private static func request(responseFormat: [String: Any], stream: Bool = false) throws -> ChatCompletionRequest {
        let body: [String: Any] = [
            "model": "fixture-model",
            "messages": [["role": "user", "content": "Return a person"]],
            "response_format": responseFormat,
            "stream": stream,
        ]
        return try ChatCompletionRequest.parse(data: try JSONSerialization.data(withJSONObject: body))
    }

    private static func nonStrictJsonSchemaResponseFormat() -> [String: Any] {
        [
            "type": "json_schema",
            "json_schema": [
                "name": "person-v1",
                "strict": false,
                "schema": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string"],
                        "nick": ["anyOf": [["type": "string"], ["type": "null"]]],
                    ],
                    "required": ["name"],
                ],
            ],
        ]
    }

    private static func jsonSchemaResponseFormat() -> [String: Any] {
        [
            "type": "json_schema",
            "json_schema": [
                "name": "person-v1",
                "strict": true,
                "schema": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string"],
                        "age": ["type": "number"],
                    ],
                    "required": ["name", "age"],
                    "additionalProperties": false,
                ],
            ],
        ]
    }

    private static func deepArrayResponseFormat() -> [String: Any] {
        [
            "type": "json_schema",
            "json_schema": [
                "name": "deep-array",
                "strict": true,
                "schema": nestedArraySchema(depth: 32),
            ],
        ]
    }

    private static func integerConstResponseFormat() -> [String: Any] {
        [
            "type": "json_schema",
            "json_schema": [
                "name": "integer-const",
                "strict": true,
                "schema": [
                    "type": "object",
                    "properties": [
                        "age": ["type": "integer", "const": 1],
                    ],
                    "required": ["age"],
                    "additionalProperties": false,
                ],
            ],
        ]
    }

    private static func nestedArraySchema(depth: Int) -> [String: Any] {
        if depth == 1 {
            return ["type": "integer"]
        }
        return ["type": "array", "items": nestedArraySchema(depth: depth - 1)]
    }

    private static func nestedArrayJSON(jsonDepth: Int) -> String {
        String(repeating: "[", count: jsonDepth - 1) + "0" + String(repeating: "]", count: jsonDepth - 1)
    }

    private enum TestError: Error {
        case unexpectedLoad
    }

    private func XCTAssertAsyncAPIError(
        _ expression: @autoclosure () async throws -> CompletionResult,
        status: Int,
        code: String,
        retryable: Bool,
        messageContains: String? = nil,
        param: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await expression()
            XCTFail("expected APIError", file: file, line: line)
        } catch let error as APIError {
            XCTAssertEqual(error.status, status, file: file, line: line)
            XCTAssertEqual(error.code, code, file: file, line: line)
            XCTAssertEqual(error.inferenceRan, true, file: file, line: line)
            XCTAssertEqual(error.settlementRan, true, file: file, line: line)
            let envelope = error.envelope["error"] as? [String: Any]
            XCTAssertEqual(envelope?["retryable"] as? Bool, retryable, file: file, line: line)
            if let messageContains {
                XCTAssertTrue(error.message.contains(messageContains), "message \(String(reflecting: error.message)) did not contain \(String(reflecting: messageContains))", file: file, line: line)
            }
            if let param {
                XCTAssertEqual(error.param, param, file: file, line: line)
            }
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }

    func append(_ value: String) {
        lock.lock()
        text += value
        lock.unlock()
    }
}
