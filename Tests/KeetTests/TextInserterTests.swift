import AppKit
import Testing
@testable import Keet

@MainActor
struct TextInserterTests {
    @Test func changedDestinationsFallBackToTheCard() {
        for target in [TextInserter.Target.unknown, .editable(needsLeadingSpace: true)] {
            #expect(TextInserter.validated(target, expected: 12, frontmost: 12, secure: false) == target)
            #expect(TextInserter.validated(target, expected: 12, frontmost: 13, secure: false) == .notEditable)
            #expect(TextInserter.validated(target, expected: 12, frontmost: nil, secure: false) == .notEditable)
        }
    }

    /// T3 and Chrome can hold secure input long after a password field was used. A field
    /// already read as an ordinary text box still gets the text; an unreadable one doesn't.
    @Test func leftoverSecureInputBlocksOnlyUnreadableFields() {
        for target in [TextInserter.Target.editable(needsLeadingSpace: true), .editable(needsLeadingSpace: false), .notEditable] {
            #expect(TextInserter.validated(target, expected: 12, frontmost: 12, secure: true) == target)
        }
        #expect(TextInserter.validated(.unknown, expected: 12, frontmost: 12, secure: true) == .notEditable)
    }

    @Test func quitDuringPasteRestoresClipboardImmediatelyAndOnlyOnce() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Before", forType: .string)
        let inserter = TextInserter(pasteboard: board, postPaste: {})
        inserter.paste("שלום")
        inserter.restoreClipboard()
        #expect(board.string(forType: .string) == "Before")
        let restored = board.changeCount
        inserter.restoreClipboard()
        #expect(board.changeCount == restored)
    }

    @Test func overlappingPastesRestoreTheOriginalClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        let binary = Data([0, 1, 2, 255])
        let custom = NSPasteboard.PasteboardType("agency.ziplyne.keet.test")
        item.setString("Original clipboard", forType: .string)
        item.setData(binary, forType: custom)
        board.writeObjects([item])
        var pasteEvents = 0
        let inserter = TextInserter(pasteboard: board, postPaste: { pasteEvents += 1 })
        inserter.paste("First dictation")
        inserter.paste("Second dictation")
        #expect(board.string(forType: .string) == "Second dictation")
        #expect(pasteEvents == 2)
        try await Task.sleep(for: .milliseconds(650))
        #expect(board.string(forType: .string) == "Original clipboard")
        #expect(board.data(forType: custom) == binary)
    }

    @Test func aNewCopyDuringPasteIsPreserved() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original", forType: .string)
        let inserter = TextInserter(pasteboard: board, postPaste: {})
        inserter.paste("Dictation")
        board.clearContents()
        board.setString("Something copied by the user", forType: .string)
        try await Task.sleep(for: .milliseconds(650))
        #expect(board.string(forType: .string) == "Something copied by the user")
    }

    @Test func cardCopySurvivesPendingRestoreAndTheNextNormalPaste() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Before", forType: .string)
        var posted: [String] = []
        let inserter = TextInserter(pasteboard: board) { posted.append(board.string(forType: .string) ?? "") }
        inserter.paste("First")
        #expect(inserter.copyTranscript("שלום"))
        try await Task.sleep(for: .milliseconds(650))
        #expect(board.string(forType: .string) == "שלום")
        #expect(posted == ["First"])
        #expect(inserter.copyTranscript("Fallback", alsoPaste: true))
        #expect(posted == ["First", "Fallback"])
        inserter.restoreClipboard()
        #expect(board.string(forType: .string) == "Fallback")
        inserter.paste("Normal")
        inserter.restoreClipboard()
        #expect(board.string(forType: .string) == "Fallback")
    }

    @Test func cardUsesLowerLeftAndPillStaysCenteredOnEachDisplay() {
        for frame in [NSRect(x: 0, y: 80, width: 1440, height: 790),
                      NSRect(x: -1920, y: -540, width: 1850, height: 1024)] {
            let size = NSSize(width: 432, height: 260)
            let card = OverlayController.origin(in: frame, size: size, interactive: true)
            #expect(card.x == frame.minX)
            #expect(card.y == frame.minY + 6)
            #expect(frame.contains(NSRect(origin: card, size: size)))
            let pill = OverlayController.origin(in: frame, size: size, interactive: false)
            #expect(pill.x + size.width / 2 == frame.midX)
        }
    }

    /// A plain text field in an app holding secure input used to refuse the dictation key.
    @Test func onlyAMarkedOrUnreadableFieldCountsAsAPassword() {
        #expect(TextInserter.isPasswordField(status: .success, subrole: "AXSecureTextField") == true)
        #expect(TextInserter.isPasswordField(status: .success, subrole: "AXSearchField") == false)
        #expect(TextInserter.isPasswordField(status: .noValue, subrole: nil) == false)
        #expect(TextInserter.isPasswordField(status: .cannotComplete, subrole: nil) == nil)
    }
}
