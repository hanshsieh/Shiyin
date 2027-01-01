import XCTest
@testable import Shiyin

/// Grok（grok CLI）整理：假的執行檔站在 grok 的位置，看選了誰、回傳的會議紀錄、錯誤、以及有沒有要求刪掉這次的工作階段
@MainActor
final class GrokCLITests: ShiyinTestCase {
    private let notes = #"{"title":"週會","summary":[{"text":"決定下週再談","time":"00:05"}]}"#

    func testDetectionUsesGrokOnlyAfterTheOtherCLIs() {
        XCTAssertEqual(AppSettings.detectedCLI(claude: true, codex: true, agy: true, grok: true), .claude)
        XCTAssertEqual(AppSettings.detectedCLI(claude: false, codex: true, agy: true, grok: true), .codex)
        XCTAssertEqual(AppSettings.detectedCLI(claude: false, codex: false, agy: true, grok: true), .antigravity)
        XCTAssertEqual(AppSettings.detectedCLI(claude: false, codex: false, agy: false, grok: true), .grok)
        XCTAssertEqual(AppSettings.detectedCLI(claude: false, codex: false, agy: false, grok: false), .none)
        XCTAssertTrue(Paths.toolDirectories.contains { $0.hasSuffix(".grok/bin") })
        XCTAssertEqual(GrokCLI.loginArguments, "login")
    }

    func testStoredChoiceIsLeftAlone() {
        let key = AppSettings.providerKey
        let previous = UserDefaults.standard.string(forKey: key)
        let previousDebug = AppSettings.debugProvider
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            AppSettings.debugProvider = previousDebug
        }
        AppSettings.debugProvider = nil
        UserDefaults.standard.set(LLMProvider.codex.rawValue, forKey: key)
        XCTAssertEqual(AppSettings.provider, .codex)
        UserDefaults.standard.set(LLMProvider.none.rawValue, forKey: key)
        XCTAssertEqual(AppSettings.provider, .none)
    }

    func testModelListIncludesEveryIdGrokPrints() {
        let output = """
        You are logged in with cursor.com.

        Default model: auto-smart

        Available models:
          * auto-smart (default)
          - grok-4.7
          - composer-2.5
          - claude-sonnet-4-6
        """
        XCTAssertEqual(GrokCLI.models(output), ["auto-smart", "grok-4.7", "composer-2.5", "claude-sonnet-4-6"])
        XCTAssertEqual(GrokCLI.models("Not logged in\n"), [])
    }

    func testSuccessfulTextSummaryDeletesThatSession() async throws {
        let prompt = "MEETING-TEXT-9f3a"
        let (dir, log) = try installFake(body: envelope(text: notes))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "系統", prompt: prompt, onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(logText.contains(prompt))
        XCTAssertTrue(logText.contains("--json-schema"))
        XCTAssertEqual(promptCalls(in: logText).count, 1)
        XCTAssertTrue(logText.contains("--output-format\njson"))
        XCTAssertTrue(logText.contains("--no-memory"))
        XCTAssertTrue(logText.contains("--no-subagents"))
        XCTAssertTrue(logText.contains("--disable-web-search"))
        XCTAssertTrue(logText.contains("--max-turns\n1"))
        XCTAssertTrue(logText.contains("--tools\n\n"))
        XCTAssertFalse(logText.contains("--model"))
        let stdin = try String(contentsOf: log.appendingPathExtension("stdin"), encoding: .utf8)
        XCTAssertTrue(stdin.contains(prompt))
        XCTAssertFalse(stdin.contains("JSON schema"))
        let cwd = try String(contentsOf: log.appendingPathExtension("cwd"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(cwd.hasSuffix("/workspace"))
        let listing = try String(contentsOf: log.appendingPathExtension("ls"), encoding: .utf8)
        XCTAssertEqual(listing, "")
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessAb12"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: (cwd as NSString).deletingLastPathComponent))
    }

    func testChosenModelIsPassed() async throws {
        let (dir, log) = try installFake(body: envelope(text: notes))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        _ = try await LLMClient.generate(provider: .grok, model: "composer-2.5", system: "系統", prompt: "p", onStart: { _ in })
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(logText.contains("--model\ncomposer-2.5"))
    }

    func testFormatFailureMentionsJSONOutput() async throws {
        let (dir, log) = try installFake(body: envelope(text: "這不是 JSON"))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        do {
            _ = try await LLMClient.generate(provider: .grok, model: "", system: "系統", prompt: "p", onStart: { _ in })
            XCTFail("格式不對要失敗")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("回應不是 JSON。"))
            XCTAssertFalse(error.localizedDescription.contains("這個模型可能不支援 JSON 輸出"))
            XCTAssertFalse(error.localizedDescription.contains("這不是 JSON"))
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(promptCalls(in: logText).count, 1)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessAb12"))
    }

    func testSchemaRejectionFallsBackOnceIntoThePrompt() async throws {
        let prompt = "MEETING-TEXT-9f3a"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let reject = dir.appendingPathComponent("reject.txt")
        let ok = dir.appendingPathComponent("ok.txt")
        try envelope(text: "The flag OutputSchema was rejected", session: "sessSch1", isError: true).write(to: reject, atomically: true, encoding: .utf8)
        try envelope(text: notes, session: "sessSch2").write(to: ok, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("grok")
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit 0; fi
        schema=0
        for a in "$@"; do
          if [ "$a" = --json-schema ]; then schema=1; fi
        done
        cat > '\(log.path).stdin'
        if [ "$schema" = 1 ]; then cat '\(reject.path)'; exit 0; fi
        cat '\(ok.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "系統", prompt: prompt, onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
        // 下一筆整理再試旗標，不沿用這次的拒絕
        _ = try await LLMClient.generate(provider: .grok, model: "", system: "系統", prompt: prompt, onStart: { _ in })
        let logText = try String(contentsOf: log, encoding: .utf8)
        let calls = promptCalls(in: logText)
        XCTAssertEqual(calls.count, 4)
        XCTAssertTrue(calls[0].contains("--json-schema"))
        XCTAssertFalse(calls[1].contains("--json-schema"))
        XCTAssertTrue(calls[2].contains("--json-schema"))
        XCTAssertFalse(calls[3].contains("--json-schema"))
        let stdin = try String(contentsOf: log.appendingPathExtension("stdin"), encoding: .utf8)
        XCTAssertTrue(stdin.contains(prompt))
        XCTAssertTrue(stdin.contains("JSON schema"))
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessSch1"))
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessSch2"))
    }

    func testUsageLimitIsALimit() async throws {
        let (dir, log) = try installFake(body: envelope(text: "You've hit your usage limit", isError: true))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        do {
            _ = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
            XCTFail("額度用完要失敗")
        } catch let error as LLMError {
            guard case .limited(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("Grok 的用量額度用完了"))
            XCTAssertTrue(message.contains("You've hit your usage limit"))
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(promptCalls(in: logText).count, 1)
    }

    func testMissingLogin() async throws {
        let (dir, log) = try installFake(body: envelope(text: "Not logged in. Run `grok login`.", isError: true))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        do {
            _ = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
            XCTFail("沒登入要失敗")
        } catch let error as LLMError {
            guard case .notLoggedIn("grok") = error else { return XCTFail("\(error)") }
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(promptCalls(in: logText).count, 1)
    }

    func testNotInstalled() async {
        let previous = UserDefaults.standard.object(forKey: "debugNoCLI")
        UserDefaults.standard.set(true, forKey: "debugNoCLI")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "debugNoCLI") }
            else { UserDefaults.standard.removeObject(forKey: "debugNoCLI") }
        }
        do {
            _ = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
            XCTFail("沒安裝要失敗")
        } catch let error as LLMError {
            guard case .notInstalled("grok") = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.localizedDescription.contains("找不到 grok"))
        } catch {
            XCTFail("\(error)")
        }
        let models = await LLMClient.listModels(.grok)
        XCTAssertEqual(models, [])
    }

    func testParseReadsEnvelopeFields() {
        let ok = GrokCLI.parse(Data(envelope(text: notes).utf8))
        XCTAssertEqual(ok.sessionID, "sessAb12")
        XCTAssertNotNil(ok.output)
        XCTAssertNil(ok.error)

        let schema = GrokCLI.parse(Data(#"{"type":"error","message":"outputSchema (--json-schema) does not apply to Cursor-managed inference","cwd":"/tmp"}"#.utf8))
        XCTAssertEqual(schema.error, "outputSchema (--json-schema) does not apply to Cursor-managed inference")
        XCTAssertNil(schema.output)

        let cancelled = GrokCLI.parse(Data(#"{"text":"Creating a file","stopReason":"cancelled","type":"result","subtype":"error","is_error":true,"sessionId":"sessAb12"}"#.utf8))
        XCTAssertEqual(cancelled.error, "cancelled")
        XCTAssertEqual(cancelled.sessionID, "sessAb12")
        XCTAssertNil(cancelled.output)
    }

    func testSchemaErrorEnvelopeFallsBackWithoutStderr() async throws {
        let prompt = "MEETING-TEXT-9f3a"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-schema-json-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let reject = dir.appendingPathComponent("reject.txt")
        let ok = dir.appendingPathComponent("ok.txt")
        try #"{"type":"error","message":"outputSchema (--json-schema) does not apply to Cursor-managed inference","cwd":"/tmp"}"#
            .write(to: reject, atomically: true, encoding: .utf8)
        try envelope(text: notes, session: "sessSch2").write(to: ok, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("grok")
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit 0; fi
        schema=0
        for a in "$@"; do
          if [ "$a" = --json-schema ]; then schema=1; fi
        done
        cat > '\(log.path).stdin'
        if [ "$schema" = 1 ]; then cat '\(reject.path)'; exit 1; fi
        cat '\(ok.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "系統", prompt: prompt, onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
        let logText = try String(contentsOf: log, encoding: .utf8)
        let calls = promptCalls(in: logText)
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[0].contains("--json-schema"))
        XCTAssertFalse(calls[1].contains("--json-schema"))
    }

    func testCancelledEnvelopeUsesDefaultError() async throws {
        let body = #"{"text":"Creating a file","stopReason":"cancelled","type":"result","subtype":"error","is_error":true,"sessionId":"sessAb12","session_id":"sessAb12"}"#
        let (dir, log) = try installFake(body: body)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        do {
            _ = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
            XCTFail("取消的信封要失敗")
        } catch let error as LLMError {
            guard case .failed = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.localizedDescription.contains("cancelled"))
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(promptCalls(in: logText).count, 1)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessAb12"))
    }

    func testNoSessionIdDoesNotDelete() async throws {
        let (dir, log) = try installFake(body: envelope(text: notes, session: nil))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        _ = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(logText.contains("sessions"))
    }

    func testFailedDeleteKeepsTheNotes() async throws {
        let (dir, _) = try installFake(body: envelope(text: notes), deleteStatus: 1)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
    }

    func testWhoamiAndModels() async throws {
        let (dir, _) = try installFake(body: envelope(text: notes))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let status = await CLILogin.status(.grok)
        XCTAssertEqual(status?.loggedIn, true)
        let models = await LLMClient.listModels(.grok)
        XCTAssertEqual(models, ["auto-smart", "grok-4.7", "composer-2.5"])
    }

    func testNotLoggedInWhoami() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-whoami-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("grok")
        try "#!/bin/sh\necho 'Not logged in. Run `grok login`.'\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let status = await CLILogin.status(.grok)
        XCTAssertEqual(status?.loggedIn, false)
    }

    func testNotLoggedInDoesNotAutoSummarize() {
        let previousProvider = UserDefaults.standard.string(forKey: AppSettings.providerKey)
        let previousLogin = UserDefaults.standard.string(forKey: "debugCLILogin")
        let previousDebug = AppSettings.debugProvider
        defer {
            if let previousProvider { UserDefaults.standard.set(previousProvider, forKey: AppSettings.providerKey) }
            else { UserDefaults.standard.removeObject(forKey: AppSettings.providerKey) }
            if let previousLogin { UserDefaults.standard.set(previousLogin, forKey: "debugCLILogin") }
            else { UserDefaults.standard.removeObject(forKey: "debugCLILogin") }
            AppSettings.debugProvider = previousDebug
        }
        AppSettings.debugProvider = nil
        UserDefaults.standard.set(LLMProvider.grok.rawValue, forKey: AppSettings.providerKey)
        UserDefaults.standard.set("no", forKey: "debugCLILogin")
        XCTAssertEqual(AppSettings.summarizerProblem, .notLoggedIn(.grok))
    }

    func testStatsCountGrokOnItsOwn() {
        let previous = UsageStats.debugURL
        let enabledKey = UsageStats.enabledKey
        let previousEnabled = UserDefaults.standard.object(forKey: enabledKey)
        UsageStats.debugURL = "http://127.0.0.1:9/v1/usage"
        UserDefaults.standard.set(true, forKey: enabledKey)
        defer {
            UsageStats.debugURL = previous
            if let previousEnabled { UserDefaults.standard.set(previousEnabled, forKey: enabledKey) }
            else { UserDefaults.standard.removeObject(forKey: enabledKey) }
        }
        UsageStats.shared.summarized(with: .grok)
        UsageStats.shared.summarizeFailed(LLMError.failed("x"), provider: .grok, draft: false)
        let snapshot = UsageStats.shared.debugSnapshot()
        let store = snapshot["store"] as? [String: Any]
        let days = store?["days"] as? [String: Any] ?? [:]
        let counts = days.values.compactMap { $0 as? [String: Any] }
        let grokUses = counts.compactMap { ($0["summarizer"] as? [String: Any])?["grok"] as? NSNumber }.map(\.intValue).max() ?? 0
        let grokErrors = counts.compactMap { ($0["summarizeErrorProviders"] as? [String: Any])?["grok"] as? NSNumber }.map(\.intValue).max() ?? 0
        XCTAssertEqual(UsageStats.providerKind(.grok), "grok")
        XCTAssertGreaterThan(grokUses, 0)
        XCTAssertGreaterThan(grokErrors, 0)
    }

    func testCancelDeletesTheSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let script = dir.appendingPathComponent("grok")
        let bodyFile = dir.appendingPathComponent("body.txt")
        try envelope(text: notes).write(to: bodyFile, atomically: true, encoding: .utf8)
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit 0; fi
        cat '\(bodyFile.path)'
        echo
        sleep 30
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        XCTAssertEqual(Paths.findTool("grok")?.path, script.path)
        let task = Task {
            try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
        }
        // 等這次真的跑起來、印出結果，再取消。取消太早的話對話代號還沒出現，不該刪
        let deadline = Date().addingTimeInterval(5)
        var started = false
        while Date() < deadline {
            if let text = try? String(contentsOf: log, encoding: .utf8), text.contains("ENDCMD") {
                started = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(started, "假的 grok 沒有在時限內開始")
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        _ = await task.result
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessAb12"), logText)
    }

    func testSummaryAttachesAtMostTwentyImagesOutsideTheWorkspace() async throws {
        XCTAssertTrue(LLMProvider.grok.sendsScreenImages)
        XCTAssertFalse(LLMProvider.antigravity.sendsScreenImages)
        XCTAssertEqual(ScreenPrompt.maxImages, 20)
        XCTAssertEqual(ScreenPrompt.imagePixels, 1568)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-attach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let body = dir.appendingPathComponent("body.txt")
        try envelope(text: notes).write(to: body, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("grok")
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit 0; fi
        prev=
        n=0
        for a in "$@"; do
          if [ "$prev" = --image ]; then
            n=$((n + 1))
            cp "$a" '\(dir.path)'/kept-$n
          fi
          prev=$a
        done
        pwd > '\(log.path).cwd'
        ls -A > '\(log.path).ls'
        cat > '\(log.path).stdin'
        cat '\(body.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let images = (1...21).map { LLMImage(label: "[\($0)]", jpeg: Data("jpeg-\($0)".utf8)) }
        _ = try await LLMClient.generate(provider: .grok, model: "", system: "系統",
                                         prompt: "畫面文字 SCREEN-TEXT-9f3a", images: images, onStart: { _ in })
        let logText = try String(contentsOf: log, encoding: .utf8)
        let paths = imagePaths(in: logText)
        XCTAssertEqual(paths.count, 20)
        let cwd = try String(contentsOf: log.appendingPathExtension("cwd"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(cwd.hasSuffix("/workspace"))
        let listing = try String(contentsOf: log.appendingPathExtension("ls"), encoding: .utf8)
        XCTAssertEqual(listing, "")
        let stdin = try String(contentsOf: log.appendingPathExtension("stdin"), encoding: .utf8)
        XCTAssertTrue(stdin.contains("SCREEN-TEXT-9f3a"))
        for (index, path) in paths.enumerated() {
            XCTAssertFalse(path.contains("/workspace/"), path)
            let kept = dir.appendingPathComponent("kept-\(index + 1)")
            XCTAssertEqual(try Data(contentsOf: kept), Data("jpeg-\(index + 1)".utf8))
        }
    }

    func testImageRejectionRetriesOnceWithoutImages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-images-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let reject = dir.appendingPathComponent("reject.txt")
        let ok = dir.appendingPathComponent("ok.txt")
        try envelope(text: "cannot use this image", session: "sessImg1", isError: true).write(to: reject, atomically: true, encoding: .utf8)
        try envelope(text: notes, session: "sessImg2").write(to: ok, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("grok")
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit 0; fi
        images=0
        for a in "$@"; do
          if [ "$a" = --image ]; then images=1; fi
        done
        if [ "$images" = 1 ]; then cat '\(reject.path)'; exit 0; fi
        cat '\(ok.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p",
                                                   images: [LLMImage(label: "[1]", jpeg: Data("jpeg".utf8))], onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessImg1"), logText)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessImg2"), logText)
        let calls = promptCalls(in: logText)
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[0].contains("--image"))
        XCTAssertTrue(calls[0].contains("--json-schema"))
        XCTAssertFalse(calls[1].contains("--image"))
        XCTAssertTrue(calls[1].contains("--json-schema"))
    }

    func testSchemaAndImageRejectionRetriesTextOnlyFromTheSchemaFlag() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-both-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let rejectSchema = dir.appendingPathComponent("reject-schema.txt")
        let rejectImage = dir.appendingPathComponent("reject-image.txt")
        let ok = dir.appendingPathComponent("ok.txt")
        try envelope(text: "cursor-managed inference does not support --json-schema", session: "sessBoth1", isError: true)
            .write(to: rejectSchema, atomically: true, encoding: .utf8)
        try envelope(text: "cannot use this image", session: "sessBoth2", isError: true)
            .write(to: rejectImage, atomically: true, encoding: .utf8)
        try envelope(text: notes, session: "sessBoth3").write(to: ok, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("grok")
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit 0; fi
        schema=0
        images=0
        for a in "$@"; do
          if [ "$a" = --json-schema ]; then schema=1; fi
          if [ "$a" = --image ]; then images=1; fi
        done
        if [ "$schema" = 1 ]; then cat '\(rejectSchema.path)'; exit 0; fi
        if [ "$images" = 1 ]; then cat '\(rejectImage.path)'; exit 0; fi
        cat '\(ok.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p",
                                                   images: [LLMImage(label: "[1]", jpeg: Data("jpeg".utf8))], onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
        let logText = try String(contentsOf: log, encoding: .utf8)
        let calls = promptCalls(in: logText)
        // 純文字再試是另一次 generateJSON，不記住旗標拒絕，所以會再從 --json-schema 開始
        XCTAssertEqual(calls.count, 4)
        XCTAssertTrue(calls[0].contains("--json-schema"))
        XCTAssertTrue(calls[0].contains("--image"))
        XCTAssertFalse(calls[1].contains("--json-schema"))
        XCTAssertTrue(calls[1].contains("--image"))
        XCTAssertTrue(calls[2].contains("--json-schema"))
        XCTAssertFalse(calls[2].contains("--image"))
        XCTAssertFalse(calls[3].contains("--json-schema"))
        XCTAssertFalse(calls[3].contains("--image"))
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessBoth1"))
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessBoth2"))
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessBoth3"))
    }

    func testQuestionsDoNotAttachImages() async throws {
        let (dir, log) = try installFake(body: envelope(text: #"{"answer":"有提到"}"#))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let answer = try await AskPrompt.generate(AskPrompt.Answer.self, provider: .grok, model: "", system: "s",
                                                   prompt: "畫面文字 SCREEN-TEXT-9f3a", format: .meetingNotes, onStart: { _ in })
        XCTAssertEqual(answer.answer, "有提到")
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(logText.contains("--image"))
        let stdin = try String(contentsOf: log.appendingPathExtension("stdin"), encoding: .utf8)
        XCTAssertTrue(stdin.contains("SCREEN-TEXT-9f3a"))
    }

    private func promptCalls(in logText: String) -> [String] {
        logText.components(separatedBy: "\nENDCMD\n").filter { $0.contains("\n-p\n") }
    }

    private func imagePaths(in logText: String) -> [String] {
        var paths: [String] = []
        var expectPath = false
        for line in logText.split(separator: "\n", omittingEmptySubsequences: false) {
            if expectPath {
                paths.append(String(line))
                expectPath = false
            } else if line == "--image" {
                expectPath = true
            }
        }
        return paths
    }

    // MARK: 假的 grok

    private func envelope(text: String, session: String? = "sessAb12", isError: Bool = false) -> String {
        var object: [String: Any] = ["stopReason": isError ? "error" : "end_turn", "is_error": isError]
        if isError { object["message"] = text } else { object["text"] = text }
        if let session {
            object["sessionId"] = session
            object["session_id"] = session
        }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    private func installFake(body: String, deleteStatus: Int32 = 0) throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-fake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let bodyFile = dir.appendingPathComponent("body.txt")
        try body.write(to: bodyFile, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("grok")
        let source = """
        #!/bin/sh
        {
          echo CMD
          for a in "$@"; do printf '%s\\n' "$a"; done
          echo ENDCMD
        } >> '\(log.path)'
        if [ "$1" = sessions ]; then exit \(deleteStatus); fi
        if [ "$1" = whoami ]; then printf '%s\\n' 'Logged in (unable to fetch user details)'; exit 0; fi
        if [ "$1" = models ]; then
          printf '%s\\n' 'Available models:' '  * auto-smart (default)' '  - grok-4.7' '  - composer-2.5'
          exit 0
        fi
        pwd > '\(log.path).cwd'
        ls -A > '\(log.path).ls'
        cat > '\(log.path).stdin'
        cat '\(bodyFile.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (dir, log)
    }

    private func useFakeTools(_ dir: URL) throws {
        UserDefaults.standard.set(dir.path, forKey: "debugToolDirectory")
    }

    private func clearFakeTools() {
        UserDefaults.standard.removeObject(forKey: "debugToolDirectory")
    }
}
