import XCTest
@testable import Type4Me

final class MyTypeServiceTests: XCTestCase {
    /// Rejects unknown actions and oversized model output before entering an Agent workflow.
    func testManagedIntentResponseUsesOnlyExistingActions() throws {
        XCTAssertEqual(try AgentIntentClassifier.decodeManagedResponse("{\"intent\":\"wake\"}", maximumBytes: 256).intent, .wake)
        XCTAssertEqual(try AgentIntentClassifier.decodeManagedResponse("{\"intent\":\"uncertain\"}", maximumBytes: 256).confidence, 0)
        XCTAssertThrowsError(try AgentIntentClassifier.decodeManagedResponse("{\"intent\":\"send_everything\"}", maximumBytes: 256))
        XCTAssertThrowsError(try AgentIntentClassifier.decodeManagedResponse("{\"intent\":\"wake\"}", maximumBytes: 2))
    }

    /// Checks that account tokens cannot inject HTTP headers or replace service routing.
    func testServiceConfigurationsOnlyAcceptSafeTokens() throws {
        for token in ["", "short", String(repeating: "a", count: 32) + "\r\nX-Key: injected"] {
            XCTAssertNil(MyTypeASRConfig(credentials: ["accessToken": token]))
            XCTAssertNil(MyTypeLLMConfig(credentials: ["accessToken": token]))
        }
        let token = String(repeating: "test", count: 8)
        let config = try XCTUnwrap(MyTypeLLMConfig(credentials: [
            "accessToken": token, "baseURL": "https://untrusted.invalid/v1", "model": "other",
        ]))
        XCTAssertEqual(config.toLLMConfig().baseURL, MyTypeServiceConfiguration.baseURL)
        XCTAssertEqual(config.toLLMConfig().model, MyTypeServiceConfiguration.model)
        XCTAssertEqual(config.toCredentials(), ["accessToken": token])
        XCTAssertTrue(MyTypeASRConfig.credentialFields.allSatisfy(\.isSecure))
        XCTAssertTrue(MyTypeLLMConfig.credentialFields.allSatisfy(\.isSecure))
    }

    /// Preserves ten-minute recordings without changing other providers' time limits.
    func testServiceRecordingLimitRemainsTenMinutes() {
        XCTAssertEqual(ASRProviderRegistry.recordingDurationLimit(for: .mytype, config: nil), 600)
    }

    /// Requires explicit local activation, rather than activating from a connection file alone.
    func testExistingConnectionMetadataDoesNotRequestActivation() throws {
        let data = Data("""
        {"base_url":"unused","audio_url":"unused","model":"unused","token_file":"unused"}
        """.utf8)
        let payload = try JSONDecoder().decode(MyTypeServiceActivation.self, from: data)
        XCTAssertNil(payload.activationID)
    }

    /// Keeps the new provider and credential labels responsive to both supported languages.
    func testServiceLabelsFollowLanguagePreference() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "tf_language")
        defer {
            if let previous { defaults.set(previous, forKey: "tf_language") }
            else { defaults.removeObject(forKey: "tf_language") }
        }
        defaults.set("zh", forKey: "tf_language")
        XCTAssertEqual(ASRProvider.mytype.displayName, "MyType 服务（内测）")
        XCTAssertEqual(MyTypeLLMConfig.credentialFields.first?.label, "服务授权码")
        defaults.set("en", forKey: "tf_language")
        XCTAssertEqual(LLMProvider.mytype.displayName, "MyType Service (Beta)")
        XCTAssertEqual(MyTypeASRConfig.credentialFields.first?.label, "Service access code")
    }
}
