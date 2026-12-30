import AppKit
import SwiftUI

extension HistoryEntry {
    var timestamp: String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().locale(AppLocalization.shared.locale))
    }
}

/// Use the same readable ink for an unconfirmed draft on both history surfaces.
struct HistoryKindLabel: View {
    let kind: HistoryEntry.Kind

    var body: some View {
        Text(kind.displayName)
            .foregroundStyle(kind == .draft ? Color.primary : .secondary)
            .fontWeight(kind == .draft ? .medium : .regular)
    }
}

/// Keep the first match in view even if the old title alone fills the row.
/// Only the list label is shortened. The preview and clipboard keep the original.
enum HistorySearchLabel {
    static func match(in text: String, term: String, context: Int = 10) -> AttributedString? {
        // Locale-aware matching may stop between a base letter and its accent.
        guard !term.isEmpty, let hit = text.localizedStandardRange(of: term),
              let range = Range((text as NSString).rangeOfComposedCharacterSequences(
                  for: NSRange(hit, in: text)), in: text) else { return nil }
        let prefix = text[..<range.lowerBound]
        let tail = prefix.suffix(context)
        var label = AttributedString()
        if tail.startIndex == prefix.startIndex {
            label += AttributedString(prefix)
        } else {
            // A few leading characters distinguish hits with the same context.
            label += AttributedString(prefix.prefix(4))
            label += AttributedString("…")
            label += AttributedString(tail.suffix(max(0, context - 4)))
        }
        var match = AttributedString(text[range])
        match.swiftUI.foregroundColor = .primary
        match.swiftUI.backgroundColor = Color.accentColor.opacity(0.22)
        label += match
        label += AttributedString(text[range.upperBound...])
        return label
    }
}

struct HistorySettingsTabView: View {
    var onOpenDraft: (NoteID) -> Void = { _ in }

    private struct Request: Equatable {
        let query: String
        let limit: Int
        let revision: Int
        let refresh: Int
    }

    @Environment(WorkspaceStore.self) private var store
    @State private var groups: [HistoryGroup] = []
    @State private var versionLimits: [String: Int] = [:]
    @State private var selected: HistoryEntry?
    @State private var searchText = ""
    @State private var limit = 40
    @State private var confirmingClear = false
    @State private var hasSavedVersions = false
    @State private var message: LocalizedStringResource?
    @State private var refresh = 0
    @State private var completed: Request?

    private var request: Request {
        Request(query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
                limit: limit, revision: store.history?.revision ?? 0, refresh: refresh)
    }

    var body: some View {
        let current = request
        let loading = completed != current
        VStack(alignment: .leading, spacing: 18) {
            ForEach(store.conflictsOutsideDeck, id: \.noteID) { draft in
                DetachedConflictCard(draft: draft, onOpen: onOpenDraft)
            }
            SettingsSectionCardView {
                SettingsRow(localized("本机历史"),
                            detail: localized("每张便签最多 50 版，最长 90 天。常规版本压缩后共 64\u{00A0}MiB。另保留最近一份超大版本和未确认草稿。")) {
                    Button("清空历史…") { confirmingClear = true }
                        .disabled(!searchText.isEmpty || loading || !hasSavedVersions)
                        .help(searchText.isEmpty
                              ? localized("清空所有工作区的历史版本，保留未确认草稿")
                              : localized("先清空搜索，再清空历史版本"))
                }
                Text("历史含上次同步的本机编辑稿，仅存于本机，未单独加密。不保存附件或已锁定的正文。原件加锁或删除后，旧版本仍可查看。")
                    .font(AppTypography.detail)
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            HistorySearchField(searchText: $searchText, loading: loading)
            if let warning = message.map(localized) ?? store.history?.failure {
                SettingsWarning(message: warning)
            }
            if completed?.query == current.query, !groups.isEmpty || message == nil {
                if groups.isEmpty {
                    if current.query.isEmpty {
                        ContentUnavailableView("暂无历史版本", systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity)
                    } else {
                        ContentUnavailableView("没有匹配的版本", systemImage: "magnifyingglass")
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    results.disabled(loading)
                }
            }
        }
        .onChange(of: current.query) {
            limit = 40
            versionLimits.removeAll()
        }
        .task(id: current) { await reload(current) }
        .sheet(item: $selected, onDismiss: { refresh += 1 }) { entry in
            HistoryPreview(entry: entry).environment(store)
        }
        .alert("清空本机所有工作区的历史版本？", isPresented: $confirmingClear) {
            Button("取消", role: .cancel) {}
            Button("清空历史", role: .destructive) {
                Task {
                    do {
                        try await store.history?.clearSavedVersions()
                        refresh += 1
                    } catch { message = "无法清理本机历史。" }
                }
            }
        } message: {
            Text(localizedWarning("**清空后无法恢复历史版本**。未确认草稿和 Apple 备忘录中的原件会保留。"))
        }
    }

    private var results: some View {
        LazyVStack(spacing: 10) {
            ForEach(groups.prefix(limit), id: \.id) { group in
                HistoryGroupCard(group: group, term: request.query,
                                 versionLimit: $versionLimits[group.id]) { selected = $0 }
            }
            if groups.count > limit {
                Button("显示更多便签") { limit += 40 }
            }
        }
    }

    private func reload(_ current: Request) async {
        do {
            if !current.query.isEmpty, completed?.query != current.query {
                try await Task.sleep(for: .milliseconds(200))
            }
            let page = try await store.history?.archive.groups(matching: current.query, limit: current.limit + 1) ?? []
            let clearable = current.query.isEmpty ? try await store.history?.archive.hasSavedVersions() ?? false : false
            guard !Task.isCancelled, current == request else { return }
            hasSavedVersions = clearable
            groups = page
            if !versionLimits.isEmpty {
                let expandable = Set(page.lazy.filter { $0.versions.count > 1 }.map(\.id))
                versionLimits = versionLimits.filter { expandable.contains($0.key) }
            }
            if current.query.isEmpty { store.history?.acknowledgeRecoveryList() }
            completed = current
            message = nil
        } catch {
            guard !Task.isCancelled, current == request else { return }
            groups = []
            hasSavedVersions = false
            completed = current
            message = "读取本机历史失败，原有文件已保留。"
        }
    }
}

/// Local access remains available if the original folder no longer exists.
private struct DetachedConflictCard: View {
    @Environment(WorkspaceStore.self) private var store
    @State private var reviewed: ConflictedNoteDraft?
    @State private var busy = false
    @State private var copied = false
    @State private var message: LocalizedStringResource?
    let draft: ConflictedNoteDraft
    let onOpen: (NoteID) -> Void

    var body: some View {
        let folder = store.folders.first { $0.id == draft.sourceFolderID }
        let text = draft.localPlainText.isEmpty ? AppleNotesHTMLCodec.historyText(in: draft.localHTMLBody).text : draft.localPlainText
        SettingsSectionCardView(localized("未同步草稿")) {
            SettingsRow(draft.title.isEmpty ? localized("无标题") : draft.title,
                        detail: folder?.displayName ?? localized("原工作区不可用")) {
                if let folder, folder.id != store.activeFolderID {
                    Button("切回并打开") {
                        busy = true
                        message = nil
                        Task {
                            defer { busy = false }
                            await store.switchWorkspace(to: folder.id)
                            guard store.activeFolderID == folder.id, store.note(for: draft.noteID) != nil else {
                                message = "未能打开原便签，草稿仍保留在本机。"
                                return
                            }
                            onOpen(draft.noteID)
                        }
                    }
                    .disabled(store.isSwitchingWorkspace || store.permissionState != .authorized)
                }
            }
            ScrollView {
                Text(verbatim: text)
                    .font(.body).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            if let message { SettingsWarning(message: localized(message)) }
            HStack {
                Button {
                    let board = NSPasteboard.general
                    board.prepareForNewContents(with: .currentHostOnly)
                    copied = board.setString(text, forType: .string)
                    message = copied ? nil : "复制失败，请重试。"
                } label: {
                    Label(copied ? localized("已复制") : localized("复制全文"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text.isEmpty)
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = false
                }
                .onChange(of: text) { copied = false }
                Spacer()
                Button("仅保留历史…") { reviewed = draft }
                    .disabled(store.isSwitchingWorkspace)
            }
        }
        .disabled(busy)
        .alert("仅在本机历史中保留这份草稿？",
               isPresented: Binding(get: { reviewed != nil }, set: { if !$0 { reviewed = nil } }),
               presenting: reviewed) { snapshot in
            Button("取消", role: .cancel) {}
            Button("仅保留历史") {
                busy = true
                message = nil
                Task {
                    defer { busy = false }
                    do {
                        try await store.dismissDetachedConflict(snapshot)
                    } catch is CancellationError {
                        message = "操作已取消，请稍后重试。"
                    } catch is NoteBackendError {
                        message = "草稿已更新，请重新确认。"
                    } catch {
                        message = "未能保存到本机历史，草稿已保留。"
                    }
                }
            }
        } message: { _ in
            Text(localizedWarning("Apple 备忘录中的原件不会改变，退出时不再提醒。**清空历史也会删除这份草稿**。"))
        }
    }
}

private struct HistoryGroupCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: HistoryGroup
    let term: String
    @Binding var versionLimit: Int?
    let preview: (HistoryEntry) -> Void

    private static let batch = 6
    private var multiple: Bool { group.versions.count > 1 }
    private var expanded: Bool { multiple && versionLimit != nil }
    private var hasDraft: Bool { group.versions.first?.kind == .draft }

    // A recovery draft stays first in the list even after a later edit renamed the note.
    private var latest: HistoryEntry? {
        guard hasDraft else { return group.versions.first }
        return group.versions.max { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    var body: some View {
        if let latest {
            VStack(spacing: 0) {
                Button {
                    if multiple {
                        show(expanded ? nil : Self.batch)
                    } else {
                        preview(latest)
                    }
                } label: {
                    header(latest)
                }
                .buttonStyle(StickyTactileButtonStyle())
                .accessibilityHint(multiple
                    ? (expanded ? localized("收起版本") : localized("展开版本"))
                    : localized("预览此版本"))
                if expanded, let versionLimit {
                    versions(latest, limit: versionLimit)
                        .transition(.opacity)
                }
            }
            .background { SettingsCardBackground() }
        }
    }

    private func show(_ count: Int?) {
        withAnimation(reduceMotion ? nil : PaperMotion.ink) { versionLimit = count }
    }

    private func header(_ entry: HistoryEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: hasDraft ? "pencil.line" : (multiple ? "doc.on.doc" : "doc.text"))
                .foregroundStyle(hasDraft ? Color.accentColor : .secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    highlighted(entry.title.isEmpty ? localized("无标题便签") : entry.title)
                        .font(AppTypography.section).lineLimit(1)
                        .help(entry.title)
                    // An older recovery draft can be hidden behind a newer title.
                    if hasDraft, entry.kind != .draft, !expanded {
                        Text("有未确认草稿")
                            .font(AppTypography.metadata)
                            .fixedSize()
                            .padding(.vertical, 2)
                            .padding(.horizontal, 6)
                            .background(.orange.opacity(0.17), in: .capsule)
                    }
                }
                if !expanded {
                    if !entry.snippet.isEmpty {
                        highlighted(entry.snippet).font(AppTypography.detail)
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    metadata(entry)
                }
            }
            Spacer(minLength: 0)
            if multiple {
                Text(!term.isEmpty
                     ? localized("匹配 \(group.versions.count) 版")
                     : localized("\(group.versions.count) 版"))
                    .font(AppTypography.detail.weight(.medium)).monospacedDigit()
                    .foregroundStyle(.secondary).fixedSize()
            }
            Image(systemName: "chevron.right")
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .accessibilityHidden(true)
        }
        .padding(14)
        .contentShape(.rect)
    }

    private func versions(_ latest: HistoryEntry, limit: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(group.versions.prefix(limit)) { entry in
                Divider()
                Button { preview(entry) } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            metadata(entry)
                            if entry.title != latest.title || !entry.snippet.isEmpty {
                                highlighted([entry.title == latest.title ? "" : entry.title, entry.snippet]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(AppTypography.control)
                                    .lineLimit(term.isEmpty ? 1 : 2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 11)
                    .contentShape(.rect)
                }
                .buttonStyle(StickyTactileButtonStyle())
                .accessibilityHint("预览此版本")
            }
            if group.versions.count > Self.batch {
                Divider()
                HStack {
                    if group.versions.count > limit {
                        Button("显示更多版本") { show(limit + Self.batch) }
                    }
                    Spacer()
                    Button("收起版本") { show(nil) }
                }
                .buttonStyle(.link)
                .font(AppTypography.detail)
                .padding(.vertical, 12)
            }
        }
        .padding(.leading, 50)
        .padding(.trailing, 14)
    }

    private func highlighted(_ text: String) -> Text {
        guard let label = HistorySearchLabel.match(in: text, term: term) else { return Text(verbatim: text) }
        return Text(label)
    }

    private func metadata(_ entry: HistoryEntry) -> some View {
        HStack(spacing: 8) {
            HistoryKindLabel(kind: entry.kind)
            Text(verbatim: entry.timestamp).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(AppTypography.detail)
    }
}

struct HistorySearchField: View {
    @Binding var searchText: String
    let loading: Bool
    var onExit: (() -> Void)?
    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(onExit == nil ? localized("搜索标题或正文") : localized("搜索此便签的历史版本"), text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .autocorrectionDisabled()
                .onExitCommand {
                    if !searchText.isEmpty {
                        searchText = ""
                    } else {
                        searchFocused = false
                        onExit?()
                    }
                }
            if loading {
                ProgressView().controlSize(.small).accessibilityLabel("正在读取历史版本")
            }
            if !searchText.isEmpty {
                Button("清空搜索", systemImage: "xmark.circle.fill") {
                    searchText = ""
                    searchFocused = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("清空搜索")
            }
        }
        .font(AppTypography.control)
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background { SettingsCardBackground() }
        .overlay {
            if searchFocused {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { if onExit != nil { searchFocused = true } }
    }
}

struct HistoryPreview: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @State private var version: HistoryBody?
    @State private var text = ""
    @State private var display = ""
    @State private var busy = false
    @State private var restored = false
    @State private var restoreRisk: NoteProtectionReason?
    @State private var confirmingCopy = false
    @State private var confirmRemove = false
    @State private var status: LocalizedStringResource?
    let entry: HistoryEntry
    var onBack: (() -> Void)?

    private func saveCopy() {
        guard let version, let folder = store.activeFolderID else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                guard store.activeFolderID == folder else { throw CancellationError() }
                let title = AppleNotesHTMLCodec.extractTitleAndSnippet(from: text).title
                let copy = try await store.createNote(title: title, htmlBody: version.restoreHTML, plainText: text)
                restored = true
                status = copy.uiState.quoteLayout == nil
                    ? "已另存为新便签，原件未修改。"
                    : "正文已另存，引用样式仅在本机显示。"
            } catch { status = "无法确认是否已另存，请检查 Apple 备忘录。历史版本已保留。" }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if let onBack {
                    Button(action: onBack) {
                        Label("返回历史版本", systemImage: "chevron.left")
                            .labelStyle(.iconOnly)
                            .frame(width: 24, height: 24)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("返回历史版本")
                    .disabled(busy)
                }
                Text(entry.kind.displayName).font(AppTypography.section)
                Spacer()
                Text(verbatim: entry.timestamp)
                    .font(AppTypography.detail).monospacedDigit().foregroundStyle(.secondary)
            }
            ScrollView {
                Text(verbatim: display)
                    .font(.body).lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            .background { SettingsCardBackground() }
            VStack(alignment: .leading, spacing: 3) {
                if let folder = store.activeFolder, store.canCreateNote, !restored {
                    HStack(spacing: 5) {
                        Text("另存到").foregroundStyle(.secondary).fixedSize()
                        Text(verbatim: folder.displayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.displayName)
                    }
                    .accessibilityElement(children: .combine)
                }
                Text(status.map(localized) ?? (store.canCreateNote
                    ? localized("保留原件和历史版本。")
                    : localized("连接工作区后可另存为新便签。")))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(AppTypography.detail)
            HStack {
                if onBack == nil {
                    Button("移除此版本…", role: .destructive) { confirmRemove = true }
                }
                Spacer()
                Button("复制正文") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.prepareForNewContents(with: .currentHostOnly)
                    status = pasteboard.setString(text, forType: .string)
                        ? "已复制正文。" : "复制失败。"
                }
                .disabled(text.isEmpty)
                Button("另存为新便签") {
                    if restoreRisk != nil { confirmingCopy = true }
                    else { saveCopy() }
                }
                .disabled(restored || version == nil || !store.canCreateNote)
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .disabled(busy)
        }
        .padding(onBack == nil ? 22 : 16)
        .frame(width: onBack == nil ? 540 : nil, height: onBack == nil ? 390 : nil)
        .background(scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.975))
        .interactiveDismissDisabled(busy)
        .task {
            do {
                guard let preview = try await store.history?.archive.preview(for: entry.id) else { return }
                guard !Task.isCancelled else { return }
                restoreRisk = ContentSafetyInspector().inspectHTML(preview.body.html, purpose: .review).protectionReason
                version = preview.body
                text = preview.text
                display = preview.display
            } catch {
                if !Task.isCancelled { status = "暂时无法读取该版本，请关闭后刷新。" }
            }
        }
        .alert("确认另存为新便签？", isPresented: $confirmingCopy) {
            Button("取消", role: .cancel) {}
            Button("继续另存", action: saveCopy)
        } message: {
            if let risk = restoreRisk {
                Text(risk.formattedSummary + AttributedString("\n" + localized("保留原件和历史版本。")))
            }
        }
        .alert("移除此历史版本？", isPresented: $confirmRemove) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard !busy, let history = store.history else { return }
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await history.remove(entry)
                        dismiss()
                    } catch { status = "移除失败，请稍后重试。" }
                }
            }
        } message: {
            Text(entry.kind == .draft
                 ? localizedWarning("这可能是草稿的唯一副本，**移除后无法恢复**。")
                 : localizedWarning("**移除后无法恢复此版本**。Apple 备忘录中的原件不会改变。"))
        }
    }
}
