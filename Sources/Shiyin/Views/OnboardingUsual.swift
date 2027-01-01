import Foundation

/// 引導第一段「你平常用哪個 AI？」（R44.6、design §33.4）：選項清單。
enum OnboardingUsual {
    /// 「你平常用哪個 AI？」的選項。
    ///
    /// - Parameter cloud: 登入了拾音雲端、雲端有提供整理。為 `true` 時拾音雲端排第一個（R136.6）。
    /// - Returns: 分段控制用的代號和顯示名稱。
    static func firstSteps(cloud: Bool) -> [(String, String)] {
        (cloud ? [("cloud", String(localized: "拾音雲端"))] : [])
            + [("claude", "Claude"), ("chatgpt", "ChatGPT"), ("gemini", "Gemini"),
               (GrokWelcome.segment, "Grok"), ("other", String(localized: "其他")), ("none", String(localized: "先不用"))]
    }
}
