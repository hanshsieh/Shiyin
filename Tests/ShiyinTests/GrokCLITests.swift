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
        XCTAssertTrue(logText.contains("--output-format\njson"))
        XCTAssertTrue(logText.contains("--no-memory"))
        XCTAssertTrue(logText.contains("--no-subagents"))
        XCTAssertTrue(logText.contains("--disable-web-search"))
        XCTAssertTrue(logText.contains("--max-turns\n1"))
        XCTAssertTrue(logText.contains("--tools\n\n"))
        XCTAssertFalse(logText.contains("--model"))
        let stdin = try String(contentsOf: log.appendingPathExtension("stdin"), encoding: .utf8)
        XCTAssertEqual(stdin, prompt)
        XCTAssertFalse(stdin.contains(GrokCLI.schemaInstruction))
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
            XCTAssertTrue(error.localizedDescription.contains("回傳的會議紀錄格式不正確"))
            XCTAssertTrue(error.localizedDescription.contains("這個模型可能不支援 JSON 輸出，可以換一個模型試試。"))
            XCTAssertFalse(error.localizedDescription.contains("這不是 JSON"))
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(promptInvocations(logText).count, 1)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessAb12"))
    }

    func testJSONSchemaRejectionFallsBackToThePrompt() async throws {
        let prompt = "PROMPT-SCHEMA-7c2"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let reject = dir.appendingPathComponent("reject.txt")
        let ok = dir.appendingPathComponent("ok.txt")
        try envelope(text: "outputSchema (--json-schema) does not apply to Cursor-managed inference",
                     session: "sessSchema1", isError: true).write(to: reject, atomically: true, encoding: .utf8)
        try envelope(text: notes, session: "sessSchema2").write(to: ok, atomically: true, encoding: .utf8)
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
        n=0
        if [ -f '\(dir.path)/count' ]; then n=$(cat '\(dir.path)/count'); fi
        n=$((n + 1))
        printf '%s' "$n" > '\(dir.path)/count'
        cat > '\(dir.path)/stdin.'"$n"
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
        let calls = promptInvocations(logText)
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[0].contains("\n--json-schema\n"))
        XCTAssertFalse(calls[1].contains("\n--json-schema\n"))
        let first = try String(contentsOf: dir.appendingPathComponent("stdin.1"), encoding: .utf8)
        let second = try String(contentsOf: dir.appendingPathComponent("stdin.2"), encoding: .utf8)
        XCTAssertEqual(first, prompt)
        XCTAssertFalse(first.contains(GrokCLI.schemaInstruction))
        XCTAssertEqual(second, prompt + GrokCLI.schemaInstruction + MeetingNotes.jsonSchema)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessSchema1"), logText)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessSchema2"), logText)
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
        XCTAssertEqual(promptInvocations(logText).count, 1)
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
        XCTAssertEqual(promptInvocations(logText).count, 1)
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

    func testToolsStillOnFailsAndStillDeletes() async throws {
        let (dir, log) = try installFake(body: envelope(text: notes, tools: ["read_file"]))
        try useFakeTools(dir)
        defer { clearFakeTools() }
        do {
            _ = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: "p", onStart: { _ in })
            XCTFail("工具還開著要失敗")
        } catch let error as LLMError {
            guard case .failed = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.localizedDescription.contains("工具沒有關掉"))
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(promptInvocations(logText).count, 1)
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

    func testUnsafeSessionIdIsLeftAlone() {
        XCTAssertNil(GrokCLI.safeSessionID("../etc"))
        XCTAssertNil(GrokCLI.safeSessionID("a b"))
        XCTAssertNil(GrokCLI.safeSessionID(""))
        XCTAssertEqual(GrokCLI.safeSessionID("sessAb12"), "sessAb12")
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
        let promptCalls = logText.components(separatedBy: "\nENDCMD\n").filter { $0.contains("\n-p\n") }
        XCTAssertEqual(promptCalls.count, 2)
        XCTAssertTrue(promptCalls[0].contains("--image"))
        XCTAssertFalse(promptCalls[1].contains("--image"))
    }

    func testSchemaAndImageRejectionUsesThreeCallsThenTriesTheFlagAgain() async throws {
        let prompt = "BOTH-SCHEMA-IMAGE-4e1"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-both-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("log")
        let schemaReject = dir.appendingPathComponent("schema.txt")
        let imageReject = dir.appendingPathComponent("image.txt")
        let ok = dir.appendingPathComponent("ok.txt")
        try envelope(text: "outputSchema (--json-schema) does not apply to Cursor-managed inference",
                     session: "sessBoth1", isError: true).write(to: schemaReject, atomically: true, encoding: .utf8)
        try envelope(text: "cannot use this image", session: "sessBoth2", isError: true).write(to: imageReject, atomically: true, encoding: .utf8)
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
        image=0
        for a in "$@"; do
          if [ "$a" = --json-schema ]; then schema=1; fi
          if [ "$a" = --image ]; then image=1; fi
        done
        n=0
        if [ -f '\(dir.path)/count' ]; then n=$(cat '\(dir.path)/count'); fi
        n=$((n + 1))
        printf '%s' "$n" > '\(dir.path)/count'
        cat > '\(dir.path)/stdin.'"$n"
        if [ "$schema" = 1 ] && [ "$image" = 1 ]; then cat '\(schemaReject.path)'; exit 1; fi
        if [ "$image" = 1 ]; then cat '\(imageReject.path)'; exit 0; fi
        cat '\(ok.path)'
        exit 0
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try useFakeTools(dir)
        defer { clearFakeTools() }
        let image = LLMImage(label: "[1]", jpeg: Data("jpeg".utf8))
        let result = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: prompt,
                                                   images: [image], onStart: { _ in })
        XCTAssertEqual(result.title, "週會")
        let logText = try String(contentsOf: log, encoding: .utf8)
        let calls = promptInvocations(logText)
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(calls[0].contains("\n--json-schema\n"))
        XCTAssertTrue(calls[0].contains("\n--image\n"))
        XCTAssertFalse(calls[1].contains("\n--json-schema\n"))
        XCTAssertTrue(calls[1].contains("\n--image\n"))
        XCTAssertFalse(calls[2].contains("\n--json-schema\n"))
        XCTAssertFalse(calls[2].contains("\n--image\n"))
        let first = try String(contentsOf: dir.appendingPathComponent("stdin.1"), encoding: .utf8)
        let second = try String(contentsOf: dir.appendingPathComponent("stdin.2"), encoding: .utf8)
        let third = try String(contentsOf: dir.appendingPathComponent("stdin.3"), encoding: .utf8)
        XCTAssertEqual(first, prompt)
        XCTAssertEqual(second, prompt + GrokCLI.schemaInstruction + MeetingNotes.jsonSchema)
        XCTAssertEqual(third, second)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessBoth1"), logText)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessBoth2"), logText)
        XCTAssertTrue(logText.contains("sessions\ndelete\nsessBoth3"), logText)
        let nextPrompt = "NEXT-GENERATE-4e1"
        let again = try await LLMClient.generate(provider: .grok, model: "", system: "s", prompt: nextPrompt, onStart: { _ in })
        XCTAssertEqual(again.title, "週會")
        let after = try String(contentsOf: log, encoding: .utf8)
        let later = promptInvocations(after)
        XCTAssertEqual(later.count, 4)
        XCTAssertTrue(later[3].contains("\n--json-schema\n"))
        XCTAssertFalse(later[3].contains("\n--image\n"))
        let fourth = try String(contentsOf: dir.appendingPathComponent("stdin.4"), encoding: .utf8)
        XCTAssertEqual(fourth, nextPrompt)
        XCTAssertFalse(fourth.contains(GrokCLI.schemaInstruction))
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

    private func promptInvocations(_ logText: String) -> [String] {
        logText.components(separatedBy: "\nENDCMD\n").filter { $0.contains("\n-p\n") }
    }

    // MARK: 假的 grok

    private func envelope(text: String, session: String? = "sessAb12", tools: [String]? = nil, isError: Bool = false) -> String {
        var object: [String: Any] = ["text": text, "stopReason": isError ? "error" : "end_turn", "is_error": isError]
        if let session {
            object["sessionId"] = session
            object["session_id"] = session
        }
        if let tools { object["tools"] = tools }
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
