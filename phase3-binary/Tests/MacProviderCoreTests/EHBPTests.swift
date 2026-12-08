import XCTest
import Foundation
@testable import MacProviderCore

final class EHBPTests: XCTestCase {
    func testConformanceDeriveAndDecryptVectors() throws {
        let exportedSecret = try XCTUnwrap(Data(ehbpHex: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"))
        let requestEnc = try XCTUnwrap(Data(ehbpHex: "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f"))
        let responseNonce = try XCTUnwrap(Data(ehbpHex: "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"))

        let km = try ehbpDeriveResponseKeys(
            exportedSecret: exportedSecret,
            requestEnc: requestEnc,
            responseNonce: responseNonce
        )
        XCTAssertEqual(km.key.withUnsafeBytes { Data($0) }.ehbpHexString, "40ec528847cd4e928449f2ed1a70a7d1e8ee317d5e900424fc1dd5b0475b97f7")
        XCTAssertEqual(km.nonceBase.ehbpHexString, "f8b0ce9466f27aa6243c65f9")

        let tok = EHBPSessionRecoveryToken(exportedSecret: exportedSecret, requestEnc: requestEnc)

        let singleWire = try XCTUnwrap(Data(ehbpHex: "0000002647e74d9a561b60ff42ac7ffbb4caf6b6d5ad0bb7621e41840d2ab7de7208ff7a59d0a2a482cc"))
        let plain = try ehbpDecryptResponseBody(token: tok, responseNonce: responseNonce, encryptedData: singleWire)
        XCTAssertEqual(plain.ehbpHexString, "68656c6c6f2066726f6d207465737420766563746f72")

        // Streaming byte-by-byte / fragmented decryption across frame boundaries.
        let multiWire = try XCTUnwrap(Data(ehbpHex: "0000001340ec44d12c444bc9dd4c9065bd70601249f60900000013d45408abbff98ad579cf340d35c575d02107a60000001525273c814b6670b2645cd60de697580e3a02597bb1"))
        var dec = try tok.makeResponseDecryptor(responseNonce: responseNonce)
        var assembled = Data()
        for offset in stride(from: 0, to: multiWire.count, by: 7) {
            let chunk = multiWire.subdata(in: offset..<min(offset + 7, multiWire.count))
            for p in try dec.push(chunk) {
                assembled.append(p)
            }
        }
        try dec.finish()
        XCTAssertEqual(assembled.ehbpHexString, "6f6e6574776f7468726565")
    }

    func testConformanceConfigAndTokenRejectionVectors() throws {
        let validConfig = try XCTUnwrap(Data(ehbpHex: "0000200707070707070707070707070707070707070707070707070707070707070707000400010002"))
        let id = try EHBPIdentity(config: validConfig)
        XCTAssertEqual(id.publicKeyBytes.ehbpHexString, "0707070707070707070707070707070707070707070707070707070707070707")
        XCTAssertEqual(id.marshalConfig(), validConfig)

        let badConfigs: [(String, EHBPErrorCode)] = [
            ("", .invalidKeyConfig),
            ("0000", .invalidKeyConfig),
            ("00002007070707070707070707070707070707", .invalidKeyConfig),
            ("00002007070707070707070707070707070707070707070707070707070707070707070000", .invalidKeyConfig),
            ("000010046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5000400010002", .unsupportedSuite),
            ("000020070707070707070707070707070707070707070707070707070707070707070700080001000200010002", .unsupportedSuite),
        ]
        for (hexStr, expectedCode) in badConfigs {
            do {
                _ = try EHBPIdentity(config: Data(ehbpHex: hexStr)!)
                XCTFail("expected error for \(hexStr)")
            } catch let err as EHBPError {
                XCTAssertEqual(err.code, expectedCode)
            }
        }

        let badTokens = ["null", "[]", "{}", "{\"exportedSecret\":7,\"requestEnc\":\"\(String(repeating: "00", count: 32))\"}"]
        for raw in badTokens {
            do {
                _ = try EHBPSessionRecoveryToken(json: Data(raw.utf8))
                XCTFail("expected invalidToken for \(raw)")
            } catch let err as EHBPError {
                XCTAssertEqual(err.code, .invalidToken)
            }
        }
    }

    func testServerIdentityAndClientRoundTripAndAuthorityGuards() throws {
        let server = EHBPServerIdentity()
        let clientIdentity = try EHBPIdentity(config: server.configBytes)

        // Encrypt multipart request on client side and decrypt on server side.
        let promptJSON = Data("{\"model\":\"qwen3.8-27b\",\"messages\":[{\"role\":\"user\",\"content\":\"hello swift ehbp\"}]}".utf8)
        let (encryptedReq, reqCtx) = try clientIdentity.encryptRequest(body: promptJSON)
        let token = try ehbpExtractSessionRecoveryToken(context: reqCtx)

        let (decryptedReq, respCtx) = try server.decryptFullRequest(
            encapsulatedKeyHeaderValues: [reqCtx.requestEnc.ehbpHexString],
            encryptedBody: encryptedReq
        )
        XCTAssertEqual(decryptedReq, promptJSON)

        var (nonceHex, respEncryptor) = try respCtx.makeResponseEncryptor()
        let frame1 = try respEncryptor.sealFrame(Data("data: {\"ok\":1}\n\n".utf8))
        let frame2 = try respEncryptor.sealFrame(Data("data: [DONE]\n\n".utf8))
        let wireResp = frame1 + frame2 + (try respEncryptor.finish() ?? Data())

        let decryptedResp = try ehbpDecryptResponseBody(
            token: token,
            responseNonce: try XCTUnwrap(Data(ehbpHex: nonceHex)),
            encryptedData: wireResp
        )
        XCTAssertEqual(String(decoding: decryptedResp, as: UTF8.self), "data: {\"ok\":1}\n\ndata: [DONE]\n\n")

        // Authority confusion + reserved headers blocked on EHBPClient.
        let client = EHBPClient(baseURL: "https://api.malibu.tech", identity: clientIdentity)
        XCTAssertThrowsError(try client.resolveURL("https://other.invalid/v1/chat/completions")) { err in
            XCTAssertEqual((err as? EHBPError)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try client.resolveURL("//attacker.invalid/v1/chat/completions")) { err in
            XCTAssertEqual((err as? EHBPError)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try client.resolveURL("https://api.malibu.tech@attacker.invalid/v1/chat/completions")) { err in
            XCTAssertEqual((err as? EHBPError)?.code, .invalidInput)
        }
        XCTAssertEqual(try client.resolveURL("@attacker.invalid/v1/chat/completions").host, "api.malibu.tech")
        XCTAssertThrowsError(try EHBPClient.callerHeaders([EHBPProtocol.encapsulatedKeyHeader: "00"])) { err in
            XCTAssertEqual((err as? EHBPError)?.code, .invalidInput)
        }

        // Duplicate encapsulated key rejected cleanly.
        XCTAssertThrowsError(try server.decryptFullRequest(
            encapsulatedKeyHeaderValues: [reqCtx.requestEnc.ehbpHexString, reqCtx.requestEnc.ehbpHexString],
            encryptedBody: encryptedReq
        )) { err in
            XCTAssertEqual((err as? EHBPError)?.code, .invalidEncapsulatedKey)
        }

        // Key mismatch triggers .keyConfigMismatch so caller can refresh and retry.
        let otherServer = EHBPServerIdentity()
        XCTAssertThrowsError(try otherServer.decryptFullRequest(
            encapsulatedKeyHeaderValues: [reqCtx.requestEnc.ehbpHexString],
            encryptedBody: encryptedReq
        )) { err in
            XCTAssertEqual((err as? EHBPError)?.code, .keyConfigMismatch)
        }
    }
}
