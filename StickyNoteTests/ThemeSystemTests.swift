import AppKit
import Foundation
import SwiftUI
import Testing
@testable import StickyNote

@Suite("Theme System")
struct ThemeSystemTests {
    @Test("Long workspace names leave room for the history body and connection actions", .deckDisplay)
    @MainActor
    func longAuxiliaryLabels() async throws {
        _ = NSApplication.shared
        let name = String(repeating: "会议纪要 April 2026 ", count: 45)
        let folder = NoteFolder(id: MockNoteBackend.sampleWorkspaceFolderID, name: name,
                                accountName: "本机测试", isDefault: true, noteCount: 1)
        let backend = MockNoteBackend(folders: [folder])
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let entry = HistoryEntry(id: 1, date: .now, kind: .original, title: "预览", snippet: "", note: "sample")
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        for scheme in [ColorScheme.light, .dark] {
            let view = NSHostingView(rootView: HistoryPreview(entry: entry, onBack: {})
                .frame(width: 348, height: 364)
                .environment(store).environment(\.colorScheme, scheme))
            view.frame = CGRect(x: 0, y: 0, width: 348, height: 364)
            view.layoutSubtreeIfNeeded()
            let body = try #require(scrollView(in: view))
            #expect(body.frame.height > view.bounds.height / 2)
        }
        await backend.setPermissionState(.unavailable(name))
        await store.refreshPermission()
        let welcome = NSHostingView(rootView: PermissionOnboardingView(
            requestState: PermissionRequestState(), onAuthorizeAndConnect: {},
            onOpenAutomationSettings: {}, onDismiss: {}).environment(store).environment(ThemeManager()))
        #expect(welcome.fittingSize.height < 500)
    }

    @Test("History previews restore list markers only for matching text and preserve the clipboard source")
    func historyPreviewLists() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = HistoryArchive(directory: directory)
        let numbered = "<ol>\n<li>2. 甲&gt;</li>\n<li>乙<br></li>\n</ol>\n"
        let original = HistoryBody(numbered, "2. 甲\u{2028}>;\n乙\n")
        try await history.save(original, for: NoteID("test"), kind: .original)
        let entry = try #require(try await history.entries().first)
        let preview = try await history.preview(for: entry.id)
        #expect(preview.display == "1. 2. 甲\u{2028}>;\n2. 乙\n")
        #expect(preview.text.utf8.elementsEqual(original.text.utf8))
        #expect(preview.body.exactlyMatches(original))
        let html = "<div>标题<br></div>\n<ul>\n<li>• 甲<br></li>\n<li><br></li>\n</ul>\n"
        let text = "标题\n• 甲\n\n"
        #expect(AppleNotesHTMLCodec.historyPreview(in: html, plainText: text) == "标题\n• • 甲\n• \n")
        for raw in ["标题\n• • 甲\n• \n", "标题\n• 乙\n\n", "标题\n• 甲\n缺失\n", ""] {
            #expect(AppleNotesHTMLCodec.historyPreview(in: html, plainText: raw) == raw)
        }
    }

    @Test("Long history titles and renamed versions keep the search hit in view")
    @MainActor
    func historyHitContext() throws {
        let prefix = String(repeating: "项目", count: 35) + " · 👩🏻‍💻"
        let term = "Cafe\u{301}"
        let row = prefix + term + " 32 MB，查看新版本"
        let label = try #require(HistorySearchLabel.match(in: row, term: "cafe"))
        #expect(String(label.characters) == String(prefix.prefix(4)) + "…" + prefix.suffix(6) + term + " 32 MB，查看新版本")
        let hit = try #require(label.range(of: term))
        #expect(label[hit].swiftUI.backgroundColor != nil)
        #expect(label[..<hit.lowerBound].swiftUI.backgroundColor == nil)
        #expect(label[hit.upperBound...].swiftUI.backgroundColor == nil)
        #expect(HistorySearchLabel.match(in: row, term: "未命中") == nil)
        #expect(HistorySearchLabel.match(in: row, term: "") == nil)
        let short = try #require(HistorySearchLabel.match(in: "版本１２", term: "12"))
        #expect(String(short.characters) == "版本１２")
    }

    @Test("A visible pin exposes steel before and after its point seats in the paper")
    func pinShaftAndContact() {
        let raised = PaperPinPose(insertion: 0.2)
        let contact = PaperPinPose(insertion: 0.4)
        let seated = PaperPinPose(insertion: 1)
        #expect(raised.opacity == 1 && raised.lift > 0)
        #expect(contact.lift == 0 && contact.shaft == raised.shaft)
        #expect(seated.shaft >= 3 && seated.shaft < contact.shaft / 2)
        #expect((18...27).contains(seated.angle) && seated.angle < contact.angle)
        var previous = contact
        for i in 41...100 {
            let pose = PaperPinPose(insertion: CGFloat(i) / 100)
            #expect(pose.lift == 0 && pose.contact == 1)
            #expect(pose.shaft <= previous.shaft && pose.shaft >= seated.shaft)
            previous = pose
        }
        #expect(PaperPinPose(insertion: 0).opacity == 0)
    }

    @Test("Withdrawing a pin restores the outline gradually without a blank or two strong silhouettes")
    func pinButtonWithdrawal() {
        var previous = PinButtonPose(progress: 1)
        #expect(previous.insertion == 1 && previous.outline == 0)
        for frame in 1...25 {
            let pose = PinButtonPose(progress: 1 - CGFloat(frame) / 25)
            let enamel = PaperPinPose(insertion: pose.insertion).opacity
            #expect(pose.insertion <= previous.insertion)
            #expect(pose.outline >= previous.outline && pose.outline - previous.outline < 0.15)
            #expect(enamel + pose.outline > 0.4)
            #expect(min(enamel, pose.outline) < 0.3)
            previous = pose
        }
        #expect(previous.insertion == 0 && previous.outline == 1)
    }

    @Test("A vertical outline follows the toolbar while the horizontal title keeps its own axis")
    func outlinePinAlignment() {
        for scale in [0.7, 0.85, 1, 1.25, 1.5, 1.8] {
            let side = PinButtonLayout(scale: scale, horizontal: false)
            let bottom = PinButtonLayout(scale: scale, horizontal: true)
            let axis = NoteEditorHeaderView.controlsHeight / 2
            #expect(abs(side.strip / 2 + side.hoverOffset - axis) < 0.01)
            #expect(side.outlineOffset > side.hoverOffset)
            #expect(axis + side.size * 0.63 <= side.height)
            #expect(side.strip == DeckPaperFormat.editor.stripThickness(scale))
            #expect(bottom.height == bottom.strip && bottom.outlineOffset == 0 && bottom.hoverOffset == 0)
        }
    }

    @Test("The title axis sits between the collar and the tilted cap, closer to the collar")
    func pinOpticalAlignment() {
        let seated = PaperPinPose(insertion: 1)
        let tip = PaperPinPose.punctureOffset
        let tilt = sin(seated.angle * .pi / 180)
        let collarX = tip.x + (PaperPinPose.collarRadius + seated.shaft) * tilt
        let capX = collarX + PaperPinPose.neckHeight * tilt
        #expect(tip.x < collarX && collarX < 0)
        #expect(capX > -collarX && capX < 3)
    }

    @Test("The bottom pin rises into alignment before contact and stays anchored through impact")
    func horizontalPinAlignment() {
        let original = PaperPinPose.punctureOffset
        let seated = PaperPinPose(insertion: 1).puncture(forHorizontalTitle: true)
        #expect(seated.x == original.x && seated.y < original.y)
        var previousY = original.y
        for step in 0...100 {
            let pose = PaperPinPose(insertion: CGFloat(step) / 100)
            #expect(pose.puncture(forHorizontalTitle: false) == original)
            let tip = pose.puncture(forHorizontalTitle: true)
            #expect(tip.y <= previousY && previousY - tip.y < 0.1)
            if step >= 40 { #expect(tip == seated) }
            previousY = tip.y
        }
    }

    @Test("A detached tab folds beside the seam, clear of the pin and the outside edge")
    func detachedTabFold() {
        for scale: CGFloat in [0.7, 1, 1.8] {
            let thickness = DeckPaperFormat.tab.stripThickness(scale)
            for edge in DeckEdge.allCases {
                let size = edge == .bottom
                    ? CGSize(width: DeckGeometry.bottomTabStep * scale, height: thickness)
                    : CGSize(width: thickness, height: DeckGeometry.tabStep * scale)
                var previous: CGFloat = 0
                for amount: CGFloat in [0, 0.2, 0.5, 1] {
                    let paths = TabCorner(edge: edge, scale: scale, amount: amount).paths(in: size)
                    if amount == 0 {
                        #expect(paths.flap.isEmpty && paths.back.isEmpty)
                        continue
                    }
                    let rect = paths.flap.boundingRect.union(paths.back.boundingRect)
                    let depth = edge == .bottom ? rect.height : rect.width
                    let pinRadius = DeckTabSpineView.pinSize(scale) / 2
                    #expect(depth > previous && depth + pinRadius <= thickness / 2 + scale + 0.001)
                    previous = depth
                    switch edge {
                    case .left: #expect(rect.minX == 0 && rect.minY == 0)
                    case .right: #expect(abs(rect.maxX - thickness) < 0.001 && rect.minY == 0)
                    case .bottom: #expect(abs(rect.maxY - thickness) < 0.001 && rect.minX == 0)
                    }
                }
            }
        }
    }

    @Test("Side tabs keep six distinct paper colors and readable ink in both appearances")
    @MainActor
    func deckPaperContrast() {
        let manager = ThemeManager()
        for scheme: ColorScheme in [.light, .dark] {
            var colors = Set<ColorToken>()
            for color in NoteColor.allCases {
                let paper = manager.deckPaper(for: color, scheme: scheme)
                colors.insert(paper.headerFill)
                #expect(paper.surfaceFill != paper.headerFill)
                for fill in [paper.surfaceFill, paper.headerFill] {
                    #expect(fill.alpha == 1)
                    #expect(Self.contrastRatio(foreground: paper.primaryText, background: fill) >= 7.0)
                    #expect(Self.contrastRatio(foreground: paper.secondaryText, background: fill) >= 4.5)
                }
            }
            #expect(colors.count == NoteColor.allCases.count)
        }
    }

    @Test("Find distinguishes active and other matches without losing text contrast on any paper")
    @MainActor
    func deckFindContrast() throws {
        let manager = ThemeManager()
        let white = ColorToken(red: 1, green: 1, blue: 1)
        for scheme: ColorScheme in [.light, .dark] {
            for color in NoteColor.allCases {
                let paper = manager.deckPaper(for: color, scheme: scheme, expanded: true)
                let other = try #require(paper.findMatchFill)
                for fill in [paper.primaryText, other] {
                    #expect(Self.contrastRatio(foreground: fill, background: paper.surfaceFill) >= 3)
                    #expect(Self.contrastRatio(foreground: white, background: fill) >= 4.5)
                }
                #expect(Self.contrastRatio(foreground: paper.primaryText, background: other) >= 2)
            }
        }
    }

    @Test("Find keeps the current match outlined under a selection and leaves stored styles intact")
    @MainActor
    func deckFindSelection() throws {
        let paper = ThemeManager().deckPaper(for: .yellow, scheme: .light, expanded: true)
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 320, height: 170))
        view.typography = NoteTypography(tokens: paper, baseFontSize: 15)
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let data = NSMutableAttributedString(string: "清单 和 清单", attributes: view.typography.attributes())
        let first = NSRange(location: 0, length: 2)
        data.addAttribute(.link, value: "https://example.org", range: first)
        coordinator.installDocument(data, in: view, for: NoteID("mock://find"), version: 1)
        let original = NSAttributedString(attributedString: storage)
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        func color(_ key: NSAttributedString.Key, at offset: Int) -> NSColor? {
            var result: NSColor?
            let start = content.documentRange.location
            layout.enumerateRenderingAttributes(from: start, reverse: false) { _, attrs, range in
                if content.offset(from: start, to: range.location) > offset { return false }
                if content.offset(from: start, to: range.endLocation) > offset { result = attrs[key] as? NSColor }
                return true
            }
            return result
        }
        view.setSelectedRange(first)
        let originalSubviews = view.subviews
        coordinator.updateFindHighlights(query: "清单", activeMatchIndex: 0, scrollToActiveMatch: false)
        let outline = try #require(view.subviews.first { !originalSubviews.contains($0) })
        #expect(view.bounds.contains(outline.frame))
        #expect(outline.hitTest(.zero) == nil)
        #expect(coordinator.outlinedMatch(in: layout)?.location.compare(content.documentRange.location) == .orderedSame)
        #expect(color(.foregroundColor, at: 0) == nil)
        #expect(color(.backgroundColor, at: 0) == paper.primaryText.nsColor)
        #expect(color(.backgroundColor, at: 5) == paper.findMatchFill?.nsColor)
        #expect(color(.foregroundColor, at: 5) == .white)
        view.setSelectedRange(NSRange(location: 1, length: 1))
        coordinator.updateFindHighlights(query: "清单", activeMatchIndex: 1, scrollToActiveMatch: false)
        #expect(color(.foregroundColor, at: 0) == .white)
        #expect(color(.foregroundColor, at: 1) == nil)
        #expect(color(.backgroundColor, at: 5) == paper.primaryText.nsColor)
        #expect(storage.isEqual(to: original))
        coordinator.updateFindHighlights(query: "", activeMatchIndex: 0)
        #expect(coordinator.outlinedMatch(in: layout) == nil)
        #expect(outline.superview == nil)
        #expect(color(.foregroundColor, at: 5) == nil)
        #expect(color(.backgroundColor, at: 5) == nil)
        #expect(view.selectedRange() == NSRange(location: 1, length: 1))
        #expect(storage.isEqual(to: original))
    }

    @Test("Unfolding preserves the paper spine and ink while lightening the writing area")
    @MainActor
    func deckPaperContinuity() {
        let manager = ThemeManager()
        for scheme: ColorScheme in [.light, .dark] {
            for color in NoteColor.allCases {
                let tab = manager.deckPaper(for: color, scheme: scheme)
                let editor = manager.deckPaper(for: color, scheme: scheme, expanded: true)
                #expect(Self.contrastRatio(foreground: editor.formatWarning, background: editor.surfaceFill) >= 4.5)
                #expect(Self.contrastRatio(foreground: editor.accent, background: editor.surfaceFill) >= 4.5)
                #expect(tab.headerFill == editor.headerFill)
                #expect(tab.dashedDivider == editor.dashedDivider)
                #expect(tab.primaryText == editor.primaryText)
                #expect(Self.relativeLuminance(editor.surfaceFill) > Self.relativeLuminance(tab.surfaceFill))
                #expect(Self.contrastRatio(foreground: editor.secondaryText, background: editor.surfaceFill) >= 4.5)
            }
        }
    }

    @Test("PaperTheme provides distinct tactile paper surfaces, header/bottom shading, and WCAG contrast in Light and Dark")
    func paperThemeCoverageAndContrast() {
        let theme = PaperTheme()

        for isDark in [false, true] {
            var surfaceFills = Set<ColorToken>()

            for noteColor in NoteColor.allCases {
                let tokens = theme.surfaceTokens(for: noteColor, isDarkAppearance: isDark)
                #expect(Self.contrastRatio(foreground: tokens.formatWarning, background: tokens.surfaceFill) >= 4.5)
                #expect(tokens.surfaceFill.alpha == 1.0)
                #expect(tokens.headerFill.alpha == 1.0)
                #expect(tokens.border.alpha == 1.0)
                #expect(tokens.headerFill != tokens.surfaceFill)
                #expect(tokens.shadowOpacity > 0)
                surfaceFills.insert(tokens.surfaceFill)

                // Both the paper and the coloured index can carry text.
                for fill in [tokens.surfaceFill, tokens.headerFill] {
                    #expect(Self.contrastRatio(foreground: tokens.primaryText, background: fill) >= 7.0)
                    #expect(Self.contrastRatio(foreground: tokens.secondaryText, background: fill) >= 4.5)
                }
            }

            #expect(surfaceFills.count == NoteColor.allCases.count)
        }
    }

    @Test("ThemeManager resolves tactile PaperTheme tokens across appearances")
    @MainActor
    func themeManagerTokenResolution() {
        let manager = ThemeManager()
        let lightYellow = manager.tokens(for: .yellow, colorScheme: .light)
        let darkYellow = manager.tokens(for: .yellow, colorScheme: .dark)

        #expect(lightYellow.surfaceFill != darkYellow.surfaceFill)
        #expect(lightYellow.primaryText != darkYellow.primaryText)
        #expect(lightYellow.headerFill != lightYellow.surfaceFill)
    }

    @Test("ColorToken bridges accurately to NSColor in sRGB")
    func colorTokenPlatformBridge() {
        let token = ColorToken(r255: 255, g255: 204, b255: 64, alpha: 0.5)
        let nsColor = token.nsColor.usingColorSpace(.sRGB)

        #expect(nsColor != nil)
        if let nsColor {
            #expect(abs(nsColor.redComponent - 1.0) < 0.005)
            #expect(abs(nsColor.greenComponent - (204.0 / 255.0)) < 0.005)
            #expect(abs(nsColor.blueComponent - (64.0 / 255.0)) < 0.005)
            #expect(abs(nsColor.alphaComponent - 0.5) < 0.005)
        }
    }

    // MARK: - WCAG 2.1 Contrast Helper

    private static func relativeLuminance(_ token: ColorToken) -> Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(token.red)
            + 0.7152 * linearize(token.green)
            + 0.0722 * linearize(token.blue)
    }

    private static func contrastRatio(foreground: ColorToken, background: ColorToken) -> Double {
        let l1 = relativeLuminance(foreground)
        let l2 = relativeLuminance(background)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
