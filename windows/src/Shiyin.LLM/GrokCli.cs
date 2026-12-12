using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Shiyin.Localization;
using Shiyin.Notes;

namespace Shiyin.LLM;

/// <summary>
/// Grok Build CLI（grok）。用這台電腦已登入的 grok，不走 xAI API。
/// 每次在空的暫存資料夾執行，關掉記憶、子代理、網頁搜尋和內建工具；跑完刪掉這次的工作階段。不傳 --json-schema。
/// </summary>
public sealed class GrokCli(LLMClient client, string model) : ILLMBackend
{
    public const string SchemaInstruction = "\n\nRespond with only a JSON object that matches this JSON schema, with no other text:\n";

    public Task<string> GenerateJson(string system, string prompt, OutputFormat format, CancellationToken cancel) =>
        GenerateJson(system, prompt, format, cancel, null);

    public async Task<string> GenerateJson(string system, string prompt, OutputFormat format, CancellationToken cancel, IReadOnlyList<byte[]>? images)
    {
        var tool = client.Tools.Find("grok") ?? throw LLMException.NotInstalled("grok");
        var dir = TempDirectory.Create();
        string? session = null;
        try
        {
            var workspace = Path.Combine(dir, "workspace");
            Directory.CreateDirectory(workspace);
            var systemFile = Path.Combine(dir, "system.txt");
            await File.WriteAllTextAsync(systemFile, system, cancel);
            var args = Arguments(workspace, systemFile, model);
            foreach (var (image, index) in (images ?? []).Take(20).Select((image, index) => (image, index)))
            {
                var file = Path.Combine(dir, $"screen-{index + 1}.jpg");
                await File.WriteAllBytesAsync(file, image, cancel);
                args.Add("--image");
                args.Add(file);
            }
            args.AddRange(["-p", "-"]);
            var result = await client.Runner.Run(tool, args,
                prompt + SchemaInstruction + format.Schema, workspace, LLMClient.Timeout, cancel,
                line => session ??= SessionIdIn(line));
            var parsed = Parse(result.Stdout);
            session ??= parsed.SessionId;
            if (cancel.IsCancellationRequested) throw new OperationCanceledException(cancel);
            var detail = string.Join("\n", new[] { parsed.Error ?? "", result.StderrTail(500) }.Where(t => t.Length > 0));
            if (parsed.ToolsOn || ApprovalWaiting(detail))
                throw LLMException.Failed(L.T("grok 的工具沒有關掉，或正在等核准，這次整理已停止。"), FailureCause.CliError);
            if (LLMException.IsLoginProblem(detail)) throw LLMException.NotLoggedIn("grok");
            if (LLMException.IsLimitProblem(detail)) throw LLMException.CliLimited(LLMProvider.Grok, detail);
            if (parsed.Output is { } output) return output;
            if (detail.Length == 0) throw LLMException.Failed(L.F("grok 沒有回傳結果（結束代碼 %d）", result.ExitCode), FailureCauses.Cli(result));
            throw LLMException.Failed(detail.Length > 500 ? detail[..500] : detail, parsed.Error is null ? FailureCauses.Cli(result) : FailureCause.CliError);
        }
        finally
        {
            await DeleteSession(client, tool, session);
            TempDirectory.Delete(dir);
        }
    }

    public async Task<List<string>> ListModels(CancellationToken cancel)
    {
        if (client.Tools.Find("grok") is not { } tool) return [];
        try
        {
            var result = await client.Runner.Run(tool, ["models"], null, Path.GetTempPath(), TimeSpan.FromSeconds(30), cancel);
            return result.Succeeded ? Models(result.Stdout) : [];
        }
        catch (Exception e) when (e is IOException or TimeoutException or OperationCanceledException or System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            return [];
        }
    }

    /// <summary>每次整理的參數。模型沒填就不傳 --model。不傳 --json-schema</summary>
    public static List<string> Arguments(string cwd, string systemFile, string model)
    {
        var args = new List<string> { "--cwd", cwd, "--output-format", "json", "--no-memory", "--no-subagents", "--disable-web-search",
            "--max-turns", "1", "--tools", "", "--system-prompt-file", systemFile };
        if (model.Length > 0) args.AddRange(["--model", model]);
        return args;
    }

    public sealed record Parsed(string? Output = null, string? Error = null, string? SessionId = null, bool ToolsOn = false);

    public static Parsed Parse(string stdout)
    {
        JsonObject? o;
        try { o = JsonNode.Parse(OpenAICompatibleApi.ExtractJson(stdout)) as JsonObject; }
        catch (System.Text.Json.JsonException) { return new Parsed(); }
        if (o is null) return new Parsed();
        var session = SafeSessionId(Str(o["sessionId"]) ?? Str(o["session_id"]));
        var toolsOn = ToolsAdvertised(o);
        var stop = Str(o["stopReason"]) ?? "";
        var isError = o["is_error"] is JsonValue err && err.TryGetValue<bool>(out var flag) && flag || Str(o["subtype"]) == "error";
        var reply = NonEmpty(Str(o["text"])) ?? NonEmpty(Str(o["result"]));
        if (toolsOn) return new Parsed(Error: reply ?? stop, SessionId: session, ToolsOn: true);
        if (isError || StopIsFailure(stop))
            return new Parsed(Error: reply ?? NonEmpty(Str(o["error"])) ?? (stop.Length == 0 ? null : stop), SessionId: session);
        if (reply is not null)
        {
            var extracted = OpenAICompatibleApi.ExtractJson(reply);
            try
            {
                if (JsonNode.Parse(extracted) is JsonObject) return new Parsed(extracted, SessionId: session);
            }
            catch (System.Text.Json.JsonException) { }
            return new Parsed(reply, SessionId: session);
        }
        return new Parsed(SessionId: session);
    }

    public static string? SessionIdIn(string line)
    {
        if (!line.Contains("sessionId") && !line.Contains("session_id")) return null;
        var match = SessionIdPattern.Match(line);
        return match.Success ? match.Groups[1].Value : null;
    }

    static readonly Regex SessionIdPattern = new("\"(?:sessionId|session_id)\"\\s*:\\s*\"([A-Za-z0-9][A-Za-z0-9_-]{0,127})\"");

    public static string? SafeSessionId(string? raw) =>
        raw is { Length: > 0 } && SafeId.IsMatch(raw) ? raw : null;

    static readonly Regex SafeId = new("^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$");

    public static List<string> Models(string output) =>
        [.. output.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries).Select(line =>
        {
            var trimmed = line.Trim();
            if (trimmed.Length == 0 || trimmed[0] is not ('*' or '-' or '•')) return null;
            var rest = trimmed[1..].Trim();
            var paren = rest.IndexOf('(');
            if (paren > 0) rest = rest[..paren].Trim();
            return rest.Length == 0 ? null : rest;
        }).OfType<string>()];

    public static async Task DeleteSession(LLMClient client, ToolCommand tool, string? id)
    {
        if (SafeSessionId(id) is not { } safe) return;
        try
        {
            // 整理被取消時仍要刪掉這次的工作階段，所以不用那個取消權杖
            await client.Runner.Run(tool, ["sessions", "delete", safe], null, Path.GetTempPath(), TimeSpan.FromSeconds(20), CancellationToken.None);
        }
        catch (Exception e) when (e is IOException or TimeoutException or OperationCanceledException or System.ComponentModel.Win32Exception or InvalidOperationException)
        {
        }
    }

    static bool ToolsAdvertised(JsonObject o)
    {
        if (o["tools"] is JsonArray tools && tools.Count > 0) return true;
        if (o["tool_call"] is not null || o["tool_calls"] is not null) return true;
        var stop = (Str(o["stopReason"]) ?? "").ToLowerInvariant();
        return stop == "tool_use" || stop.Contains("permission") || stop.Contains("approval");
    }

    static bool ApprovalWaiting(string text)
    {
        var t = text.ToLowerInvariant();
        return t.Contains("other tools stay available") || t.Contains("approval required") || t.Contains("waiting for approval")
            || t.Contains("do you trust") || t.Contains("tool permission requested");
    }

    static bool StopIsFailure(string stop)
    {
        var s = stop.ToLowerInvariant();
        return s is "cancelled" or "canceled" or "refusal" or "hook_stopped";
    }

    static string? NonEmpty(string? text) => string.IsNullOrEmpty(text) ? null : text;

    static string? Str(JsonNode? node) => node is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
}
