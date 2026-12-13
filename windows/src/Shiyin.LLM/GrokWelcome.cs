using Shiyin.Localization;

namespace Shiyin.LLM;

/// <summary>歡迎頁第一題的 Grok。沒裝 grok 時沒有可選的整理工具，只給可以複製的安裝指令（issue #7）</summary>
public static class GrokWelcome
{
    public const string Segment = "grok";
    /// <summary>Windows 的安裝指令。沒有 grok 時這一行可以複製</summary>
    public const string InstallCommand = "irm https://x.ai/cli/install.ps1 | iex";

    public sealed record Option(LLMProvider Provider, string Title, string Cost);

    /// <summary>「你平常用哪個 AI？」。Grok 在 Gemini 後面、其他前面，最後仍是先不用</summary>
    public static List<(string Code, string Label)> FirstSteps(bool cloud)
    {
        var steps = new List<(string Code, string Label)>();
        if (cloud) steps.Add(("cloud", L.T("拾音雲端")));
        steps.Add(("claude", "Claude"));
        steps.Add(("chatgpt", "ChatGPT"));
        steps.Add(("gemini", "Gemini"));
        steps.Add((Segment, "Grok"));
        steps.Add(("other", L.T("其他")));
        steps.Add(("none", L.T("先不用")));
        return steps;
    }

    /// <summary>裝了才有一個可選的整理工具。沒裝是空的，不能選、也不會寫進設定</summary>
    public static List<Option> Options(bool installed) => installed
        ? [new(LLMProvider.Grok, L.T("Grok（這台已經裝了 grok CLI）"), L.T("用你的 Grok Build 訂閱，不另外收費"))]
        : [];
}
