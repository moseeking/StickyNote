import SwiftUI

/// Keep the version browser attached to its own editor, including nonactivating panels.
struct NoteHistoryButton: View {
    @Environment(\.deckPaperScheme) private var paperScheme
    @Environment(\.colorScheme) private var scheme
    @Environment(DeckStateMachine.self) private var deck: DeckStateMachine?
    @State private var showing = false
    let noteID: NoteID
    let tokens: ThemeSurfaceTokens

    var body: some View {
        EditorToolbarIconButton(title: localized("历史版本"), systemImage: "clock.arrow.circlepath", tokens: tokens,
                                isActive: showing, help: localized("查看这张便签的历史版本")) {
            showing.toggle()
        }
        // Isolate the clock symbol's ink from the paper's compositing group.
        .drawingGroup()
        .popover(isPresented: $showing) {
            NoteHistoryPopover(noteID: noteID)
                .environment(\.colorScheme, paperScheme ?? scheme)
        }
        .onChange(of: showing) { _, open in deck?.setPresented(.history, open, for: noteID) }
        .onDisappear { deck?.setPresented(.history, false, for: noteID) }
    }
}

struct NoteHistoryPopover: View {
    let noteID: NoteID
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var entries: [HistoryEntry] = []
    @State private var selected: HistoryEntry?
    @State private var failed = false
    @State private var loaded: Request?
    @State private var retry = 0

    private struct Request: Equatable {
        let id: NoteID
        let term: String
        let revision: Int
        let retry: Int
    }

    private var request: Request {
        Request(id: noteID, term: query.trimmingCharacters(in: .whitespacesAndNewlines),
                revision: store.history?.revision ?? 0, retry: retry)
    }

    var body: some View {
        let current = request
        Group {
            if let selected, selected.note == noteID.rawValue {
                HistoryPreview(entry: selected) { self.selected = nil }
            } else {
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Text("历史版本").font(AppTypography.section)
                        if loaded == current, !entries.isEmpty {
                            Text("\(entries.count) 版").monospacedDigit()
                                .font(AppTypography.detail).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { dismiss() } label: {
                            Label("关闭历史版本", systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                                .frame(width: 24, height: 24)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("关闭历史版本")
                    }
                    HistorySearchField(searchText: $query, loading: loaded != current) { dismiss() }
                    if loaded?.term != current.term || loaded?.id != noteID {
                        Spacer()
                    } else if failed {
                        VStack(spacing: 10) {
                            SettingsWarning(message: localized("暂时无法读取本机历史。"))
                            Button("重新读取") { retry += 1 }
                        }
                        .frame(maxHeight: .infinity)
                    } else if entries.isEmpty {
                        emptyState(searching: !current.term.isEmpty)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(entries) { item in
                                    if item.id != entries.first?.id { Divider() }
                                    version(item, term: current.term)
                                }
                            }
                            .padding(.horizontal, 12)
                        }
                        .background { SettingsCardBackground() }
                        .clipShape(.rect(cornerRadius: 15))
                        .id(current.term)
                    }
                }
                .padding(16)
                .task(id: current) { await load(current) }
            }
        }
        .frame(width: 348, height: 364)
    }

    private func emptyState(searching: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: searching ? "magnifyingglass" : "clock.arrow.circlepath")
                .font(.title2).foregroundStyle(.secondary)
            Text(searching ? localized("没有匹配的版本") : localized("这张便签暂无历史"))
                .font(AppTypography.control.weight(.medium))
            Text(searching ? localized("试试其他关键词，或清空搜索。") : localized("这里会保留写入前的原文和未同步的草稿。"))
                .font(AppTypography.detail).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func version(_ entry: HistoryEntry, term: String) -> some View {
        Button { selected = entry } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        HistoryKindLabel(kind: entry.kind)
                        Spacer(minLength: 4)
                        Text(verbatim: entry.timestamp).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(AppTypography.detail)
                    let excerpt = [entry.title, entry.snippet].filter { !$0.isEmpty }.joined(separator: " · ")
                    Group {
                        if let match = HistorySearchLabel.match(in: excerpt, term: term, context: 22) {
                            Text(match)
                        } else {
                            Text(verbatim: AppTypography.previewText(excerpt))
                        }
                    }
                    .font(AppTypography.control)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .lineSpacing(2)
                }
                Image(systemName: "chevron.right").font(AppTypography.metadata)
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.vertical, 11)
            .contentShape(.rect)
        }
        .buttonStyle(StickyTactileButtonStyle())
        .accessibilityHint("预览此版本")
    }

    private func load(_ current: Request) async {
        do {
            if !current.term.isEmpty, current.term != loaded?.term {
                try await Task.sleep(for: .milliseconds(160))
            }
            guard let archive = store.history?.archive else { throw HistoryError.unavailable }
            let versions = try await archive.search(current.term, limit: .max, for: current.id)
            guard !Task.isCancelled, current == request else { return }
            entries = versions
            failed = false
        } catch {
            guard !Task.isCancelled, current == request else { return }
            failed = true
        }
        loaded = current
    }
}
