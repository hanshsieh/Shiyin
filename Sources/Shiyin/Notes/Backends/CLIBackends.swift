import Foundation
import os

// claude / codex CLI（沿用第二版，design §8.4）。
// 工作目錄是一個空的暫存資料夾：不會讀到任何專案的 CLAUDE.md，用完就刪

struct ClaudeCLI: LLMBackend {
    let model: String

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        try await runWaitingAware(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: nil)
    }

    func streamJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                    onStart: (Subprocess) -> Void, onPartial: @escaping @Sendable (String) -> Void) async throws -> Data {
        try await runWaitingAware(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial)
    }

    /// 這種整理工具怎麼加快（design §136.2）：使用者在等（LLMUse.userWaiting）時用 Claude Code 自己那層的 --effort low，
    /// 跟模型無關（模型照設定，值怎麼對應到模型由 Claude Code 決定；不支援的值它只會警告、照預設）。使用者自己的設定可能是最高的思考強度
    ///（2026-12-15 使用者的 Opus xhigh 一題 4 分鐘還沒出字）。錯誤提到 effort（舊版不認得這個參數）時拿掉再試一次
    nonisolated static let waitingEffort = "low"

    private func runWaitingAware(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                                 onStart: (Subprocess) -> Void, onPartial: (@Sendable (String) -> Void)?) async throws -> Data {
        guard LLMUse.current?.userWaiting == true else {
            return try await run(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial)
        }
        do {
            return try await run(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial,
                                 effort: Self.waitingEffort)
        } catch let error as LLMError where Self.mentionsEffort(error) {
            log.info("claude rejected --effort, retrying without it")
            return try await run(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial)
        }
    }

    /// 舊版不認得這個參數（「error: unknown option '--effort'」這類）：拿掉再試一次的判斷，跟值、模型無關。
    /// 只看到 effort 不算：值不支援時的警告（「Unknown --effort value … using the default effort」）也會出現在錯誤的尾巴，
    /// 別的原因失敗時不能因為它把整題再跑一次
    nonisolated static func mentionsEffort(_ error: LLMError) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("effort") && (message.contains("unknown option") || message.contains("unrecognized"))
    }

    private func run(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                     onStart: (Subprocess) -> Void, onPartial: (@Sendable (String) -> Void)?, effort: String? = nil) async throws -> Data {
        guard let exe = Paths.findTool("claude") else { throw LLMError.notInstalled("claude") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 不能加 --bare：--bare 不讀 OAuth 登入資訊。有畫面的圖片時（design §83.5）改用 stream-json：
        // stdin 一行使用者訊息（提示詞、每張的說明和圖片），最後一行一樣是 result（structured_output）。
        // 邊產生邊顯示（design §136.2）：輸出用 stream-json 加 --include-partial-messages，一半的 JSON 在 input_json_delta 裡
        let streamInput = !images.isEmpty
        let args = Self.arguments(system: system, schema: format.schema, model: model, streamInput: streamInput,
                                  partial: onPartial != nil, effort: effort)
        let process = Subprocess(exe, args, directory: dir)
        onStart(process)
        let input = streamInput ? try Self.streamMessage(prompt, images: images) : Data(prompt.utf8)
        let partial = OSAllocatedUnfairLock(initialState: "")
        let result = try await process.run(input: input, timeout: LLMClient.timeout, onLine: onPartial.map { onPartial in
            { line in
                guard let delta = Self.partialDelta(line) else { return }
                let text = partial.withLock { text -> String in
                    if case .text(let more) = delta { text += more } else { text = "" }
                    return text
                }
                if !text.isEmpty { onPartial(text) }
            }
        })
        let text = String(decoding: result.stdout, as: UTF8.self)
        guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            let detail = result.stderrTail(500)
            if LLMError.isLoginProblem(detail + text) { throw LLMError.notLoggedIn("claude") }
            if LLMError.isLimitProblem(detail + text) { throw LLMError.cliLimited(.claude, output: detail + "\n" + text) }
            throw LLMError.failed(detail.isEmpty ? String(localized: "claude 沒有回傳結果（結束代碼 \(result.status)）") : detail,
                                  cause: .cli(result))
        }
        if (object["is_error"] as? Bool) == true || object["structured_output"] == nil {
            let message = (object["result"] as? String) ?? result.stderrTail(500)
            if LLMError.isLoginProblem(message) { throw LLMError.notLoggedIn("claude") }
            if LLMError.isLimitProblem(message) { throw LLMError.cliLimited(.claude, output: message) }
            throw LLMError.failed(String(message.prefix(500)), cause: .cliError)
        }
        return try JSONSerialization.data(withJSONObject: object["structured_output"]!)
    }

    /// claude -p 的參數：有圖片時輸入用 stream-json；邊產生邊顯示（partial）或有圖片時輸出用 stream-json；effort 是使用者在等時加的
    nonisolated static func arguments(system: String, schema: String, model: String, streamInput: Bool, partial: Bool, effort: String?) -> [String] {
        var args = ["-p"] + (streamInput ? ["--input-format", "stream-json"] : [])
            + (streamInput || partial ? ["--output-format", "stream-json", "--verbose"] : ["--output-format", "json"])
            + (partial ? ["--include-partial-messages"] : [])
            + ["--tools", "", "--no-session-persistence", "--strict-mcp-config", "--system-prompt", system, "--json-schema", schema]
        if !model.isEmpty { args += ["--model", model] }
        if let effort { args += ["--effort", effort] }
        return args
    }

    enum PartialDelta: Equatable {
        /// 結構化輸出（模型呼叫 StructuredOutput 工具）重新開始：重試時會再開一個
        case reset
        case text(String)
    }

    /// stream-json 的一行（--include-partial-messages，design §136.2）：工具輸入的一小段 JSON；其他的行是 nil
    nonisolated static func partialDelta(_ line: String) -> PartialDelta? {
        guard line.contains("\"stream_event\""),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              object["type"] as? String == "stream_event", let event = object["event"] as? [String: Any] else { return nil }
        switch event["type"] as? String {
        case "content_block_start":
            return (event["content_block"] as? [String: Any])?["type"] as? String == "tool_use" ? .reset : nil
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "input_json_delta",
                  let text = delta["partial_json"] as? String, !text.isEmpty else { return nil }
            return .text(text)
        default:
            return nil
        }
    }

    /// stream-json 的一行使用者訊息：提示詞，再來每張畫面的說明和圖片
    static func streamMessage(_ prompt: String, images: [LLMImage]) throws -> Data {
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        for image in images {
            content.append(["type": "text", "text": image.label])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.jpeg.base64EncodedString()]])
        }
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        return try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8)
    }

    func listModels() async -> [String] { [] }
}

struct CodexCLI: LLMBackend {
    let model: String

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let tool = Paths.locateTool("codex") else { throw LLMError.notInstalled("codex") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let schemaFile = dir.appendingPathComponent("schema.json")
        let output = dir.appendingPathComponent("out.json")
        try format.schema.write(to: schemaFile, atomically: true, encoding: .utf8)
        var args = ["exec", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "--color", "never",
                    "--output-schema", schemaFile.path, "-o", output.path]
        if !model.isEmpty { args += ["-m", model] }
        // 會議中的畫面（design §83.5）：圖片寫進暫存資料夾、每張一個 --image；提示詞最後列出第幾張是哪個時間
        var attached = ""
        for (index, image) in images.enumerated() {
            let file = dir.appendingPathComponent("screen-\(index + 1).jpg")
            try image.jpeg.write(to: file)
            args += ["--image", file.path]
            attached += "\n[\(index + 1)] \(image.label)"
        }
        args.append("-")
        let process = Subprocess(tool.url, args, environment: tool.environment, directory: dir)
        onStart(process)
        // Codex 沒有獨立的系統提示詞參數，放在使用者提示詞前面
        let result = try await process.run(input: Data((system + "\n\n" + prompt + (attached.isEmpty ? "" : "\n" + attached)).utf8),
                                           timeout: LLMClient.timeout)
        guard result.succeeded, let data = try? Data(contentsOf: output), !data.isEmpty else {
            let detail = result.stderrTail(500)
            if LLMError.isLoginProblem(detail) { throw LLMError.notLoggedIn("codex") }
            if LLMError.isLimitProblem(detail) { throw LLMError.cliLimited(.codex, output: detail) }
            // codex 把提示詞（含逐字稿）照抄在 stderr 前面：有「ERROR:」開頭的行就只給這些（GitHub #60）
            let errors = Self.errorLines(result.stderrTail(8000))
            if let unsupported = Self.unsupportedModel(errors ?? detail) {
                throw LLMError.notConfigured(Self.unsupportedModelAdvice(unsupported, chosen: !model.isEmpty))
            }
            let message = errors ?? (detail.isEmpty ? String(localized: "codex 沒有回傳結果（結束代碼 \(result.status)）") : detail)
            // 桌面版附的 codex 出錯：建議另外裝 CLI（R55.4）
            if let app = tool.desktopApp {
                throw LLMError.failed(message + "\n" + String(localized: "這是 \(app) 附的 codex，也可以另外安裝 Codex CLI（npm install -g @openai/codex）再試。"),
                                      cause: .cli(result))
            }
            throw LLMError.failed(message, cause: .cli(result))
        }
        return data
    }

    /// stderr 裡「ERROR:」開頭的行（一樣的只留一行，同 Windows）；沒有就是 nil
    nonisolated static func errorLines(_ stderr: String) -> String? {
        var seen = Set<String>()
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("ERROR:") && seen.insert($0).inserted }
        return lines.isEmpty ? nil : String(lines.joined(separator: "\n").prefix(500))
    }

    /// ChatGPT 帳號登入的 Codex 不能用的模型：「The 'gpt-6.3-astra' model is not supported when using Codex with a ChatGPT account.」（GitHub #60）
    nonisolated static func unsupportedModel(_ text: String) -> String? {
        text.firstMatch(of: #/The '([^'\n]{1,80})' model is not supported when using Codex with a ChatGPT account/#).map { String($0.1) }
    }

    /// 說怎麼辦：沒填模型時用的是 Codex 自己的預設（設定檔裡的 model），要填一個帳號能用的
    nonisolated static func unsupportedModelAdvice(_ model: String, chosen: Bool) -> String {
        chosen
            ? String(localized: "模型 \(model) 不能用 ChatGPT 帳號登入的 Codex 使用。請到設定 → 整理工具換一個模型（在終端機執行 codex、輸入「/model」可以看到能用的），或留空用預設。")
            : String(localized: "Codex 預設的模型 \(model) 不能用 ChatGPT 帳號登入使用。請到設定 → 整理工具的「模型」填一個帳號能用的模型（在終端機執行 codex、輸入「/model」可以看到）。")
    }

    func listModels() async -> [String] { [] }
}

/// Antigravity CLI（agy，R121、design §95）。agy 是會自己讀寫檔案、執行指令的代理：每次用 --settings 帶只在這次有效的設定，
/// 把讀寫檔案、指令、連網、MCP 都擋掉（D204），使用者自己的設定檔不動；工作目錄是空的暫存資料夾，用完就刪
struct AntigravityCLI: LLMBackend {
    let model: String

    /// 登入：直接開 agy（沒有登入的子指令；第一次開會問配色、信任資料夾，接著在瀏覽器登入）
    static let loginArguments = ""
    static var loginIntro: String {
        String(localized: "拾音：正在打開 Antigravity CLI。照畫面在瀏覽器登入，完成後輸入 /quit 離開，再回到拾音按「重試」或「測試整理工具」。")
    }

    /// 只在這次有效的設定（--settings，不會存檔）：每個工具動作都要核准，拒絕規則擋掉所有會碰到檔案、指令、網路、MCP 的動作；
    /// 背景模式沒有人核准，等於全部不能用（design §95.2）
    static let sessionSettings = #"{"toolPermission":"strict","agentMode":"","permissions":{"deny":["read_file(*)","write_file(*)","command(*)","unsandboxed(*)","read_url(*)","execute_url(*)","download_url(*)","mcp(*)"]}}"#

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let exe = Paths.findTool("agy") else { throw LLMError.notInstalled("agy") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 設定、schema 放在工作目錄外面；工作目錄是空的
        let workspace = dir.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let schemaFile = dir.appendingPathComponent("schema.json"), settingsFile = dir.appendingPathComponent("settings.json")
        try format.schema.write(to: schemaFile, atomically: true, encoding: .utf8)
        try Self.sessionSettings.write(to: settingsFile, atomically: true, encoding: .utf8)
        // 提示詞從 stdin 送（stream-json 一行一則），不放在命令列參數（R121.4）
        var args = ["--input-format", "stream-json", "--output-format", "stream-json", "--json-schema", schemaFile.path,
                    "--settings", settingsFile.path, "--disable-slash-commands"]
        if !model.isEmpty { args += ["--model", model] }
        let process = Subprocess(exe, args, environment: Paths.subprocessEnvironment(), directory: workspace)
        onStart(process)
        // 第一行就帶 conversation_id：先記下來，逾時、取消、沒有 result 那一行時也刪得到這次的對話（§95.4）
        let conversation = OSAllocatedUnfairLock<String?>(initialState: nil)
        defer { if let id = conversation.withLock({ $0 }) { Self.removeConversation(id) } }
        let result = try await process.run(input: try Self.message(system: system, prompt: prompt, schema: format.schema),
                                           timeout: LLMClient.timeout,
                                           onLine: { line in
                                               guard let id = Self.conversationID(in: line) else { return }
                                               conversation.withLock { if $0 == nil { $0 = id } }
                                           })
        let parsed = Self.parse(result.stdout)
        if let id = parsed.conversationID { conversation.withLock { if $0 == nil { $0 = id } } }
        if let output = parsed.output { return output }
        let detail = [parsed.error ?? "", result.stderrTail(500)].filter { !$0.isEmpty }.joined(separator: "\n")
        if LLMError.isLoginProblem(detail) { throw LLMError.notLoggedIn("agy") }
        if LLMError.isLimitProblem(detail) { throw LLMError.cliLimited(.antigravity, output: detail) }
        if detail.isEmpty {
            throw LLMError.failed(String(localized: "agy 沒有回傳結果（結束代碼 \(result.status)）"), cause: .cli(result))
        }
        throw LLMError.failed(String(detail.prefix(500)), cause: parsed.error == nil ? .cli(result) : .cliError)
    }

    /// stream-json 的一行使用者訊息。agy 沒有系統提示詞參數，放在前面；--json-schema 只在最後整理格式，
    /// 不在提示詞裡寫出 schema 時第一輪會自己發明格式（實測），所以照 OpenAI 相容 API 的退回做法把 schema 也寫進去（D24）
    static func message(system: String, prompt: String, schema: String) throws -> Data {
        let text = system + "\n\n" + prompt
            + "\n\nRespond with only a JSON object that matches this JSON schema, with no other text:\n" + schema  // l10n-skip
        let line: [String: Any] = ["event": "user", "message": ["content": text]]
        return try JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)
    }

    struct Parsed {
        var output: Data?
        var error: String?
        var conversationID: String?
    }

    /// 最後一行 result：status 是 SUCCESS 時取 structured_output（沒有就從 response 取 JSON）；其他狀態取 error
    static func parse(_ stdout: Data) -> Parsed {
        let lines = String(decoding: stdout, as: UTF8.self).split(separator: "\n")
        guard let object = lines.reversed().lazy.compactMap({ line -> [String: Any]? in
                  guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                        object["event"] as? String == "result" else { return nil }
                  return object["result"] as? [String: Any]
              }).first else { return Parsed() }
        var parsed = Parsed(conversationID: (object["conversation_id"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        if object["status"] as? String == "SUCCESS" {
            // 只收物件、陣列（同 Windows）：null、字串給 JSONSerialization.data 會丟 Objective-C 例外（try? 接不到，整個 app 會當掉）
            if let structured = object["structured_output"], structured is [String: Any] || structured is [Any],
               JSONSerialization.isValidJSONObject(structured),
               let data = try? JSONSerialization.data(withJSONObject: structured) {
                parsed.output = data
            } else if let response = object["response"] as? String {
                let json = OpenAICompatibleAPI.extractJSON(response)
                if (try? JSONSerialization.jsonObject(with: Data(json.utf8))) is [String: Any] { parsed.output = Data(json.utf8) }
            }
            if parsed.output == nil { parsed.error = String(localized: "agy 沒有回傳 JSON") }
        } else {
            parsed.error = (object["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (object["status"] as? String)
        }
        return parsed
    }

    /// stream-json 一行裡的 conversation_id（step_update、result 都有）
    nonisolated static func conversationID(in line: String) -> String? {
        guard line.contains("conversation_id"),
              let match = line.firstMatch(of: #/"conversation_id"\s*:\s*"([0-9A-Fa-f-]{36})"/#) else { return nil }
        return String(match.1)
    }

    /// agy 沒有不留紀錄的參數，每次都會把整段對話存進 ~/.gemini/antigravity-cli（D204）：只刪這次的對話檔和 brain 資料夾。
    /// id 一定要是 UUID 才刪；agy 改了存放方式時這裡什麼都不做
    static func removeConversation(_ id: String) {
        guard UUID(uuidString: id) != nil else { return }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("conversations/\(id).db"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("brain/\(id)", isDirectory: true))
    }

    /// agy models：一行一個「代號<Tab>名稱」，沒登入時結束代碼 1
    func listModels() async -> [String] {
        guard let exe = Paths.findTool("agy"),
              let result = try? await Subprocess(exe, ["models"], environment: Paths.subprocessEnvironment(),
                                                 directory: FileManager.default.temporaryDirectory).run(timeout: 30),
              result.succeeded else { return [] }
        return Self.models(String(decoding: result.stdout, as: UTF8.self))
    }

    static func models(_ output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            return parts.count == 2 ? String(parts[0]).trimmingCharacters(in: .whitespaces) : nil
        }
    }
}

/// 透過 Grok Build CLI（``grok``）產生符合 schema 的 JSON。
///
/// 使用本機已登入的 grok，不讀取登入檔、也不呼叫 xAI API。每次在空的暫存目錄建立獨立 workspace，
/// 並關閉記憶、子代理、網頁搜尋與內建工具；執行結束後刪除該次 grok 工作階段。
///
/// 以 Cursor 帳號登入時，CLI 可能拒絕 ``--json-schema``。此時會改為在提示詞末尾附上 ``schemaInstruction`` 與 schema 字串。
struct GrokCLI: LLMBackend {
    /// 傳給 ``grok`` 的模型代號；空字串時不傳 ``--model``，由 CLI 使用其預設模型。
    let model: String

    /// ``grok login`` 的子命令參數（透過瀏覽器完成登入）。
    static let loginArguments = "login"

    /// 無法使用 ``--json-schema`` 旗標時，加在使用者提示詞與 schema 本體之間的英文說明（與 OpenAI 相容 API 的退回策略相同）。
    static let schemaInstruction = "\n\nRespond with only a JSON object that matches this JSON schema, with no other text:\n"  // l10n-skip

    /// ``grok models`` 子命令的逾時秒數。
    private static let listModelsTimeout: TimeInterval = 10

    /// ``deleteSession`` 在強制結束子行程前等待的秒數。
    private static let deleteSessionTimeout: TimeInterval = 10

    /// 在隔離的暫存 workspace 執行 ``grok -p``，回傳解析後的 JSON 物件位元組。
    ///
    /// 會將 ``system`` 寫入暫存檔並以 ``--system-prompt-file`` 傳入；畫面截圖以 JPEG 存檔並以 ``--image`` 附加（最多 ``ScreenPrompt.maxImages`` 張）。
    /// 第一次執行一律嘗試 ``--json-schema``；若登入方式拒絕該旗標，再以提示詞內嵌 schema 重試一次。
    ///
    /// - Parameters:
    ///   - system: 系統提示詞全文。
    ///   - prompt: 使用者提示詞；schema 退回時會在其後接上 ``schemaInstruction`` 與 ``format.schema``。
    ///   - format: 輸出格式，內含 JSON schema 字串。
    ///   - images: 要一併送出的畫面；超過上限的項目會被忽略。
    ///   - onStart: 子行程啟動後立刻呼叫，用來註冊或取消整理工作。
    /// - Returns: 從 grok JSON 信封中擷取、且通過 JSON 物件驗證的結果。
    /// - Throws: ``LLMError``（未安裝、未登入、額度、工具未關閉、輸出非 JSON 等）；取消時為 ``CancellationError``。
    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let exe: URL = Paths.findTool("grok") else { throw LLMError.notInstalled("grok") }
        // 建立空的暫存資料夾，結束時刪掉
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 建立 workspace 資料夾
        let workspace = dir.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let systemFile = dir.appendingPathComponent("system.txt")
        // 寫入 system prompt 至 system.txt
        try system.write(to: systemFile, atomically: true, encoding: .utf8)
        // 圖片存入暫存資料夾，並組出 --image 參數
        var imageArgs: [String] = []
        for (index, image) in images.prefix(ScreenPrompt.maxImages).enumerated() {
            let file = dir.appendingPathComponent("screen-\(index + 1).jpg")
            try image.jpeg.write(to: file)
            imageArgs += ["--image", file.path]
        }

        do {
            return try await run(exe: exe, workspace: workspace, systemFile: systemFile, prompt: prompt,
                                 format: format, imageArgs: imageArgs, passSchema: true, onStart: onStart)
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            // `--json-schema` 被拒時，改為在提示詞內嵌 schema 重試一次
            if Self.schemaRejected(error) {
                log.info("grok rejected --json-schema, retrying with the schema in the prompt")
                return try await run(exe: exe, workspace: workspace, systemFile: systemFile, prompt: prompt,
                                     format: format, imageArgs: imageArgs, passSchema: false, onStart: onStart)
            }
            throw error
        }
    }

    /// 啟動並等待單次 ``grok -p``，解析 stdout，並在結束後嘗試刪除 grok 工作階段。
    ///
    /// 程式結束後從完整 JSON envelope 擷取 session id，供 ``deleteSession`` 使用。刪除失敗或找不到 id 不影響已決定的成功或錯誤結果。
    ///
    /// - Parameters:
    ///   - exe: ``grok`` 執行檔路徑。
    ///   - workspace: ``--cwd`` 與子行程工作目錄。
    ///   - systemFile: ``--system-prompt-file`` 指向的系統提示詞檔案。
    ///   - prompt: 經 stdin 送出的使用者提示詞本體。
    ///   - format: 輸出格式；``passSchema`` 為 true 時以其 ``schema`` 組 ``arguments``。
    ///   - imageArgs: 已展開的 ``--image`` 與路徑參數列；空陣列表示這次不附圖。
    ///   - passSchema: 為 true 時傳 ``--json-schema``，stdin 僅含 ``prompt``；為 false 時改在 stdin 附加 ``schemaInstruction`` 與 schema。
    ///   - onStart: 子行程建立後、等待輸出前呼叫。
    /// - Returns: ``parse`` 從成功回覆中擷取的 JSON 物件資料。
    /// - Throws: 登入或額度問題、非 JSON 輸出、CLI 失敗訊息，或 ``CancellationError``。
    private func run(exe: URL, workspace: URL, systemFile: URL, prompt: String, format: LLMClient.OutputFormat,
                     imageArgs: [String], passSchema: Bool,
                     onStart: (Subprocess) -> Void) async throws -> Data {
        var args = Self.arguments(cwd: workspace.path, systemFile: systemFile.path, model: model,
                                  schema: passSchema ? format.schema : nil)
        args += imageArgs
        // 單次提示（-p），內容從 stdin 讀（-）；逐字稿與 schema 由下方 process.run(input:) 送出，不放在命令列
        args += ["-p", "-"]
        let process = Subprocess(exe, args, environment: Paths.subprocessEnvironment(), directory: workspace)
        onStart(process)
        let input = passSchema ? prompt : prompt + Self.schemaInstruction + format.schema
        var output: Data?
        var thrown: Error?
        var sessionID: String?
        do {
            let result = try await process.run(input: Data(input.utf8), timeout: LLMClient.timeout)
            let parsed = Self.parse(result.stdout)
            sessionID = parsed.sessionID
            if Task.isCancelled { throw CancellationError() }
            let detail = [parsed.error ?? "", result.stderrTail(500)].filter { !$0.isEmpty }.joined(separator: "\n")
            if LLMError.isLoginProblem(detail) { throw LLMError.notLoggedIn("grok") }
            if LLMError.isLimitProblem(detail) { throw LLMError.cliLimited(.grok, output: detail) }
            if let data = parsed.output { output = data }
            else if parsed.notJSON {
                throw LLMError.badOutput(String(localized: "回應不是 JSON。"))
            } else if detail.isEmpty {
                throw LLMError.failed(String(localized: "grok 沒有回傳結果（結束代碼 \(result.status)）"), cause: .cli(result))
            } else {
                throw LLMError.failed(String(detail.prefix(500)), cause: parsed.error == nil ? .cli(result) : .cliError)
            }
        } catch {
            thrown = error
        }
        // 有開始跑就刪這次的工作階段；刪不掉不改結果。沒有 id 就不刪
        await Self.deleteSession(exe, sessionID)
        if let thrown { throw thrown }
        return output!
    }

    /// 組出單次整理用的 ``grok`` 命令列參數（不含 ``-p`` 與提示詞來源）。
    ///
    /// 固定關閉記憶、子代理、網頁搜尋與工具，限制單輪對話，並要求 JSON 輸出格式。
    ///
    /// - Parameters:
    ///   - cwd: 傳入 ``--cwd`` 的工作目錄路徑。
    ///   - systemFile: 傳入 ``--system-prompt-file`` 的檔案路徑。
    ///   - model: 傳入 ``--model`` 的模型代號；空字串則省略，由 grok 使用預設模型。
    ///   - schema: 非 nil 時附加 ``--json-schema`` 與其值；nil 時不傳該旗標。
    /// - Returns: 依序排列的參數字串，可直接傳給 ``Subprocess``。
    static func arguments(cwd: String, systemFile: String, model: String, schema: String? = nil) -> [String] {
        var args = ["--cwd", cwd, "--output-format", "json", "--no-memory", "--no-subagents", "--disable-web-search",
                    "--max-turns", "1", "--tools", "", "--system-prompt-file", systemFile]
        if let schema { args += ["--json-schema", schema] }
        if !model.isEmpty { args += ["--model", model] }
        return args
    }

    /// ``parse`` 對 grok ``--output-format json`` 整段 stdout 的解讀結果。
    struct Parsed: Equatable {
        /// 從模型回覆文字中擷取並驗證為 JSON 物件的資料；成功路徑才有值。
        var output: Data?
        /// CLI 或信封層的錯誤說明（stop 失敗、``is_error`` 等）。
        var error: String?
        /// 信封裡的工作階段 id，供事後刪除。
        var sessionID: String?
        /// 有回覆文字，但無法擷取出 JSON 物件（不把原文當成有效輸出交回上層）。
        var notJSON = false
    }

    /// 解析 grok 的 JSON 輸出信封，並從回覆文字中擷取整理用的 JSON 物件。
    ///
    /// 工作階段 id 讀取 ``sessionId`` 或 ``session_id``；內容文字優先 ``text``，否則 ``result``。
    /// 失敗信封讀 ``is_error``、``subtype``、``type`` 為 ``error``，以及 ``stopReason`` / ``stop_reason``。
    /// 失敗時錯誤說明依序 ``message``、``error``、``stopReason``。
    /// 若信封是錯誤或失敗的 stop 原因，優先回傳 ``error`` 而非 ``output``。
    ///
    /// - Parameter stdout: 子行程 stdout 的完整位元組（可含 JSON 外的雜訊，會先經 ``OpenAICompatibleAPI.extractJSON``）。
    /// - Returns: 各欄位依信封與回覆內容填入的 ``Parsed``；無法解析為物件時多數欄位為空。
    static func parse(_ stdout: Data) -> Parsed {
        let text = String(decoding: stdout, as: UTF8.self)
        let json = OpenAICompatibleAPI.extractJSON(text)
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(json.utf8)) else { return Parsed() }
        let sessionID = envelope.sessionID
        if envelope.failed {
            let message = envelope.message ?? envelope.error ?? envelope.stopReason
            return Parsed(error: message, sessionID: sessionID)
        }
        if let result = envelope.result {
            let extracted = OpenAICompatibleAPI.extractJSON(result)
            if (try? JSONSerialization.jsonObject(with: Data(extracted.utf8))) is [String: Any] {
                return Parsed(output: Data(extracted.utf8), sessionID: sessionID)
            }
            // 有回覆但沒有 JSON 物件：不要把模型的原文交回去
            return Parsed(sessionID: sessionID, notJSON: true)
        }
        return Parsed(sessionID: sessionID)
    }

    /// grok ``--output-format json`` 的信封。``sessionId`` / ``session_id``、``text`` / ``result`` 是同一值的兩種鍵；型別不符的欄位當成沒有。
    private struct Envelope: Decodable {
        var result: String?
        var sessionID: String?
        var stopReason: String?
        var isError = false
        var subtype: String?
        var type: String?
        var message: String?
        var error: String?

        var failed: Bool {
            if isError || subtype == "error" || type == "error" { return true }
            let s = (stopReason ?? "").lowercased()
            return s == "cancelled" || s == "canceled" || s == "refusal" || s == "hook_stopped"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            result = nonEmpty(try? c.decode(String.self, forKey: .text))
                ?? nonEmpty(try? c.decode(String.self, forKey: .result))
            sessionID = nonEmpty(try? c.decode(String.self, forKey: .sessionId))
                ?? nonEmpty(try? c.decode(String.self, forKey: .session_id))
            stopReason = nonEmpty(try? c.decode(String.self, forKey: .stopReason))
                ?? nonEmpty(try? c.decode(String.self, forKey: .stop_reason))
            isError = (try? c.decode(Bool.self, forKey: .is_error)) == true
            subtype = try? c.decode(String.self, forKey: .subtype)
            type = try? c.decode(String.self, forKey: .type)
            message = nonEmpty(try? c.decode(String.self, forKey: .message))
            error = nonEmpty(try? c.decode(String.self, forKey: .error))
        }

        private enum CodingKeys: String, CodingKey {
            case text, result, message, error, type, subtype
            case sessionId, session_id, stopReason, stop_reason, is_error
        }
    }

    /// 判斷錯誤是否表示目前登入方式不支援 ``--json-schema``（應改走提示詞內嵌 schema）。
    ///
    /// 僅檢視 ``LLMError.failed`` 的訊息文字；取消、未登入、額度已在 ``run`` 中另行處理。
    /// 訊息來自 ``parse`` 讀到的 ``message`` / ``error`` / ``stopReason``，沒有信封時才用 stderr。
    ///
    /// - Parameter error: 第一次帶 schema 旗標執行時捕獲的錯誤。
    /// - Returns: 訊息提及 json-schema、output schema 或 Cursor 託管推論等時為 true。
    private static func schemaRejected(_ error: Error) -> Bool {
        guard let error = error as? LLMError, case .failed(let text, _) = error else { return false }
        let t = text.lowercased()
        return t.contains("json-schema") || t.contains("outputschema") || t.contains("cursor-managed inference")
    }

    /// 從 ``grok models`` 命令的文字輸出解析模型代號清單。
    ///
    /// 辨識以 ``*``、``-`` 或 ``•`` 開頭的項目；若同一行在 ``(`` 前有子字串，則捨棄括號後綴（例如 ``(default)``）。
    ///
    /// 例如 stdout：
    /// ```
    /// You are logged in with cursor.com.
    ///
    /// Default model: auto-smart
    ///
    /// Available models:
    ///   * auto-smart (default)
    ///   - composer-2.5
    /// ```
    /// 上例回傳 ``["auto-smart", "composer-2.5"]``。
    ///
    /// - Parameter output: ``grok models`` 的 stdout 全文。
    /// - Returns: 依出現順序的模型代號；無法辨識的行會略過。
    static func models(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let marker = trimmed.first, marker == "*" || marker == "-" || marker == "•" else { return nil }
            var rest = String(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
            if let paren = rest.firstIndex(of: "(") {
                let head = rest[..<paren].trimmingCharacters(in: .whitespaces)
                if !head.isEmpty { rest = head }
            }
            return rest.isEmpty ? nil : String(rest)
        }
    }

    /// 執行 ``grok models`` 並回傳本機可用的模型代號。
    ///
    /// 找不到執行檔、子行程失敗或逾時時回傳空陣列，不丟出錯誤。
    ///
    /// - Returns: ``models`` 解析後的代號列表。
    func listModels() async -> [String] {
        guard let exe = Paths.findTool("grok"),
              let result = try? await Subprocess(exe, ["models"], environment: Paths.subprocessEnvironment(),
                                                 directory: FileManager.default.temporaryDirectory).run(timeout: Self.listModelsTimeout),
              result.succeeded else { return [] }
        return Self.models(String(decoding: result.stdout, as: UTF8.self))
    }

    /// 以 ``grok sessions delete`` 刪除單一工作階段（最佳努力，不丟出錯誤）。
    ///
    /// 使用獨立 ``Process`` 並在 ``deleteSessionTimeout`` 後強制結束，避免刪除卡住整理流程。
    /// 即使外層 ``Task`` 已取消仍會等待刪除流程結束，以免殘留 grok 側對話紀錄。
    ///
    /// - Parameters:
    ///   - exe: ``grok`` 執行檔路徑。
    ///   - id: 要刪除的 session id；沒有或是空字串時直接返回。
    static func deleteSession(_ exe: URL, _ id: String?) async {
        guard let id, !id.isEmpty else { return }
        let env = Paths.subprocessEnvironment()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let process = Process()
            process.executableURL = exe
            process.arguments = ["sessions", "delete", id]
            process.environment = env
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                let first = resumed.withLock { (done: inout Bool) -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if first { continuation.resume() }
            }
            process.terminationHandler = { _ in finish() }
            do { try process.run() } catch { finish(); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.deleteSessionTimeout) {
                if process.isRunning { process.terminate() }
            }
        }
    }

    /// 將可選字串正規化成「有內容」或 nil。
    ///
    /// - Parameter text: 待檢查的字串。
    /// - Returns: 非 nil 且非空時回傳原字串；否則 nil。
    private nonisolated static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

}
