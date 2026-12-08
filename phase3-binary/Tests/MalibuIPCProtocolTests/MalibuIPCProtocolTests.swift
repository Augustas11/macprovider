import Foundation
import MalibuIPCProtocol
import XCTest

final class MalibuIPCProtocolTests: XCTestCase {
    func testControlSocketLineFramingRoundTripAndPartialBuffer() throws {
        let first = Data(#"{"type":"status_request"}"#.utf8)
        let second = Data(#"{"type":"service_status_request"}"#.utf8)
        let partial = Data(#"{"type":"metrics"#.utf8)

        var stream = try ControlSocketLineFraming.framePayload(first)
        stream.append(try ControlSocketLineFraming.framePayload(second))
        stream.append(partial)

        let lines = try ControlSocketLineFraming.extractLines(from: &stream)
        XCTAssertEqual(lines, [first, second])
        XCTAssertEqual(stream, partial)
    }

    func testControlSocketLineFramingRejectsEmbeddedNewlineAndOversizedFrame() {
        XCTAssertThrowsError(
            try ControlSocketLineFraming.framePayload(Data("{\"a\":1}\n".utf8))
        ) { error in
            XCTAssertEqual(error as? ControlSocketLineFraming.FramingError, .embeddedNewline)
        }

        let oversized = Data(repeating: 0x61, count: ControlSocketLineFraming.maxFrameBytes)
        XCTAssertThrowsError(
            try ControlSocketLineFraming.framePayload(oversized)
        ) { error in
            XCTAssertEqual(
                error as? ControlSocketLineFraming.FramingError,
                .frameTooLarge(ControlSocketLineFraming.maxFrameBytes)
            )
        }
    }

    func testConfigUpdateAndServiceStatusCodableRoundTrip() throws {
        let req = ControlConfigUpdateRequest(
            action: .setWarmModels,
            warmModels: ["mlx-community/Qwen3-8B-4bit"]
        )
        let reqData = try JSONEncoder().encode(req)
        XCTAssertEqual(try JSONDecoder().decode(ControlConfigUpdateRequest.self, from: reqData), req)

        let reply = ControlConfigUpdateReply(
            action: .enableLocalAPIKey,
            status: "ok",
            localAPIKeyPath: "/tmp/local-api.key"
        )
        let replyData = try JSONEncoder().encode(reply)
        XCTAssertEqual(try JSONDecoder().decode(ControlConfigUpdateReply.self, from: replyData), reply)

        let status = ControlServiceStatusReply(
            providerPID: 4242,
            enginePID: 4243,
            programPath: "/usr/local/bin/macprovider-cli",
            configPath: "/tmp/config.yaml",
            httpPort: 8080,
            localOnly: true,
            currentModelID: "mlx-community/Qwen3-8B-4bit",
            runtimeState: "ready"
        )
        let statusData = try JSONEncoder().encode(status)
        XCTAssertEqual(try JSONDecoder().decode(ControlServiceStatusReply.self, from: statusData), status)
    }

    func testPrivacyCodeBoundFrameAndStatementRoundTrip() throws {
        let nonce = PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x11, count: 32))
        let digest = PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x22, count: 32))
        let seKey = Data(repeating: 0x33, count: 64).base64EncodedString()
        let idKey = PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x44, count: 32))
        let appAttestKeyID = PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x55, count: 32))

        let request = PrivacyCodeBoundRequest(
            providerID: "prov-2735",
            assignedSession: "sess-1",
            nonce: nonce,
            postureDigest: digest,
            sePublicKey: seKey,
            identityPublicKey: idKey
        )
        let decodedRequest = try PrivacyCodeBoundRequest(object: request.wireObject)
        XCTAssertEqual(decodedRequest, request)

        let statement = PrivacyCodeBoundStatement(
            version: .v2,
            request: request,
            appAttestKeyID: appAttestKeyID,
            runtimeTeamID: "ABCDE12345",
            runtimeSigningIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier,
            runtimeCDHash: String(repeating: "a", count: 40),
            runtimeCSFlags: PrivacyCodeBoundConstants.requiredCSFlags,
            checkedAtUnix: 1_780_000_000
        )
        XCTAssertEqual(try PrivacyCodeBoundStatement(object: statement.wireObject), statement)
        XCTAssertFalse(try statement.framing().isEmpty)

        var padded = try PrivacyCodeBoundFrame.encode(request.wireObject)
        let padBytes = (4 - (padded.count % 4)) % 4
        padded.append(Data(repeating: 0, count: padBytes))
        let decodedWire = try PrivacyCodeBoundFrame.decode(paddedFrame: padded)
        XCTAssertEqual(try PrivacyCodeBoundRequest(object: decodedWire), request)
    }
}
