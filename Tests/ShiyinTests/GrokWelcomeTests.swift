import XCTest
@testable import Shiyin

/// 歡迎頁第一題的 Grok：裝了才可以選，沒裝只給安裝指令
@MainActor
final class GrokWelcomeTests: ShiyinTestCase {
    func testFirstQuestionIncludesGrokAndStillOffersSkip() {
        let steps = OnboardingUsual.firstSteps(cloud: false)
        XCTAssertEqual(steps.map(\.0), ["claude", "chatgpt", "gemini", "grok", "other", "none"])
        XCTAssertEqual(steps.first { $0.0 == "grok" }?.1, "Grok")
        XCTAssertEqual(steps.last?.1, "先不用")
        XCTAssertEqual(OnboardingUsual.firstSteps(cloud: true).map(\.0).first, "cloud")
        XCTAssertTrue(OnboardingUsual.firstSteps(cloud: true).map(\.0).contains("grok"))
    }

    func testInstalledChoiceUsesTheSubscriptionCost() {
        let options = GrokWelcome.options(installed: true)
        XCTAssertEqual(options.map(\.provider), [.grok])
        XCTAssertEqual(options[0].title, "Grok（這台已經裝了 grok CLI）")
        XCTAssertEqual(options[0].cost, "用你的 Grok Build 訂閱，不另外收費")
    }

    func testNotInstalledHasNothingToSelect() {
        XCTAssertTrue(GrokWelcome.options(installed: false).isEmpty)
        XCTAssertEqual(GrokWelcome.installCommand, "curl -fsSL https://x.ai/cli/install.sh | bash")
    }
}
