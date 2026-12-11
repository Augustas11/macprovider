import XCTest
@testable import Malibu

final class ModelDisplayNameTests: XCTestCase {
    func testExplicitDisplayNameTakesPrecedenceOverSlug() {
        XCTAssertEqual(
            ModelDisplayName.format(
                "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
                explicitDisplayName: "GLM 5.3 Flash Custom"
            ),
            "GLM 5.3 Flash Custom"
        )
    }

    func testBlankOrControlCharExplicitDisplayNameFallsBackToFormatter() {
        XCTAssertEqual(
            ModelDisplayName.format("zai-org/glm-5.3-uncensored", explicitDisplayName: "   "),
            "GLM 5.3 Uncensored"
        )
        XCTAssertEqual(
            ModelDisplayName.format("zai-org/glm-5.3-uncensored", explicitDisplayName: "Bad\nName"),
            "GLM 5.3 Uncensored"
        )
    }

    func testLocalStarterCatalogIDsUseExactCatalogDisplayNames() {
        XCTAssertEqual(ModelDisplayName.format("mlx-community/Qwen3-8B-4bit"), "Qwen3 8B (4-bit)")
        XCTAssertEqual(ModelDisplayName.format("mlx-community/Inkling-2-Mini-oQ4e-mtp"), "Inkling 2 Mini")
        XCTAssertEqual(
            ModelDisplayName.format("Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2"),
            "GLM 5.3 Flash Uncensored"
        )
        XCTAssertEqual(
            ModelDisplayName.format("aug11/DeepSeek-V4-Flash-0731-MXFP4-MLX-abliterated"),
            "DeepSeek V4 Flash Abliterated"
        )
    }

    func testFallbackFormattingStripsOrgAndArtifactNoise() {
        XCTAssertEqual(ModelDisplayName.format("zai-org/glm-5.3-uncensored"), "GLM 5.3 Uncensored")
        XCTAssertEqual(ModelDisplayName.format("meta-llama/Llama-3.3-70B-Instruct"), "Llama 3.3 70B Instruct")
        XCTAssertEqual(ModelDisplayName.format("Qwen/Qwen3-32B-8bit"), "Qwen3 32B (8-bit)")
        XCTAssertEqual(
            ModelDisplayName.format("mlx-community/DeepSeek-R1-Distill-Qwen-32B-mlx-fp16"),
            "DeepSeek R1 Distill Qwen 32B"
        )
        XCTAssertEqual(
            ModelDisplayName.format("custom-org/MiniMax-M2-oQ4e-DFlash2"),
            "MiniMax M2"
        )
    }

    func testFallbackPreservesOriginalWhenAllTokensArePackaging() {
        XCTAssertEqual(ModelDisplayName.format("org/mlx-oQ4e"), "mlx-oQ4e")
        XCTAssertEqual(ModelDisplayName.format(""), "")
    }

    func testGatewayDecodeModelsReadsOptionalDisplayNameAndKeepsCanonicalID() throws {
        let json = """
        {
          "data": [
            {
              "id": "zai-org/glm-5.3-uncensored",
              "display_name": "GLM 5.3 Uncensored",
              "max_context_tokens": 131072,
              "max_output_tokens": 8192
            },
            {
              "id": "mlx-community/Qwen3-8B-4bit",
              "display_name": "   ",
              "max_context_tokens": 32768
            },
            {
              "id": "custom/foo-bar-mlx",
              "display_name": "Bad\\u0007Name"
            }
          ]
        }
        """
        let models = try ConnectedGatewayClient.decodeModels(Data(json.utf8))
        XCTAssertEqual(models.count, 3)

        let byID = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })
        XCTAssertEqual(byID["zai-org/glm-5.3-uncensored"]?.displayName, "GLM 5.3 Uncensored")
        XCTAssertEqual(byID["zai-org/glm-5.3-uncensored"]?.humanReadableName, "GLM 5.3 Uncensored")
        XCTAssertEqual(byID["mlx-community/Qwen3-8B-4bit"]?.displayName, nil)
        XCTAssertEqual(byID["mlx-community/Qwen3-8B-4bit"]?.humanReadableName, "Qwen3 8B (4-bit)")
        XCTAssertEqual(byID["custom/foo-bar-mlx"]?.displayName, nil)
        XCTAssertEqual(byID["custom/foo-bar-mlx"]?.humanReadableName, "Foo Bar")
    }
}
