import Foundation
import Testing
@testable import StickyNote

/// A per-test locale also isolates other suites running on background executors.
nonisolated struct IsolatedLanguage: TestTrait, TestScoping {
    func provideScope(
        for test: Test, testCase: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void
    ) async throws {
        try await AppLocalization.$shared.withValue(AppLocalization()) { try await body() }
    }
}

/// Use independent expectations so a missing translation fails the English test run.
func expectedCopy(_ chinese: String, _ english: String) -> String {
    Bundle.main.preferredLocalizations.first == "en" ? english : chinese
}

@MainActor
@Suite("English and Simplified Chinese")
struct LocalizationTests {
    @Test("Stored errors retranslate without repeating a failed operation", IsolatedLanguage())
    func liveErrors() async throws {
        let name = "StickyNoteTests.errors.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let blocked = URL.temporaryDirectory.appending(path: name)
        try Data().write(to: blocked)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: blocked)
            AppLocalization.shared.apply(AppLocalization.launchLanguage)
        }
        let settings = AppSettings(defaults: defaults, mcpDirectory: blocked, defaultsDomain: name)
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        settings.selectLanguage(.english)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        await backend.interruptNextRequest()
        _ = await store.loadFolders()
        settings.setMCPEnabled(true)
        let revision = store.lastErrorRevision
        let english = try #require(settings.mcpCredentialError)
        #expect(store.lastErrorMessage == "Sync interrupted. Check Apple Notes.")
        settings.selectLanguage(.simplifiedChinese)
        #expect(store.lastErrorMessage == "同步中断，请检查 Apple 备忘录。")
        #expect(settings.mcpCredentialError?.contains("令牌") == true)
        settings.selectLanguage(.english)
        #expect(store.lastErrorRevision == revision)
        #expect(settings.mcpCredentialError == english)
    }

    @Test("Both bundles include the editor, automation prompt and Notes helper errors",
          arguments: ["en", "zh-Hans"])
    func resources(_ language: String) throws {
        let url = try #require(Bundle.main.url(forResource: language, withExtension: "lproj"))
        let bundle = try #require(Bundle(url: url))
        let english = language == "en"
        // The development language uses the source key for automatically extracted strings.
        #expect(bundle.localizedString(forKey: "新建便签", value: nil, table: nil)
                == (english ? "New Note" : "新建便签"))
        #expect(bundle.localizedString(forKey: "未确认草稿", value: "missing", table: nil)
                == (english ? "Unsynced Draft" : "未确认草稿"))
        let permission = bundle.localizedString(forKey: "NSAppleEventsUsageDescription", value: "missing", table: "InfoPlist")
        #expect(permission.contains(english ? "Apple Notes" : "备忘录"))
        let error = bundle.localizedString(forKey: "无法核对备忘录原文", value: "missing", table: "NotesErrors")
        #expect(error == (english ? "Couldn’t verify the original note in Apple Notes." : "无法核对备忘录原文"))
    }

    @Test("Language uses only the app domain, round-trips and follows System Settings", IsolatedLanguage())
    func languagePreference() throws {
        let suite = "com.stickynote.tests.language.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "AppleLanguages"
        let values = { defaults.persistentDomain(forName: suite)?[key] as? [String] }
        let load = { AppSettings(defaults: defaults, defaultsDomain: suite) }
        let settings = load()
        defer { settings.selectLanguage(.system) }
        #expect(settings.language == .system)
        #expect(values() == nil)
        #expect(AppLanguage.allCases.map(\.title)
                == [expectedCopy("跟随系统", "System Default"), "简体中文", "English"])
        for choice in [AppLanguage.english, .simplifiedChinese] {
            settings.selectLanguage(choice)
            #expect(values() == [choice.rawValue])
            #expect(load().language == choice)
            let english = choice == .english
            #expect(AppLanguage.system.title == (english ? "System Default" : "跟随系统"))
            #expect(SettingsTab.general.label.title == (english ? "General" : "通用"))
            #expect(HistoryEntry.Kind.draft.displayName == (english ? "Unsynced Draft" : "未确认草稿"))
            #expect(NoteColor.mint.displayName == (english ? "Mint" : "薄荷绿"))
            #expect(NoteProtectionReason.hasAttachments(count: 1).localizedSummary
                    == (english ? "Saving here could remove 1 attachment." : "含 1 个附件。在这里保存可能丢失附件。"))
            let failure = JXAScriptRunner.mapScriptError("无法核对备忘录原文")
            guard case .scriptExecutionFailed(let detail) = failure else { Issue.record("Wrong diagnostic"); return }
            #expect(detail.text == (english ? "Couldn’t verify the original note in Apple Notes." : "无法核对备忘录原文"))
        }
        settings.selectLanguage(.system)
        #expect(values() == nil)
        #expect(load().language == .system)
        #expect(SettingsTab.general.label.title == expectedCopy("通用", "General"))
        for (identifier, language) in [("en-GB", AppLanguage.english), ("zh-Hans-CN", .simplifiedChinese),
                                       ("zh-CN", .simplifiedChinese)] {
            defaults.set([identifier], forKey: key)
            settings.refreshLanguage()
            #expect(settings.language == language)
            #expect(values() == [identifier])
        }
        defaults.removeObject(forKey: key)
        settings.refreshLanguage()
        #expect(settings.language == .system)
    }

    @Test("A system language refresh follows the effective locale even though the picker still says System", IsolatedLanguage())
    func refreshSystemLanguage() throws {
        let suite = "StickyNote.SystemLanguage.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, defaultsDomain: suite)
        // Private suites resolve System to the launch language. Start from a different
        // effective language to simulate a change without touching macOS preferences.
        AppLocalization.shared.apply(AppLocalization.launchLanguage == "en" ? "zh-Hans" : "en")
        var changes = 0
        settings.onLanguageChange = { changes += 1 }
        settings.refreshLanguage()
        #expect(settings.language == .system)
        #expect(SettingsTab.general.label.title == expectedCopy("通用", "General"))
        #expect(changes == 1)
        settings.refreshLanguage()
        #expect(changes == 1)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
    }

    @Test("Permission timeouts follow the live locale, including while the probe remains blocked", IsolatedLanguage())
    func timeoutLanguage() async {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        AppLocalization.shared.apply("en")
        let manager = NotesPermissionManager(passiveTimeout: .milliseconds(25)) { _ in
            _ = gate.wait(timeout: .now() + 3)
            return (.authorized, false)
        }
        AppLocalization.shared.apply("zh-Hans")
        let state = await manager.checkStatus()
        guard case .unavailable(let detail) = state else { Issue.record("Expected timeout"); return }
        #expect(detail.text == "检查超时，请确认 Mac 已解锁后重试。")
        AppLocalization.shared.apply("en")
        #expect(detail.text == "The permission check timed out. Unlock your Mac and try again.")
        #expect(await manager.checkStatus() == state)
    }

    @Test("A test changing language does not change the language of unrelated work", IsolatedLanguage())
    func languageIsolation() async {
        let english = AppLocalization.launchLanguage != "en"
        AppLocalization.shared.apply(english ? "en" : "zh-Hans")
        let unrelated = await Task.detached { NoteColor.mint.displayName }.value
        #expect(unrelated == expectedCopy("薄荷绿", "Mint"))
        #expect(await Task { NoteColor.mint.displayName }.value == (english ? "Mint" : "薄荷绿"))
    }

    @Test("Translated labels preserve database identifiers, note contents and foreign errors")
    func labelsAndIdentifiers() {
        #expect(HistoryEntry.Kind.draft.rawValue == "未确认草稿")
        #expect(HistoryEntry.Kind.draft.displayName == expectedCopy("未确认草稿", "Unsynced Draft"))
        #expect(NoteColor.mint.rawValue == "mint")
        #expect(NoteColor.mint.displayName == expectedCopy("薄荷绿", "Mint"))
        let sample = NoteSummary(id: NoteID("local"), folderID: NoteFolderID("folder"), title: "无标题便签",
                                 snippet: "", createdAt: .now, modifiedAt: .now, isLocked: false)
        #expect(sample.displayTitle == "无标题便签")
        for (key, expected) in [("新建便签", "新建便签"),
                                ("无法核对备忘录原文", expectedCopy("无法核对备忘录原文", "Couldn’t verify the original note in Apple Notes."))] {
            guard case .scriptExecutionFailed(let detail) = JXAScriptRunner.mapScriptError(key) else {
                Issue.record("Expected script diagnostic")
                continue
            }
            #expect(detail.text == expected)
        }
    }

    @Test("Warnings emphasize the impact and keep markup out of plain text", IsolatedLanguage())
    func warningEmphasis() throws {
        let reasons: [NoteProtectionReason] = [
            .passwordProtected, .hasAttachments(count: 1), .hasAttachments(count: 3), .blockQuote, .localQuote,
            .unverifiedList, .nestedList, .customListNumbering, .horizontalRule, .unsupportedFormatting,
            .textColor, .highlight, .unsupportedLinks, .superscriptOrSubscript, .unsupportedStructure,
            .complexHTML(tags: ["table"]), .complexHTML(tags: ["checklist"]), .complexHTML(tags: ["object"])
        ]
        for language in ["zh-Hans", "en"] {
            AppLocalization.shared.apply(language)
            let warnings = NoteReadbackIssue.allCases.map { localizedWarning($0.message) } + reasons.map(\.formattedSummary)
            for warning in warnings {
                let plain = String(warning.characters)
                #expect(!plain.contains("**"))
                #expect(warning.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }, "\(plain)")
                #expect(warning.runs.contains { $0.inlinePresentationIntent == nil }, "\(plain)")
                #expect(plain.contains("。") == (language == "zh-Hans"), "\(plain)")
            }
            let combinations: [(NoteReadbackIssue, String, String)] = [
                (.boldUnderline, "粗体和下划线", "bold and underline"),
                (.boldStrike, "粗体和删除线", "bold and strikethrough"),
                (.italicUnderlineStrike, "斜体、下划线和删除线", "italic, underline, and strikethrough"),
                (.boldItalicUnderlineStrike, "粗体、斜体、下划线和删除线", "bold, italic, underline, and strikethrough")
            ]
            for (issue, chinese, english) in combinations {
                let rich = localizedWarning(issue.message)
                let affected = try #require(rich.range(of: language == "en" ? english : chinese))
                #expect(rich[affected].inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
                #expect(AppMessage.readback(issue).text == String(rich.characters))
            }
            let bold = localizedWarning(NoteReadbackIssue.bold.message)
            let range = try #require(bold.range(of: language == "en" ? "bold text" : "粗体"))
            #expect(bold[range].inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
            #expect(AppMessage.readback(.bold).text == String(bold.characters))
        }
    }

    @Test("The protection banner keeps the count and uses the correct form", arguments: [1, 2])
    func attachments(_ count: Int) {
        let english = count == 1 ? "Saving here could remove 1 attachment." : "Saving here could remove 2 attachments."
        #expect(NoteProtectionReason.hasAttachments(count: count).localizedSummary
                == expectedCopy("含 \(count) 个附件。在这里保存可能丢失附件。", english))
    }
}
