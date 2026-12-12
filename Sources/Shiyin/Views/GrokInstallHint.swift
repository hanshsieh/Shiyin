import AppKit
import SwiftUI

/// 歡迎頁第一題的 Grok，以及沒安裝時只給複製的安裝指令（issue #4）
enum GrokWelcome {
    static let segment = "grok"
    /// macOS 的安裝指令。沒有 grok 時這一行可以複製，沒有可選的整理工具
    static let installCommand = "curl -fsSL https://x.ai/cli/install.sh | bash"

    struct Option: Equatable {
        var provider: LLMProvider
        var title: String
        var cost: String
    }

    /// 「你平常用哪個 AI？」的選項。Grok 在 Gemini 後面、其他前面
    static func firstSteps(cloud: Bool) -> [(String, String)] {
        (cloud ? [("cloud", String(localized: "拾音雲端"))] : [])
            + [("claude", "Claude"), ("chatgpt", "ChatGPT"), ("gemini", "Gemini"),
               (segment, "Grok"), ("other", String(localized: "其他")), ("none", String(localized: "先不用"))]
    }

    /// 裝了才有一個可選的整理工具。沒裝是空的，不能選、也不會寫進設定
    static func options(installed: Bool) -> [Option] {
        guard installed else { return [] }
        return [Option(provider: .grok,
                       title: String(localized: "Grok（這台已經裝了 grok CLI）"),
                       cost: String(localized: "用你的 Grok Build 訂閱，不另外收費"))]
    }
}

/// 沒有 grok 時的說明：只給可以複製的安裝指令，裝好再重新檢查
struct GrokInstallHint: View {
    var onRecheck: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("這台 Mac 還沒有 grok。打開「終端機」，貼上這一行安裝：")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(verbatim: GrokWelcome.installCommand)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.12)))
                Button(copied ? String(localized: "已複製") : MeetingLanguage.ui(zh: "複製", en: "Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(GrokWelcome.installCommand, forType: .string)
                    copied = true
                }
            }
            Button("重新檢查") {
                copied = false
                onRecheck()
            }
            Text("裝好之後在終端機執行 grok login，再按「重新檢查」。").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
