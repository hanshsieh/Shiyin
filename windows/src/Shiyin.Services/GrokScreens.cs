using SkiaSharp;
using Shiyin.LLM;
using Shiyin.Model;

namespace Shiyin.Services;

/// <summary>Windows 只有 Grok 送會議畫面。其他整理工具維持不送圖。文字照樣留在提示詞裡。</summary>
public static class GrokScreens
{
    public const int MaxImages = GrokCli.MaxImages;
    public const int MaxLongEdge = 1568;

    public static bool SendsImages(LLMProvider provider) => provider == LLMProvider.Grok;

    /// <summary>辨識出的畫面文字。有沒有附圖都留在提示詞裡</summary>
    public static string Block(IReadOnlyList<MeetingDocument> screens)
    {
        if (screens.Count == 0) return "";
        var lines = screens.Select(screen => $"[{TimeFormat.String(screen.At ?? 0)}] {string.Join(" ", screen.PageTexts)}");
        return "\n\n會議中的畫面：\n" + string.Join("\n", lines); // l10n-skip
    }

    /// <summary>超過 20 張時照時間平均挑，第一張和最後一張一定在（同 Mac）</summary>
    public static List<MeetingDocument> Pick(IReadOnlyList<MeetingDocument> screens)
    {
        if (screens.Count <= MaxImages) return [.. screens];
        var last = screens.Count - 1;
        return [.. Enumerable.Range(0, MaxImages).Select(i => screens[(int)Math.Round(i * last / (double)(MaxImages - 1), MidpointRounding.AwayFromZero)])];
    }

    public static List<byte[]> Load(LLMProvider provider, IReadOnlyList<MeetingDocument> screens, Func<MeetingDocument, string> pathOf)
    {
        if (!SendsImages(provider)) return [];
        var images = new List<byte[]>();
        foreach (var screen in Pick(screens))
        {
            var path = pathOf(screen);
            if (!File.Exists(path)) continue;
            if (Fit(File.ReadAllBytes(path)) is { } jpeg) images.Add(jpeg);
        }
        return images;
    }

    /// <summary>讀圖、長邊縮到 1568、存成 JPEG。讀不到的略過</summary>
    public static byte[]? Fit(byte[] bytes)
    {
        try
        {
            using var bitmap = SKBitmap.Decode(bytes);
            if (bitmap is null) return null;
            using var sized = Scaled(bitmap);
            using var image = SKImage.FromBitmap(sized);
            using var data = image.Encode(SKEncodedImageFormat.Jpeg, 80);
            return data?.ToArray();
        }
        catch (ArgumentException) { return null; }
    }

    static SKBitmap Scaled(SKBitmap bitmap)
    {
        var longEdge = Math.Max(bitmap.Width, bitmap.Height);
        if (longEdge <= MaxLongEdge || longEdge == 0) return bitmap.Copy();
        var scale = MaxLongEdge / (double)longEdge;
        var info = new SKImageInfo(Math.Max(1, (int)Math.Round(bitmap.Width * scale)), Math.Max(1, (int)Math.Round(bitmap.Height * scale)));
        return bitmap.Resize(info, new SKSamplingOptions(SKFilterMode.Linear, SKMipmapMode.None)) ?? bitmap.Copy();
    }
}

