import Foundation
import os

// claude / codex CLI（沿用第二版，design §8.4）。
// 工作目錄是一個空的暫存資料夾：不會讀到任何專案的 CLAUDE.md，用完就刪

struct ClaudeCLI: LLMBackend {
    let model: String

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let exe = Paths.findTool("claude") else { throw LLMError.notInstalled("claude") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 不能加 --bare：--bare 不讀 OAuth 登入資訊。有畫面的圖片時（design §83.5）改用 stream-json：
        // stdin 一行使用者訊息（提示詞、每張的說明和圖片），最後一行一樣是 result（structured_output）
        let streaming = !images.isEmpty
        var args = ["-p"] + (streaming ? ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"] : ["--output-format", "json"])
            + ["--tools", "", "--no-session-persistence", "--strict-mcp-config", "--system-prompt", system, "--json-schema", format.schema]
        if !model.isEmpty { args += ["--model", model] }
        let process = Subprocess(exe, args, directory: dir)
        onStart(process)
        let input = streaming ? try Self.streamMessage(prompt, images: images) : Data(prompt.utf8)
        let result = try await process.run(input: input, timeout: LLMClient.timeout)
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
            let message = detail.isEmpty ? String(localized: "codex 沒有回傳結果（結束代碼 \(result.status)）") : detail
            // 桌面版附的 codex 出錯：建議另外裝 CLI（R55.4）
            if let app = tool.desktopApp {
                throw LLMError.failed(message + "\n" + String(localized: "這是 \(app) 附的 codex，也可以另外安裝 Codex CLI（npm install -g @openai/codex）再試。"),
                                      cause: .cli(result))
            }
            throw LLMError.failed(message, cause: .cli(result))
        }
        return data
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

/// Grok Build CLI（grok，issue #1）。用這台電腦已登入的 grok，不讀登入資料、不走 xAI API。
/// 每次在空的暫存資料夾執行，關掉記憶、子代理、網頁搜尋和內建工具；跑完刪掉這次的 grok 工作階段。
struct GrokCLI: LLMBackend {
    let model: String

    /// 登入：`grok login`（瀏覽器）
    static let loginArguments = "login"

    /// cursor.com 登入會拒絕 --json-schema。第一次仍把 schema 當參數傳；只有這次的錯誤文字提到
    /// json-schema、outputSchema 或 Cursor-managed inference，才改寫進提示詞（同 OpenAI 相容 API），而且只退一次。
    static let schemaInstruction = "\n\nRespond with only a JSON object that matches this JSON schema, with no other text:\n"  // l10n-skip

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let exe = Paths.findTool("grok") else { throw LLMError.notInstalled("grok") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 工作目錄是空的；系統提示詞放在外面，逐字稿走 stdin，不放在命令列參數
        let workspace = dir.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let systemFile = dir.appendingPathComponent("system.txt")
        try system.write(to: systemFile, atomically: true, encoding: .utf8)
        // schema 退回和圖片退回都在這一次整理裡做完。丟回 LLMClient 再跑一次會重新傳 --json-schema，
        // 兩種都碰上時會變成四個 grok 行程。下一次整理（下一場會議、提問、校正）仍從 --json-schema 開始。
        var schemaInPrompt = false
        var attemptImages = images
        var schemaRetried = false
        var imageRetried = false
        while true {
            let outcome = try await attempt(exe: exe, dir: dir, workspace: workspace, systemFile: systemFile,
                                            prompt: prompt, format: format, images: attemptImages,
                                            schemaInPrompt: schemaInPrompt, onStart: onStart)
            switch outcome.result {
            case .success(let data):
                return data
            case .failure(let error):
                if !schemaRetried, !outcome.blocksSchemaFallback, Self.rejectsJSONSchema(outcome.failureText) {
                    schemaRetried = true
                    schemaInPrompt = true
                    log.info("grok rejected --json-schema, retrying with the schema in the prompt")
                    continue
                }
                if !imageRetried, !attemptImages.isEmpty, (error as? LLMError)?.rejectsImages == true {
                    imageRetried = true
                    attemptImages = []
                    log.info("model rejected images, retrying with text only")
                    continue
                }
                throw error
            }
        }
    }

    private struct AttemptOutcome {
        var result: Result<Data, Error>
        var failureText = ""
        /// 取消、工具還開著、登入、用量上限、回散文：不要因為文字裡碰巧有 schema 字樣就再跑一次
        var blocksSchemaFallback = false
    }

    /// 一次 grok。跑完（成功、格式不對、拒絕 schema、拒收圖片、取消）都只刪這次的工作階段；刪不掉不改結果。
    private func attempt(exe: URL, dir: URL, workspace: URL, systemFile: URL, prompt: String,
                         format: LLMClient.OutputFormat, images: [LLMImage], schemaInPrompt: Bool,
                         onStart: (Subprocess) -> Void) async throws -> AttemptOutcome {
        var args = Self.arguments(cwd: workspace.path, systemFile: systemFile.path, model: model)
        // 值是 schema 本身，不是檔案（grok --json-schema '<json>'）。退回提示詞時不傳這個參數。
        if !schemaInPrompt { args += ["--json-schema", format.schema] }
        // 畫面放在工作目錄外面，工作目錄維持空的。一次最多 20 張，長邊在送出前已縮到 1568。
        // 拒收圖片時下一輪 images 是空的，所以 --image 接在每一次，不接在整次整理的外面。
        for (index, image) in images.prefix(ScreenPrompt.maxImages).enumerated() {
            let file = dir.appendingPathComponent("screen-\(index + 1).jpg")
            try image.jpeg.write(to: file)
            args += ["--image", file.path]
        }
        args += ["-p", "-"]
        let process = Subprocess(exe, args, environment: Paths.subprocessEnvironment(), directory: workspace)
        onStart(process)
        let session = OSAllocatedUnfairLock<String?>(initialState: nil)
        let stdin = schemaInPrompt ? prompt + Self.schemaInstruction + format.schema : prompt
        var outcome = AttemptOutcome(result: .failure(CancellationError()))
        do {
            let result = try await process.run(input: Data(stdin.utf8), timeout: LLMClient.timeout,
                                               onLine: { line in
                                                   guard let id = Self.sessionID(in: line) else { return }
                                                   session.withLock { if $0 == nil { $0 = id } }
                                               })
            let parsed = Self.parse(result.stdout)
            if let id = parsed.sessionID { session.withLock { if $0 == nil { $0 = id } } }
            let stdoutText = String(decoding: result.stdout, as: UTF8.self)
            outcome.failureText = [parsed.error ?? "", result.stderr, stdoutText].filter { !$0.isEmpty }.joined(separator: "\n")
            let detail = [parsed.error ?? "", result.stderrTail(500)].filter { !$0.isEmpty }.joined(separator: "\n")
            if Task.isCancelled {
                outcome.result = .failure(CancellationError())
                outcome.blocksSchemaFallback = true
            } else if parsed.toolsOn || Self.approvalWaiting(detail) {
                outcome.result = .failure(LLMError.failed(String(localized: "grok 的工具沒有關掉，或正在等核准，這次整理已停止。"), cause: .cliError))
                outcome.blocksSchemaFallback = true
            } else if LLMError.isLoginProblem(detail) {
                outcome.result = .failure(LLMError.notLoggedIn("grok"))
                outcome.blocksSchemaFallback = true
            } else if LLMError.isLimitProblem(detail) {
                outcome.result = .failure(LLMError.cliLimited(.grok, output: detail))
                outcome.blocksSchemaFallback = true
            } else if let data = parsed.output {
                outcome.result = .success(data)
            } else if parsed.notJSON {
                outcome.result = .failure(LLMError.badOutput(String(localized: "回應不是 JSON。") + LLMProvider.grok.badOutputHint))
                outcome.blocksSchemaFallback = true
            } else if detail.isEmpty {
                outcome.result = .failure(LLMError.failed(String(localized: "grok 沒有回傳結果（結束代碼 \(result.status)）"), cause: .cli(result)))
            } else {
                outcome.result = .failure(LLMError.failed(String(detail.prefix(500)), cause: parsed.error == nil ? .cli(result) : .cliError))
            }
        } catch {
            outcome.result = .failure(error)
            outcome.blocksSchemaFallback = error is CancellationError
        }
        // 有開始跑就刪這次的工作階段；刪不掉不改結果。沒有 id 就不刪
        await Self.deleteSession(exe, session.withLock { $0 })
        return outcome
    }

    /// 每次整理的參數。模型沒填就不傳 --model（用 grok 自己的預設）。
    /// --json-schema 由每一次的呼叫決定：第一次附上，退回提示詞時不附。
    static func arguments(cwd: String, systemFile: String, model: String) -> [String] {
        var args = ["--cwd", cwd, "--output-format", "json", "--no-memory", "--no-subagents", "--disable-web-search",
                    "--max-turns", "1", "--tools", "", "--system-prompt-file", systemFile]
        if !model.isEmpty { args += ["--model", model] }
        return args
    }

    struct Parsed: Equatable {
        var output: Data?
        var error: String?
        var sessionID: String?
        var toolsOn = false
        /// 有 text 或 result，但不是錯誤，而且抽不出 JSON 物件
        var notJSON = false
    }

    /// JSON 信封：回覆在 text（沒有就用 result），工作階段 id 在 sessionId 或 session_id
    static func parse(_ stdout: Data) -> Parsed {
        let text = String(decoding: stdout, as: UTF8.self)
        let json = OpenAICompatibleAPI.extractJSON(text)
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return Parsed() }
        let sessionID = safeSessionID((object["sessionId"] as? String) ?? (object["session_id"] as? String))
        let toolsOn = toolsAdvertised(object)
        let stop = object["stopReason"] as? String ?? ""
        let isError = (object["is_error"] as? Bool) == true || (object["subtype"] as? String) == "error"
        let reply = nonEmpty(object["text"] as? String) ?? nonEmpty(object["result"] as? String)
        if toolsOn {
            return Parsed(error: reply ?? stop, sessionID: sessionID, toolsOn: true)
        }
        if isError || stopIsFailure(stop) {
            let message = reply ?? nonEmpty(object["error"] as? String) ?? (stop.isEmpty ? nil : stop)
            return Parsed(error: message, sessionID: sessionID)
        }
        if let reply {
            let extracted = OpenAICompatibleAPI.extractJSON(reply)
            if (try? JSONSerialization.jsonObject(with: Data(extracted.utf8))) is [String: Any] {
                // 抽得出物件就交回去。對不上會議紀錄時，呼叫端解碼失敗再加「換一個模型」。
                return Parsed(output: Data(extracted.utf8), sessionID: sessionID)
            }
            // 散文不交回去，也不為了散文再跑一次。錯誤裡不放模型原文。
            return Parsed(sessionID: sessionID, notJSON: true)
        }
        return Parsed(sessionID: sessionID)
    }

    /// 一行裡的 sessionId／session_id。不是安全的代號（路徑、空白）就當成沒有，避免刪到別的對話。
    /// onLine 在背景執行，不能是 MainActor
    nonisolated static func sessionID(in line: String) -> String? {
        guard line.contains("sessionId") || line.contains("session_id"),
              let match = line.firstMatch(of: #/"(?:sessionId|session_id)"\s*:\s*"([A-Za-z0-9][A-Za-z0-9_-]{0,127})"/#) else { return nil }
        return String(match.1)
    }

    nonisolated static func safeSessionID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty,
              raw.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9_-]{0,127}/#) != nil else { return nil }
        return raw
    }

    /// 信封還列著工具，或停下來的原因是工具、核准
    static func toolsAdvertised(_ object: [String: Any]) -> Bool {
        if let tools = object["tools"] as? [Any], !tools.isEmpty { return true }
        if object["tool_call"] != nil || object["tool_calls"] != nil { return true }
        let stop = (object["stopReason"] as? String ?? "").lowercased()
        return stop == "tool_use" || stop.contains("permission") || stop.contains("approval")
    }

    /// 這次的錯誤是不是在拒絕 --json-schema。只看這一次的文字，不跨呼叫記住。
    private static func rejectsJSONSchema(_ text: String) -> Bool {
        let folded = text.lowercased()
        return ["json-schema", "outputschema", "cursor-managed inference"].contains { folded.contains($0) }
    }

    /// grok 還在等核准，或空的工具允許清單沒有真的關掉工具
    static func approvalWaiting(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["other tools stay available", "approval required", "waiting for approval", "do you trust",
                "tool permission requested"].contains { t.contains($0) }
    }

    /// grok models：清單裡每一行「* 代號」或「- 代號」，括號裡的 (default) 不算代號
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

    func listModels() async -> [String] {
        guard let exe = Paths.findTool("grok"),
              let result = try? await Subprocess(exe, ["models"], environment: Paths.subprocessEnvironment(),
                                                 directory: FileManager.default.temporaryDirectory).run(timeout: 30),
              result.succeeded else { return [] }
        return Self.models(String(decoding: result.stdout, as: UTF8.self))
    }

    /// `grok sessions delete <id>`。失敗（結束代碼不是 0、逾時）不丟出。
    /// 整理被取消時這個 Task 已經是取消狀態；刪除要跑完，不能跟著被結束掉
    static func deleteSession(_ exe: URL, _ id: String?) async {
        guard let id = safeSessionID(id) else { return }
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
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                if process.isRunning { process.terminate() }
            }
        }
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// 沒有回覆的結束原因（取消、拒絕）。end_turn、空字串不算失敗
    private static func stopIsFailure(_ stop: String) -> Bool {
        let s = stop.lowercased()
        return s == "cancelled" || s == "canceled" || s == "refusal" || s == "hook_stopped"
    }
}
