using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Shiyin.Localization;
using Shiyin.Notes;

namespace Shiyin.LLM;

/// <summary>
/// Grok Build CLI（grok）。用這台電腦已登入的 grok，不走 xAI API。
/// 每次在空的暫存資料夾執行，關掉記憶、子代理、網頁搜尋和內建工具；跑完刪掉這次的工作階段。
/// 先傳 --json-schema；這個登入拒絕時才把 schema 放進提示詞，不記住拒絕。
/// </summary>
public sealed class GrokCli(LLMClient client, string model) : ILLMBackend
{
    /// <summary><c>grok models</c> 子命令的逾時。</summary>
    public static readonly TimeSpan ListModelsTimeout = TimeSpan.FromSeconds(10);
    /// <summary><see cref="DeleteSession"/> 等待 <c>grok sessions delete</c> 結束的逾時。</summary>
    public static readonly TimeSpan DeleteSessionTimeout = TimeSpan.FromSeconds(10);

    /// <summary>
    /// 在隔離的暫存 workspace 執行 <c>grok -p</c>，回傳解析後的 JSON 物件字串。
    /// 會將 <paramref name="system"/> 寫入暫存檔並以 <c>--system-prompt-file</c> 傳入。
    /// 第一次執行一律嘗試 <c>--json-schema</c>；若登入方式拒絕該旗標，再以提示詞內嵌 schema 重試一次。
    /// Windows 暫時不送畫面。
    /// </summary>
    /// <param name="system">系統提示詞全文。</param>
    /// <param name="prompt">使用者提示詞；schema 退回時會在其後接上 schema 說明與 <paramref name="format"/> 的 schema。</param>
    /// <param name="format">輸出格式，內含 JSON schema 字串。</param>
    /// <param name="cancel">取消這次整理。</param>
    /// <returns>從 grok JSON 信封中擷取、且通過 JSON 物件驗證的結果。</returns>
    /// <exception cref="LLMException">未安裝、未登入、額度、輸出非 JSON 等。</exception>
    /// <exception cref="OperationCanceledException">取消時。</exception>
    public async Task<string> GenerateJson(string system, string prompt, OutputFormat format, CancellationToken cancel)
    {
        var tool = client.Tools.Find("grok") ?? throw LLMException.NotInstalled("grok");
        var dir = TempDirectory.Create();
        try
        {
            var workspace = Path.Combine(dir, "workspace");
            Directory.CreateDirectory(workspace);
            var systemFile = Path.Combine(dir, "system.txt");
            await File.WriteAllTextAsync(systemFile, system, cancel);

            try
            {
                return await Run(tool, workspace, systemFile, prompt, format, schemaFlag: true, cancel);
            }
            catch (Exception e) when (e is not OperationCanceledException && SchemaRejected(e))
            {
                // 旗標被拒才退回一次。不記下來，下一筆整理再試旗標
                ApiRequest.LogInfo?.Invoke("grok rejected --json-schema, retrying with the schema in the prompt");
                return await Run(tool, workspace, systemFile, prompt, format, schemaFlag: false, cancel);
            }
        }
        finally
        {
            TempDirectory.Delete(dir);
        }
    }

    /// <summary>
    /// 啟動並等待單次 <c>grok -p</c>，解析 stdout，並在結束後嘗試刪除 grok 工作階段。
    /// 程式結束後從完整 JSON envelope 擷取 session id，供 <see cref="DeleteSession"/> 使用。刪除失敗或找不到 id 不影響已決定的成功或錯誤結果。
    /// 取消時仍交回已讀到的 stdout，結束後再從完整 JSON 信封取 session id（同 Mac）。
    /// </summary>
    /// <param name="tool">要執行的 <c>grok</c>。</param>
    /// <param name="workspace"><c>--cwd</c> 與子行程工作目錄。</param>
    /// <param name="systemFile"><c>--system-prompt-file</c> 指向的系統提示詞檔案。</param>
    /// <param name="prompt">經 stdin 送出的使用者提示詞本體。</param>
    /// <param name="format">輸出格式；<paramref name="schemaFlag"/> 為 true 時以其 schema 組 <see cref="Arguments"/>。</param>
    /// <param name="schemaFlag">為 true 時傳 <c>--json-schema</c>，stdin 僅含 <paramref name="prompt"/>；為 false 時改在 stdin 附加 schema 說明與 schema。</param>
    /// <param name="cancel">取消這次執行。</param>
    /// <returns><see cref="Parse"/> 從成功回覆中擷取的 JSON 物件字串。</returns>
    /// <exception cref="LLMException">登入或額度問題、非 JSON 輸出、CLI 失敗訊息。</exception>
    /// <exception cref="OperationCanceledException">取消時。</exception>
    async Task<string> Run(ToolCommand tool, string workspace, string systemFile, string prompt, OutputFormat format, bool schemaFlag, CancellationToken cancel)
    {
        string? session = null;
        try
        {
            var args = Arguments(workspace, systemFile, model, schemaFlag ? format.Schema : null);
            args.AddRange(["-p", "-"]);
            var input = schemaFlag ? prompt : prompt + "\n\n" + OpenAICompatibleApi.SchemaInstruction + format.Schema;
            // 取消時仍交回已讀到的 stdout，結束後再從完整 JSON 信封取 session id（同 Mac）
            var result = await client.Runner.Run(tool, args, input, workspace, LLMClient.Timeout, cancel, throwOnCancel: false);
            var parsed = Parse(result.Stdout);
            session = parsed.SessionId;
            if (cancel.IsCancellationRequested) throw new OperationCanceledException(cancel);
            var detail = string.Join("\n", new[] { parsed.Error ?? "", result.StderrTail(500) }.Where(t => t.Length > 0));
            if (LLMException.IsLoginProblem(detail)) throw LLMException.NotLoggedIn("grok");
            if (LLMException.IsLimitProblem(detail)) throw LLMException.CliLimited(LLMProvider.Grok, detail);
            if (parsed.Output is { } output) return output;
            if (parsed.NotJson)
                throw LLMException.BadOutput(L.T("回應不是 JSON。"));
            if (detail.Length == 0) throw LLMException.Failed(L.F("grok 沒有回傳結果（結束代碼 %d）", result.ExitCode), FailureCauses.Cli(result));
            throw LLMException.Failed(detail.Length > 500 ? detail[..500] : detail, parsed.Error is null ? FailureCauses.Cli(result) : FailureCause.CliError);
        }
        finally
        {
            await DeleteSession(client, tool, session);
        }
    }

    /// <summary>
    /// 執行 <c>grok models</c> 並回傳本機可用的模型代號。
    /// 找不到執行檔、子行程失敗或逾時時回傳空陣列，不丟出錯誤。
    /// </summary>
    /// <param name="cancel">取消這次列出模型。</param>
    /// <returns><see cref="Models"/> 解析後的代號列表。</returns>
    public async Task<List<string>> ListModels(CancellationToken cancel)
    {
        if (client.Tools.Find("grok") is not { } tool) return [];
        try
        {
            var result = await client.Runner.Run(tool, ["models"], null, Path.GetTempPath(), ListModelsTimeout, cancel);
            return result.Succeeded ? Models(result.Stdout) : [];
        }
        catch (Exception e) when (e is IOException or TimeoutException or OperationCanceledException or System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            return [];
        }
    }

    /// <summary>
    /// 組出單次整理用的 <c>grok</c> 命令列參數（不含 <c>-p</c> 與提示詞來源）。
    /// 固定關閉記憶、子代理、網頁搜尋與工具，限制單輪對話，並要求 JSON 輸出格式。
    /// </summary>
    /// <param name="cwd">傳入 <c>--cwd</c> 的工作目錄路徑。</param>
    /// <param name="systemFile">傳入 <c>--system-prompt-file</c> 的檔案路徑。</param>
    /// <param name="model">傳入 <c>--model</c> 的模型代號；空字串則省略，由 grok 使用預設模型。</param>
    /// <param name="schema">非 null 時附加 <c>--json-schema</c> 與其值；null 時不傳該旗標。</param>
    /// <returns>依序排列的參數字串，可直接傳給 <see cref="ProcessRunner"/>。</returns>
    public static List<string> Arguments(string cwd, string systemFile, string model, string? schema = null)
    {
        var args = new List<string> { "--cwd", cwd, "--output-format", "json", "--no-memory", "--no-subagents", "--disable-web-search",
            "--max-turns", "1", "--tools", "", "--system-prompt-file", systemFile };
        if (schema is not null) args.AddRange(["--json-schema", schema]);
        if (model.Length > 0) args.AddRange(["--model", model]);
        return args;
    }

    /// <summary><see cref="Parse"/> 對 grok <c>--output-format json</c> 整段 stdout 的解讀結果。</summary>
    /// <param name="Output">從模型回覆文字中擷取並驗證為 JSON 物件的資料；成功路徑才有值。</param>
    /// <param name="Error">CLI 或信封層的錯誤說明（stop 失敗、<c>is_error</c> 等）。</param>
    /// <param name="SessionId">信封裡的工作階段 id，供事後刪除。</param>
    /// <param name="NotJson">有回覆文字，但無法擷取出 JSON 物件（不把原文當成有效輸出交回上層）。</param>
    public sealed record Parsed(string? Output = null, string? Error = null, string? SessionId = null, bool NotJson = false);

    /// <summary>
    /// 解析 grok 的 JSON 輸出信封，並從回覆文字中擷取整理用的 JSON 物件。
    /// 工作階段 id 讀取 <c>sessionId</c> 或 <c>session_id</c>；內容文字優先 <c>text</c>，否則 <c>result</c>。
    /// 失敗信封讀 <c>is_error</c>、<c>subtype</c>、<c>type</c> 為 <c>error</c>，以及 <c>stopReason</c> / <c>stop_reason</c>。
    /// 失敗時錯誤說明依序 <c>message</c>、<c>error</c>、<c>stopReason</c>。
    /// 若信封是錯誤或失敗的 stop 原因，優先回傳 error 而非 output。
    /// </summary>
    /// <param name="stdout">子行程 stdout 的完整文字（可含 JSON 外的雜訊，會先經 <see cref="OpenAICompatibleApi.ExtractJson"/>）。</param>
    /// <returns>各欄位依信封與回覆內容填入的 <see cref="Parsed"/>；無法解析為物件時多數欄位為空。</returns>
    public static Parsed Parse(string stdout)
    {
        Envelope? envelope;
        try { envelope = JsonSerializer.Deserialize<Envelope>(OpenAICompatibleApi.ExtractJson(stdout)); }
        catch (JsonException) { return new Parsed(); }
        if (envelope is null) return new Parsed();
        var session = envelope.Session;
        if (envelope.Failed)
            return new Parsed(Error: envelope.Message ?? envelope.Error ?? envelope.StopReason, SessionId: session);
        if (envelope.Result is { } body)
        {
            var extracted = OpenAICompatibleApi.ExtractJson(body);
            try
            {
                if (JsonNode.Parse(extracted) is JsonObject) return new Parsed(extracted, SessionId: session);
            }
            catch (JsonException) { }
            // 有回覆但沒有 JSON 物件：不要把模型的原文交回去
            return new Parsed(SessionId: session, NotJson: true);
        }
        return new Parsed(SessionId: session);
    }

    /// <summary>
    /// 從 <c>grok models</c> 命令的文字輸出解析模型代號清單。
    /// 辨識以 <c>*</c>、<c>-</c> 或 <c>•</c> 開頭的項目；若同一行在 <c>(</c> 前有子字串，則捨棄括號後綴（例如 <c>(default)</c>）。
    /// 例如 stdout 含 <c>* auto-smart (default)</c> 與 <c>- composer-2.5</c> 時，回傳 <c>auto-smart</c>、<c>composer-2.5</c>。
    /// </summary>
    /// <param name="output"><c>grok models</c> 的 stdout 全文。</param>
    /// <returns>依出現順序的模型代號；無法辨識的行會略過。</returns>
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

    /// <summary>
    /// 以 <c>grok sessions delete</c> 刪除單一工作階段（最佳努力，不丟出錯誤）。
    /// 在 <see cref="DeleteSessionTimeout"/> 後結束等待，避免刪除卡住整理流程。
    /// 即使外層整理已取消仍會刪除，以免殘留 grok 側對話紀錄。
    /// </summary>
    /// <param name="client">用來跑 <c>grok</c> 子行程的用戶端。</param>
    /// <param name="tool">要執行的 <c>grok</c>。</param>
    /// <param name="id">要刪除的 session id；沒有或是空字串時直接返回。</param>
    public static async Task DeleteSession(LLMClient client, ToolCommand tool, string? id)
    {
        if (string.IsNullOrEmpty(id)) return;
        try
        {
            // 整理被取消時仍要刪掉這次的工作階段，所以不用那個取消權杖
            await client.Runner.Run(tool, ["sessions", "delete", id], null, Path.GetTempPath(), DeleteSessionTimeout, CancellationToken.None);
        }
        catch (Exception e) when (e is IOException or TimeoutException or OperationCanceledException or System.ComponentModel.Win32Exception or InvalidOperationException)
        {
        }
    }

    /// <summary>
    /// 判斷錯誤是否表示目前登入方式不支援 <c>--json-schema</c>（應改走提示詞內嵌 schema）。
    /// 僅檢視 <see cref="LLMException"/> 且種類為 Failed 的訊息文字；取消、未登入、額度已在 <see cref="Run"/> 中另行處理。
    /// 訊息來自 <see cref="Parse"/> 讀到的 message / error / stopReason，沒有信封時才用 stderr。
    /// </summary>
    /// <param name="error">第一次帶 schema 旗標執行時捕獲的錯誤。</param>
    /// <returns>訊息提及 json-schema、output schema 或 Cursor 託管推論等時為 true。</returns>
    static bool SchemaRejected(Exception error)
    {
        if (error is not LLMException e || e.Kind != LLMErrorKind.Failed) return false;
        return e.Message.Contains("json-schema", StringComparison.OrdinalIgnoreCase)
            || e.Message.Contains("outputschema", StringComparison.OrdinalIgnoreCase)
            || e.Message.Contains("cursor-managed inference", StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>將可選字串正規化成「有內容」或 null。</summary>
    /// <param name="text">待檢查的字串。</param>
    /// <returns>非 null 且非空時回傳原字串；否則 null。</returns>
    static string? NonEmpty(string? text) => string.IsNullOrEmpty(text) ? null : text;

    /// <summary>grok --output-format json 的信封。sessionId / session_id、text / result 是同一值的兩種鍵。</summary>
    sealed class Envelope
    {
        [JsonPropertyName("text")] public string? TextJson { get; set; }
        [JsonPropertyName("result")] public string? ResultJson { get; set; }
        [JsonPropertyName("sessionId")] public string? SessionIdCamel { get; set; }
        [JsonPropertyName("session_id")] public string? SessionIdSnake { get; set; }
        [JsonPropertyName("stopReason")] public string? StopReasonCamel { get; set; }
        [JsonPropertyName("stop_reason")] public string? StopReasonSnake { get; set; }
        [JsonPropertyName("is_error")] public bool IsError { get; set; }
        [JsonPropertyName("subtype")] public string? Subtype { get; set; }
        [JsonPropertyName("type")] public string? Type { get; set; }
        [JsonPropertyName("message")] public string? Message { get => _message; set => _message = NonEmpty(value); }
        [JsonPropertyName("error")] public string? Error { get => _error; set => _error = NonEmpty(value); }
        string? _message;
        string? _error;

        /// <summary>工作階段 id：優先 <c>sessionId</c>，否則 <c>session_id</c>。</summary>
        public string? Session => NonEmpty(SessionIdCamel) ?? NonEmpty(SessionIdSnake);
        /// <summary>回覆文字：優先 <c>text</c>，否則 <c>result</c>。</summary>
        public string? Result => NonEmpty(TextJson) ?? NonEmpty(ResultJson);
        /// <summary>停止原因：優先 <c>stopReason</c>，否則 <c>stop_reason</c>。</summary>
        public string? StopReason => NonEmpty(StopReasonCamel) ?? NonEmpty(StopReasonSnake);
        /// <summary>信封是錯誤，或 stop 原因是 cancelled、canceled、refusal、hook_stopped。</summary>
        public bool Failed
        {
            get
            {
                if (IsError || Subtype == "error" || Type == "error") return true;
                var s = (StopReason ?? "").ToLowerInvariant();
                return s is "cancelled" or "canceled" or "refusal" or "hook_stopped";
            }
        }
    }
}
