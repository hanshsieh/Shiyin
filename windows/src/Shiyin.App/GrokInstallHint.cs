using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Shiyin.LLM;
using Shiyin.Localization;

namespace Shiyin.App;

/// <summary>沒有 grok 時只給可以複製的安裝指令，裝好再重新檢查</summary>
static class GrokInstallHint
{
    public static FrameworkElement Build(Action recheck)
    {
        var command = Ui.Text(GrokWelcome.InstallCommand, 13, select: true);
        command.FontFamily = new FontFamily("Consolas");
        // 「複製」在共用的翻譯表裡是複製會議，這裡是複製到剪貼簿
        var copyLabel = L.English ? "Copy" : "複製"; // l10n-skip
        Microsoft.UI.Xaml.Controls.Button? copy = null;
        copy = Ui.Button(copyLabel, () =>
        {
            Copy.Text(GrokWelcome.InstallCommand);
            copy!.Content = L.T("已複製");
        });
        return Ui.Column(6,
            Ui.Text(L.T("這台電腦還沒有 grok。打開 PowerShell，貼上這一行安裝："), 13),
            Ui.Row(8, command, copy),
            Ui.Button(L.T("重新檢查"), recheck),
            Ui.Caption(L.T("裝好之後在 PowerShell 執行 grok login，再按「重新檢查」。")));
    }
}
