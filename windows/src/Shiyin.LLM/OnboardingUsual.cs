using Shiyin.Localization;

namespace Shiyin.LLM;

/// <summary>引導第一段「你平常用哪個 AI？」（R44.6、M§33.4）：選項清單。Grok 在 Gemini 後面、其他前面，最後仍是先不用</summary>
public static class OnboardingUsual
{
    /// <summary>「你平常用哪個 AI？」的選項。Grok 在 Gemini 後面、其他前面。</summary>
    /// <param name="cloud">登入了拾音雲端、雲端有提供整理。為 true 時拾音雲端排第一個（R136.6）</param>
    /// <returns>分段控制用的代號和顯示名稱</returns>
    public static List<(string Code, string Label)> FirstSteps(bool cloud)
    {
        var steps = new List<(string Code, string Label)>();
        if (cloud) steps.Add(("cloud", L.T("拾音雲端")));
        steps.Add(("claude", "Claude"));
        steps.Add(("chatgpt", "ChatGPT"));
        steps.Add(("gemini", "Gemini"));
        steps.Add((GrokWelcome.Segment, "Grok"));
        steps.Add(("other", L.T("其他")));
        steps.Add(("none", L.T("先不用")));
        return steps;
    }
}
