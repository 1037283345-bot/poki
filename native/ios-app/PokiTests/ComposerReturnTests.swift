import SwiftUI
import UIKit
import XCTest
@testable import Poki

@MainActor
final class ComposerReturnTests: XCTestCase {
    private var window: UIWindow?
    private var draft: Draft?

    override func tearDown() {
        window?.isHidden = true
        window = nil
        draft = nil
    }

    func testSameConversationKeyboardEchoIsStillCleared() async throws {
        let (field, draft) = try composer()
        type("Open Settings", into: field)
        settle { draft.text == "Open Settings" }
        XCTAssertFalse(try pressReturn(field))
        settle { field.plainText.isEmpty }
        draft.text = "Open Settings"
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.sent, ["Open Settings"])
    }

    func testSentTextInANewConversationIsNotClearedAsKeyboardEcho() async throws {
        let (field, draft) = try composer()
        type("Open Settings", into: field)
        settle { draft.text == "Open Settings" }
        if ProcessInfo.processInfo.arguments.contains("-pokiComposerEchoRecording") {
            try await Task.sleep(for: .seconds(1))
        }
        XCTAssertFalse(try pressReturn(field))
        settle { field.plainText.isEmpty }
        draft.conversationID = "next-conversation"
        try await Task.sleep(for: .milliseconds(30))
        draft.text = "Open Settings"
        try await Task.sleep(for: .milliseconds(250))
        if ProcessInfo.processInfo.arguments.contains("-pokiComposerEchoRecording") {
            try await Task.sleep(for: .seconds(2))
        }
        let window = try XCTUnwrap(self.window)
        let rendered = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let image = XCTAttachment(image: rendered)
        image.name = "New conversation draft after earlier send"
        image.lifetime = .keepAlways
        add(image)
        XCTAssertEqual(draft.text, "Open Settings")
        XCTAssertEqual(draft.sent, ["Open Settings"])
    }

    func testReturnSendsTheMessageAndAnEmptyFieldSendsNothing() throws {
        let (field, draft) = try composer()
        XCTAssertFalse(try pressReturn(field))
        XCTAssertEqual(draft.sent, [])
        XCTAssertEqual(field.plainText, "")

        type("Open Settings", into: field)
        settle { draft.text == "Open Settings" }
        XCTAssertFalse(try pressReturn(field))
        XCTAssertEqual(draft.sent, ["Open Settings"])
        settle { field.plainText.isEmpty }
        XCTAssertEqual(field.plainText, "")

        type("I dont", into: field)
        let start = try XCTUnwrap(field.position(from: field.endOfDocument, offset: -4))
        field.replace(try XCTUnwrap(field.textRange(from: start, to: field.endOfDocument)), withText: "don’t")
        field.delegate?.textViewDidChange?(field)
        XCTAssertFalse(try pressReturn(field))
        XCTAssertEqual(draft.sent, ["Open Settings", "I don’t"])
    }

    func testReturnDuringCompositionKeepsTheDraft() throws {
        let (field, draft) = try composer()
        field.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        field.delegate?.textViewDidChange?(field)
        settle { draft.text == "nihao" }
        XCTAssertNotNil(field.markedTextRange)
        _ = try pressReturn(field)
        XCTAssertEqual(draft.sent, [])
        XCTAssertEqual(field.plainText, "nihao")
        field.unmarkText()
        field.delegate?.textViewDidChange?(field)
        XCTAssertFalse(try pressReturn(field))
        XCTAssertEqual(draft.sent, ["nihao"])
        settle { field.plainText.isEmpty }
    }

    func testBindingUpdatePreservesSelectedTextAfterCapsule() throws {
        let (field, draft) = try composer()
        draft.text = "打开闲鱼看看订单"
        settle { field.plainText == draft.text }
        XCTAssertEqual(field.textStorage.length, 7)
        field.selectedRange = NSRange(location: 3, length: 2)

        draft.text = "先打开闲鱼看看订单"
        settle { field.plainText == draft.text }
        XCTAssertEqual(field.selectedRange, NSRange(location: 4, length: 2))
        XCTAssertEqual(field.text(in: try XCTUnwrap(field.selectedTextRange)), "看看")

        draft.text += "，再看消息"
        settle { field.plainText == draft.text }
        XCTAssertEqual(field.selectedRange, NSRange(location: 4, length: 2))
        type("check ", into: field)
        settle { draft.text == "先打开闲鱼check 订单，再看消息" }
        XCTAssertEqual(field.selectedRange, NSRange(location: 10, length: 0))
    }

    func testMidDraftPinyinCommitKeepsTheCaretAcrossAViewUpdate() async throws {
        let (field, draft) = try composer()
        draft.text = "打开闲鱼看看订单"
        settle { field.plainText == draft.text }
        XCTAssertEqual(field.textStorage.length, 7)
        field.selectedRange = NSRange(location: 3, length: 0)
        field.setMarkedText("wode", selectedRange: NSRange(location: 4, length: 0))
        field.delegate?.textViewDidChange?(field)
        XCTAssertNotNil(field.markedTextRange)
        XCTAssertEqual(field.plainText, "打开闲鱼wode看看订单")

        draft.typeSize = .xLarge
        NotificationCenter.default.post(name: AppIconStore.changed, object: AppIconStore.shared)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(field.markedTextRange)
        XCTAssertEqual(field.plainText, "打开闲鱼wode看看订单")

        field.insertText("我的")
        field.delegate?.textViewDidChange?(field)
        settle { draft.text == "打开闲鱼我的看看订单" }
        XCTAssertNil(field.markedTextRange)
        XCTAssertEqual(field.selectedRange, NSRange(location: 5, length: 0))
        type("新", into: field)
        settle { draft.text == "打开闲鱼我的新看看订单" }
        XCTAssertEqual(field.selectedRange, NSRange(location: 6, length: 0))
    }

    func testViewUpdateDoesNotReplayTheBindingBeforeTheKeyboardReportsItsCommit() throws {
        let (field, draft) = try composer()
        draft.text = "打开闲鱼看看订单"
        settle { field.plainText == draft.text }
        field.selectedRange = NSRange(location: 3, length: 0)
        field.setMarkedText("wode", selectedRange: NSRange(location: 4, length: 0))
        field.delegate?.textViewDidChange?(field)
        settle { draft.text == "打开闲鱼wode看看订单" }

        let delegate = field.delegate
        field.delegate = nil
        field.insertText("我的")
        XCTAssertNil(field.markedTextRange)
        XCTAssertEqual(field.plainText, "打开闲鱼我的看看订单")
        let initialSize = try XCTUnwrap(field.font).pointSize
        draft.typeSize = .xLarge
        settle { (field.font?.pointSize ?? 0) > initialSize }
        field.delegate = delegate
        field.delegate?.textViewDidChange?(field)
        try captureCaret(in: field)

        XCTAssertEqual(draft.text, "打开闲鱼我的看看订单")
        XCTAssertEqual(field.selectedRange, NSRange(location: 5, length: 0))
    }

    func testDraftUpdateWaitsForMarkedTextWithoutLosingTheUpdate() async throws {
        let (field, draft) = try composer()
        draft.text = "打开闲鱼看看订单"
        settle { field.plainText == draft.text }
        field.selectedRange = NSRange(location: 3, length: 0)
        field.setMarkedText("wode", selectedRange: NSRange(location: 4, length: 0))
        field.delegate?.textViewDidChange?(field)
        let selection = field.selectedRange
        let restored = "打开闲鱼我的看看订单，再看消息"
        draft.text = restored
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(field.markedTextRange)
        XCTAssertEqual(field.plainText, "打开闲鱼wode看看订单")
        XCTAssertEqual(field.selectedRange, selection)

        field.setMarkedText("我的", selectedRange: NSRange(location: 2, length: 0))
        field.unmarkText()
        settle { field.plainText == restored }
        XCTAssertEqual(draft.text, restored)
        XCTAssertEqual(field.selectedRange, NSRange(location: 5, length: 0))
    }

    func testPastingTextThatEndsInANewLineKeepsTheDraft() throws {
        let (field, draft) = try composer()
        let previous = UIPasteboard.general.items
        defer { UIPasteboard.general.items = previous }
        type("Draft", into: field)
        settle { draft.text == "Draft" }
        field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
        UIPasteboard.general.string = "Draft\n"
        field.paste(nil)
        settle { draft.text == "Draft\n" }
        XCTAssertEqual(draft.sent, [])
        XCTAssertEqual(field.plainText, "Draft\n")

        UIPasteboard.general.string = "\n"
        field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
        field.paste(nil)
        settle { draft.text == "Draft\n\n" }
        XCTAssertEqual(draft.sent, [])
        XCTAssertEqual(field.plainText, "Draft\n\n")
    }

    func testShiftReturnInsertsANewLineWithoutSending() throws {
        let (field, draft) = try composer()
        type("First line", into: field)
        settle { draft.text == "First line" }
        let command = try XCTUnwrap(field.keyCommands?.first {
            $0.input == "\r" && $0.modifierFlags == .shift
        })
        XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(command.action), to: field, from: command, for: nil))
        settle { draft.text == "First line\n" }
        XCTAssertEqual(draft.sent, [])
    }

    func testChangingFocusAndSizeKeepsTheSameEditorAndDraft() throws {
        let (field, draft) = try composer()
        type("Keep my draft", into: field)
        settle { draft.text == "Keep my draft" }
        draft.focused = false
        settle { !field.isFirstResponder }
        window?.frame.size.width = 240
        window?.layoutIfNeeded()
        settle { field.bounds.width > 180 }
        draft.typeSize = .accessibility5
        settle { (field.font?.pointSize ?? 0) > 40 }
        draft.focused = true
        settle { field.isFirstResponder }
        XCTAssertTrue(Self.textView(in: try XCTUnwrap(window)) === field)
        XCTAssertEqual(field.plainText, "Keep my draft")
        XCTAssertEqual(draft.text, "Keep my draft")
        XCTAssertEqual(draft.sent, [])
    }

    func testLaggedSwiftUIEchoDuringPinyinCompositionDoesNotOverwriteCommittedChinese() async throws {
        let (field, draft) = try composer()
        let coordinator = try XCTUnwrap(field.delegate as? CapsuleField.Coordinator)

        field.setMarkedText("d", selectedRange: NSRange(location: 1, length: 0))
        field.delegate?.textViewDidChange?(field)
        field.setMarkedText("da", selectedRange: NSRange(location: 2, length: 0))
        field.delegate?.textViewDidChange?(field)
        field.setMarkedText("da\u{2006}k", selectedRange: NSRange(location: 4, length: 0))
        field.delegate?.textViewDidChange?(field)

        // Simulate SwiftUI delivering an asynchronous updateUIView one keystroke behind while composing.
        coordinator.updateText("da", in: field)
        XCTAssertNotNil(field.markedTextRange)

        field.setMarkedText("da\u{2006}ka", selectedRange: NSRange(location: 5, length: 0))
        field.delegate?.textViewDidChange?(field)
        field.setMarkedText("da\u{2006}kai", selectedRange: NSRange(location: 6, length: 0))
        field.delegate?.textViewDidChange?(field)

        // User selects the Chinese candidate "打开".
        field.insertText("打开")
        field.delegate?.textViewDidChange?(field)
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertNil(field.markedTextRange)
        XCTAssertEqual(field.plainText, "打开", "Lagged Pinyin echo must never overwrite committed Chinese")
        XCTAssertEqual(draft.text, "打开")

        XCTAssertFalse(try pressReturn(field))
        XCTAssertEqual(draft.sent, ["打开"])
        settle { field.plainText.isEmpty }
    }

    func testLaggedEchoFollowedByKeyboardConfirmPreservesFullTextWithoutTruncating() async throws {
        let (field, draft) = try composer()
        let coordinator = try XCTUnwrap(field.delegate as? CapsuleField.Coordinator)

        field.setMarkedText("d", selectedRange: NSRange(location: 1, length: 0))
        field.delegate?.textViewDidChange?(field)
        field.setMarkedText("da", selectedRange: NSRange(location: 2, length: 0))
        field.delegate?.textViewDidChange?(field)
        field.setMarkedText("da\u{2006}k", selectedRange: NSRange(location: 4, length: 0))
        field.delegate?.textViewDidChange?(field)

        // Lagged SwiftUI echo arrives mid-composition.
        coordinator.updateText("da", in: field)

        field.setMarkedText("da\u{2006}kai", selectedRange: NSRange(location: 6, length: 0))
        field.delegate?.textViewDidChange?(field)

        // Keyboard confirm/return during composition must not send or rewind to stale "da".
        XCTAssertTrue(try pressReturn(field))
        XCTAssertEqual(draft.sent, [])

        field.unmarkText()
        field.delegate?.textViewDidChange?(field)
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertNil(field.markedTextRange)
        XCTAssertEqual(field.plainText, "da\u{2006}kai")
        XCTAssertEqual(draft.text, "da\u{2006}kai")
    }

    func testSendButtonDoesNotSendUncommittedMarkedPinyinFragment() async throws {
        let (field, draft) = try composer()
        let coordinator = try XCTUnwrap(field.delegate as? CapsuleField.Coordinator)

        field.setMarkedText("da\u{2006}kai", selectedRange: NSRange(location: 6, length: 0))
        field.delegate?.textViewDidChange?(field)
        settle { draft.text == "da\u{2006}kai" }
        XCTAssertNotNil(field.markedTextRange)

        // Tapping the blue Send button (onSubmit -> ComposerInputView.submit()) while composing
        // must not send the uncommitted Pinyin fragment or leave the field stuck.
        coordinator.parent.onSubmit()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(draft.sent, [])
        XCTAssertEqual(field.plainText, "da\u{2006}kai")
        XCTAssertNotNil(field.markedTextRange)

        // Once the user picks Chinese "打开", tapping Send submits "打开" and clears the field cleanly.
        field.insertText("打开")
        field.delegate?.textViewDidChange?(field)
        settle { draft.text == "打开" }
        XCTAssertNil(field.markedTextRange)

        coordinator.parent.onSubmit()
        XCTAssertEqual(draft.sent, ["打开"])
        settle { field.plainText.isEmpty && draft.text.isEmpty }
    }

    private func pressReturn(_ field: CapsuleTextView) throws -> Bool {
        try XCTUnwrap(field.delegate?.textView?(field, shouldChangeTextIn: field.selectedRange, replacementText: "\n"))
    }

    private func captureCaret(in field: CapsuleTextView) throws {
        let caret = field.caretRect(for: try XCTUnwrap(field.selectedTextRange).end)
        let bounds = field.bounds
        let image = UIGraphicsImageRenderer(size: bounds.size).image { context in
            context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
            field.drawHierarchy(in: bounds, afterScreenUpdates: true)
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: caret.minX, y: caret.minY, width: 2, height: caret.height))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Composer after the commit"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func type(_ text: String, into field: CapsuleTextView) {
        field.insertText(text)
        field.delegate?.textViewDidChange?(field)
    }

    private func composer() throws -> (CapsuleTextView, Draft) {
        let draft = Draft()
        self.draft = draft
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = ProcessInfo.processInfo.arguments.contains("-pokiComposerEchoRecording")
            ? scene.screen.bounds : CGRect(x: 0, y: 0, width: 393, height: 200)
        window.rootViewController = UIHostingController(rootView: Host(draft: draft).environment(app))
        window.makeKeyAndVisible()
        self.window = window
        settle { Self.textView(in: window) != nil }
        let field = try XCTUnwrap(Self.textView(in: window))
        field.becomeFirstResponder()
        settle { field.isFirstResponder }
        return (field, draft)
    }

    private func settle(until done: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done())
    }

    private static func textView(in view: UIView) -> CapsuleTextView? {
        if let text = view as? CapsuleTextView { return text }
        for child in view.subviews { if let found = textView(in: child) { return found } }
        return nil
    }

    private final class Draft: ObservableObject {
        @Published var text = ""
        @Published var focused = true
        @Published var typeSize: DynamicTypeSize = .large
        @Published var conversationID = "first-conversation"
        var sent: [String] = []
    }

    private struct Host: View {
        @ObservedObject var draft: Draft
        var body: some View {
            if ProcessInfo.processInfo.arguments.contains("-pokiComposerEchoRecording") {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Composer draft regression").font(.title2.bold())
                    Text("Conversation: " + draft.conversationID)
                    ForEach(Array(draft.sent.enumerated()), id: \.offset) { _, text in Text("Sent: " + text) }
                    Spacer()
                    composer
                }
                .padding().background(Color(.systemBackground))
            } else {
                composer
            }
        }
        private var composer: some View {
            ComposerInputView(input: $draft.text, focused: $draft.focused, adding: .constant(false),
                              settingsPresented: .constant(false), running: false, conversationID: draft.conversationID,
                              send: { text, _ in draft.sent.append(text) }, stop: {}, openVoice: {})
                .dynamicTypeSize(draft.typeSize)
        }
    }
}
