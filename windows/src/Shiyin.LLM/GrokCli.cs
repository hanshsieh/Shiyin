using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Shiyin.Localization;
using Shiyin.Notes;

namespace Shiyin.LLM;

/// <summary>
/// Grok Build CLI（grok）。用這台電腦已登入的 grok，不走 xAI API。
/// 每次在空的暫存資料夾執行，關掉記憶、子代理、網頁搜尋和內建工具；每個程序跑完只刪自己的工作階段。
/// 先把 schema 放在 --json-schema（參數是 JSON 本身，不是檔案路徑）。模型拒絕這個參數時，才把 schema 放進這一次的提示詞再跑一次，不記住。
/// </summary>
public sealed class GrokCli(LLMClient client, string model) : ILLMBackend
{
    public const int MaxImages = 20;

    public Task<string> GenerateJson(string system, string prompt, OutputFormat format, CancellationToken cancel) =>
        GenerateJson(system, prompt, format, cancel, null);

    public async Task<string> GenerateJson(string system, string prompt, OutputFormat format, CancellationToken cancel, IReadOnlyList<byte[]>? images)
    {
        var tool = client.Tools.Find("grok") ?? throw LLMException.NotInstalled("grok");
        var dir = TempDirectory.Create();
        try
        {
            var workspace = Path.Combine(dir, "workspace");
            Directory.CreateDirectory(workspace);
            var systemFile = Path.Combine(dir, "system.txt");
            await File.WriteAllTextAsync(systemFile, system, cancel);
            // 畫面被拒只再送一次純文字，並沿用這一次已經決定的 schema 方式。下一次整理仍先試 --json-schema
            var attached = images is { Count: > 0 };
            try
            {
                return await Run(tool, dir, workspace, systemFile, prompt, format, schemaFlag: true, images, cancel);
            }
            catch (JsonSchemaRejectedException)
            {
                try
                {
                    return await Run(tool, dir, workspace, systemFile, prompt, format, schemaFlag: false, images, cancel);
                }
                catch (LLMException error) when (attached && LLMClient.RejectsImages(error))
                {
                    return await Run(tool, dir, workspace, systemFile, prompt, format, schemaFlag: false, images: null, cancel);
                }
            }
            catch (LLMException error) when (attached && LLMClient.RejectsImages(error))
            {
                try
                {
                    return await Run(tool, dir, workspace, systemFile, prompt, format, schemaFlag: true, images: null, cancel);
                }
                catch (JsonSchemaRejectedException)
                {
                    return await Run(tool, dir, workspace, systemFile, prompt, format, schemaFlag: false, images: null, cancel);
                }
            }
        }
        finally
        {
            TempDirectory.Delete(dir);
        }
    }

    /// <summary>跑一次 grok。schemaFlag 時傳 --json-schema，stdin 只有原來的提示詞；否則 schema 寫在 stdin 後面。畫面放在工作目錄外面。結束前刪掉這次的工作階段。</summary>
    async Task<string> Run(ToolCommand tool, string dir, string workspace, string systemFile, string prompt, OutputFormat format, bool schemaFlag,
                           IReadOnlyList<byte[]>? images, CancellationToken cancel)
    {
        string? session = null;
        try
        {
            var args = Arguments(workspace, systemFile, model);
            if (schemaFlag)
            {
                args.Add("--json-schema");
                args.Add(format.Schema);
            }
            foreach (var (image, index) in (images ?? []).Take(MaxImages).Select((image, index) => (image, index)))
            {
                var file = Path.Combine(dir, $"screen-{index + 1}.jpg");
                await File.WriteAllBytesAsync(file, image, cancel);
                args.Add("--image");
                args.Add(file);
            }
            args.AddRange(["-p", "-"]);
            var stdin = schemaFlag ? prompt : prompt + "\n\n" + OpenAICompatibleApi.SchemaInstruction + format.Schema;
            var result = await client.Runner.Run(tool, args, stdin, workspace, LLMClient.Timeout, cancel,
                line => session ??= SessionIdIn(line));
            var parsed = Parse(result.Stdout);
            session ??= parsed.SessionId;
            if (cancel.IsCancellationRequested) throw new OperationCanceledException(cancel);
            var detail = string.Join("\n", new[] { parsed.Error ?? "", result.StderrTail(500) }.Where(t => t.Length > 0));
            if (parsed.ToolsOn || ApprovalWaiting(detail))
                throw LLMException.Failed(L.T("grok 的工具沒有關掉，或正在等核准，這次整理已停止。"), FailureCause.CliError);
            if (LLMException.IsLoginProblem(detail)) throw LLMException.NotLoggedIn("grok");
            if (LLMException.IsLimitProblem(detail)) throw LLMException.CliLimited(LLMProvider.Grok, detail);
            if (parsed.NotJson)
                throw LLMException.BadOutput(L.T("回應不是 JSON。") + LLMProvider.Grok.BadOutputHint());
            if (parsed.Output is { } output) return output;
            // 拒絕 --json-schema 的字可能在 stderr，也可能是沒有信封的 stdout。只在這一次退回，取消、登入、額度、工具都不退
            var scanned = string.Join("\n", new[] { detail, result.Stdout }.Where(t => t.Length > 0));
            if (schemaFlag && RejectsJsonSchema(scanned)) throw new JsonSchemaRejectedException();
            if (detail.Length == 0) throw LLMException.Failed(L.F("grok 沒有回傳結果（結束代碼 %d）", result.ExitCode), FailureCauses.Cli(result));
            throw LLMException.Failed(detail.Length > 500 ? detail[..500] : detail, parsed.Error is null ? FailureCauses.Cli(result) : FailureCause.CliError);
        }
        finally
        {
            await DeleteSession(client, tool, session);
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

    /// <summary>每次整理的參數。模型沒填就不傳 --model。--json-schema 由 <see cref="Run"/> 在第一次加上</summary>
    public static List<string> Arguments(string cwd, string systemFile, string model)
    {
        var args = new List<string> { "--cwd", cwd, "--output-format", "json", "--no-memory", "--no-subagents", "--disable-web-search",
            "--max-turns", "1", "--tools", "", "--system-prompt-file", systemFile };
        if (model.Length > 0) args.AddRange(["--model", model]);
        return args;
    }

    public sealed record Parsed(string? Output = null, string? Error = null, string? SessionId = null, bool ToolsOn = false, bool NotJson = false);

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
            // 有回覆但不是 JSON 物件：不要把散文交回去，呼叫端直接說明可以換一個模型
            return new Parsed(SessionId: session, NotJson: true);
        }
        return new Parsed(SessionId: session);
    }

    /// <summary>失敗文字提到拒絕 --json-schema（cursor.com 登入的模型不吃這個參數）才退回提示詞</summary>
    static bool RejectsJsonSchema(string text)
    {
        var t = text.ToLowerInvariant();
        return t.Contains("json-schema") || t.Contains("outputschema") || t.Contains("cursor-managed inference");
    }

    /// <summary>這一次的 --json-schema 被拒絕。外層再跑一次、把 schema 放進提示詞，不記住到下一次整理</summary>
    sealed class JsonSchemaRejectedException : Exception;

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
