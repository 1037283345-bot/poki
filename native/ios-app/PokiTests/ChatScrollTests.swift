import SwiftUI
import UIKit
import PokiCore
import XCTest
@testable import Poki

/// The conversation's scrolling (ESP-468): what you send is in view at once, the newest stays in view
/// above the keyboard and the approval card while you are at it, and reading back is never pulled away
/// from but offered a way back.
@MainActor
final class ChatScrollTests: XCTestCase {
    private var window: UIWindow?
    private var feed: Feed?

    override func tearDown() {
        window?.isHidden = true
        window = nil
        feed = nil
    }

    func testLongTaskHistoryKeepsRequestAndBubbleBoundariesInLinearWork() {
        let question = ChatQuestion(id: "size", text: "Which size?", options: [], suggested: false)
        let plans = (0..<512).map { _ in ChatEntry(.plan([])) }
        let guest = ChatEntry(.request("Find the meeting", from: "Agent"))
        let answer = ChatEntry(.answer("Small"))
        let next = ChatEntry(.you("Next task", delivered: true))
        let finalPlan = ChatEntry(.plan([]))
        let entries = [guest] + plans + [ChatEntry(.browser(BrowserVisit())), ChatEntry(.question(question)),
                                         ChatEntry(.note(.waiting)), answer, next, finalPlan]
        var visits = 0
        let layout = TranscriptLayout(entries.lazy.map { entry in
            visits += 1
            return entry
        })
        XCTAssertLessThanOrEqual(visits, entries.count * 2)
        XCTAssertEqual(layout.rows.map(\.id), entries.map(\.id))
        for row in layout.rows[1...plans.count] {
            let group = layout.groups[row.group]
            XCTAssertEqual(group.title, "Find the meeting")
            XCTAssertEqual(group.asker, "Agent")
            XCTAssertTrue(group.usedBrowser)
        }
        let finalGroup = layout.groups[layout.rows.last!.group]
        XCTAssertEqual(finalGroup.title, "Next task")
        XCTAssertNil(finalGroup.asker)
        XCTAssertFalse(finalGroup.usedBrowser)
        XCTAssertTrue(layout.rows[1].startsRun)
        XCTAssertFalse(layout.rows[2].startsRun)
        XCTAssertTrue(layout.rows.first { $0.id == answer.id }!.startsRun)
        XCTAssertFalse(layout.rows.first { $0.id == next.id }!.startsRun)
        XCTAssertEqual(layout.lastSent, next.id)
        XCTAssertEqual(layout.lastOutgoing, next.id)
        XCTAssertEqual(layout.lastPlan, finalPlan.id)
        XCTAssertEqual(layout.lastIncoming, finalPlan.id)
    }

    func testOpeningLongTranscriptMountsOnlyNearbyScrollableTables() throws {
        let columns = (1...10).map { "Column \($0)" }.joined(separator: " | ")
        let separator = Array(repeating: "---", count: 10).joined(separator: " | ")
        let entries = (1...120).map { index in
            ChatEntry(.poki("| \(columns) |\n| \(separator) |\n| \(columns) |\n\nAnswer \(index)"))
        }
        let window = try show(ChatTranscript(entries: entries) { EmptyView() })
        settle { Self.transcriptScroll(in: window).map { $0.contentSize.height > $0.bounds.height } ?? false }
        let scroll = try XCTUnwrap(Self.transcriptScroll(in: window))
        settle { self.gap(scroll) < 2 }
        XCTAssertLessThan(gap(scroll), 2)

        func tableCount(in view: UIView) -> Int {
            let horizontal = (view as? UIScrollView).map { $0.contentSize.width > $0.bounds.width + 1 } ?? false
            return view.subviews.reduce(horizontal ? 1 : 0) { $0 + tableCount(in: $1) }
        }
        let mounted = tableCount(in: scroll)
        XCTAssertGreaterThan(mounted, 0, "The visible wide table must be scrollable")
        XCTAssertLessThan(mounted, entries.count / 2, "Opening at the newest answer mounted \(mounted) wide tables")
    }

    func testHomeScreenDoesNotMountTranscriptScrollViewUntilConversationStarts() throws {
        let saved = UserDefaults.standard.object(forKey: "pokiChat")
        UserDefaults.standard.set("demo", forKey: "pokiChat")
        defer { UserDefaults.standard.set(saved, forKey: "pokiChat") }
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app)
        let window = try show(NavigationStack {
            ChatView(openVoice: {}, openSetup: {}, openModel: {}, openThreads: {})
                .dynamicTypeSize(.large)
                .environment(\.verticalSizeClass, .regular)
        }.environment(app).environment(chat))
        settle { Self.find(CapsuleTextView.self, in: window)?.bounds.width ?? 0 > 100 }
        pump(0.2)

        XCTAssertNil(Self.transcriptScroll(in: window), "The empty home screen must not mount ChatTranscript's scroll view")

        let message = "Text Mom I’m on my way"
        chat.send(message)
        settle(for: 5) {
            Self.transcriptScroll(in: window).map { $0.bounds.height > 0 } ?? false
        }
        let scroll = try XCTUnwrap(Self.transcriptScroll(in: window), "Sending a message must mount ChatTranscript's scroll view")
        XCTAssertGreaterThan(scroll.bounds.height, 0, "The mounted ChatTranscript scroll view must have a visible viewport")
        XCTAssertTrue(chat.entries.contains {
            if case .you(let text, _) = $0.kind { return text == message }
            return false
        }, "The sent message must be recorded in the conversation")
    }

    func testChatFollowIgnoresGeometryChangesBeforeViewportHasHeight() {
        let initial = Self.frame(offset: 0, content: 0, visible: 0)
        let unlaid = Self.frame(offset: 0, content: 40, visible: 0)
        let beforeLayout = ChatFollow.newest.after(initial, unlaid)
        XCTAssertEqual(beforeLayout.follow, .newest)
        XCTAssertFalse(beforeLayout.scroll, "A viewport with zero height must not trigger scrollTo(edge: .bottom)")

        let reading = Self.frame(offset: 100, content: 1600, visible: 600)
        let collapsed = Self.frame(offset: 100, content: 1600, visible: 0)
        let whileCollapsed = ChatFollow.reading.after(reading, collapsed)
        XCTAssertEqual(whileCollapsed.follow, .reading, "A transient zero-height viewport must preserve reading state")
        XCTAssertFalse(whileCollapsed.scroll)

        let restored = whileCollapsed.follow.after(collapsed, reading)
        XCTAssertEqual(restored.follow, .reading, "Restoring viewport height while reading back must not jump back to newest")
        XCTAssertFalse(restored.scroll)

        let short = Self.frame(offset: 0, content: 500, visible: 600)
        let grown = Self.frame(offset: 0, content: 900, visible: 600)
        let afterGrowth = ChatFollow.newest.after(short, grown)
        XCTAssertEqual(afterGrowth.follow, .reaching)
        XCTAssertTrue(afterGrowth.scroll, "Growing content in a laid-out viewport must keep following the bottom")
    }

    func testRestoringRecentConversationUnmountsHomeShortcuts() throws {
        let savedScene = UserDefaults.standard.object(forKey: "pokiChat")
        UserDefaults.standard.removeObject(forKey: "pokiChat")
        defer { UserDefaults.standard.set(savedScene, forKey: "pokiChat") }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SessionStore.archivedEarlierKey)
        let now = Date()
        let saved = SavedSession(id: UUID().uuidString, kind: .poki, title: "Check battery",
                                 started: now, updated: now, live: false, outcome: .done,
                                 entries: [ChatEntry(.you("Check battery", delivered: true)),
                                           ChatEntry(.poki("Battery is at 80%."))], calls: [])
        try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent("\(saved.id).json"))

        let store = SessionStore.launchStore(folder: folder, defaults: defaults)
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app, store: store)
        XCTAssertNotEqual(chat.sessionID, saved.id, "Deferred restoration must start with the greeting")
        let shortcuts = HomeShortcutStore()
        let window = try show(NavigationStack {
            ChatView(openVoice: {}, openSetup: {}, openModel: {}, openThreads: {}, sessionStore: store, shortcutStore: shortcuts)
                .dynamicTypeSize(.large)
                .environment(\.verticalSizeClass, .regular)
        }.environment(app).environment(chat))

        settle { chat.sessionID == saved.id && Self.transcriptScroll(in: window) != nil }
        XCTAssertEqual(chat.sessionID, saved.id)
        XCTAssertNotNil(Self.transcriptScroll(in: window))
        XCTAssertNil(Self.find(MarqueeScrollView.self, in: window), "A restored conversation must not mount the home shortcut rows")

        chat.newConversation()
        settle { Self.find(MarqueeScrollView.self, in: window) != nil && Self.transcriptScroll(in: window) == nil }
        XCTAssertNotNil(Self.find(MarqueeScrollView.self, in: window))
        XCTAssertNil(Self.transcriptScroll(in: window))

        chat.restore(saved)
        settle { Self.transcriptScroll(in: window) != nil && Self.find(MarqueeScrollView.self, in: window) == nil }
        XCTAssertNotNil(Self.transcriptScroll(in: window))
        XCTAssertNil(Self.find(MarqueeScrollView.self, in: window), "Reopening a conversation from home must also unmount the shortcut rows")
    }

    func testVoiceOnlyConversationShowsNewestButtonWhenReadingBackAndReturnsToBottom() async throws {
        URLProtocol.registerClass(BridgeStub.self)
        let savedBridge = VoiceBridge.saved
        defer {
            VoiceBridge.saved = savedBridge
            URLProtocol.unregisterClass(BridgeStub.self)
        }

        let time = FakeTime()
        var link: FakeConnection?
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let connection = FakeConnection()
                connection.onEvent = onEvent
                connection.onClosed = onClosed
                link = connection
                return connection
            },
            time: time.clock,
            recentAppAudio: { nil }
        )
        voice.onConversationEnded = { _, _ in }
        XCTAssertTrue(voice.setBridge(BridgeStub.address))
        defer { voice.stop() }

        await voice.start(microphone: false)
        let connection = try XCTUnwrap(link)
        connection.play(["type": "session.created"])
        for i in 0..<20 {
            connection.play(
                ["type": "input_audio_buffer.speech_started"],
                ["type": "input_audio_buffer.speech_stopped"],
                ["type": "conversation.item.input_audio_transcription.completed",
                 "transcript": "Voice question \(i): what is on my calendar this afternoon?"],
                ["type": "response.created", "response": ["id": "voice-\(i)"]],
                ["type": "output_audio_buffer.started"],
                ["type": "response.output_audio_transcript.done",
                 "transcript": "Voice answer \(i): a design review at three and a call with the bank at five."],
                ["type": "response.done", "response": ["id": "voice-\(i)"]],
                ["type": "output_audio_buffer.stopped"]
            )
        }
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(voice.lines.count, 40)

        let window = try show(
            ChatTranscript(entries: []) {
                LiveVoiceTranscript(voice: voice)
            }
            .topBar { Color.clear.frame(height: 110) }
            .bottomBar { Color.clear.frame(height: 80) }
            .environment(\.accessibilityEnabled, true)
        )
        settle { Self.transcriptScroll(in: window).map { $0.contentSize.height > 2000 } ?? false }
        let scroll = try XCTUnwrap(Self.transcriptScroll(in: window))
        settle { self.gap(scroll) < 2 }
        XCTAssertLessThan(gap(scroll), 2, "A voice-only conversation must open at its newest line")

        readBack(scroll)
        XCTAssertGreaterThan(gap(scroll), 400, "Reading back in a voice-only conversation must move away from the newest line")

        settle { Self.button(in: window, id: "chat.latest") != nil }
        let latest = try XCTUnwrap(Self.button(in: window, id: "chat.latest"),
                                   "Reading back in a voice-only conversation must show the back-to-newest button")
        XCTAssertTrue(latest.accessibilityActivate(), "Tapping the back-to-newest button must activate it")

        settle(for: 5) { self.gap(scroll) < 2 }
        XCTAssertLessThan(gap(scroll), 2, "Tapping the back-to-newest button must scroll back to the newest voice line")
        settle { Self.button(in: window, id: "chat.latest") == nil }
        XCTAssertNil(Self.button(in: window, id: "chat.latest"), "Returning to the newest voice line must hide the button")
    }

    func testExactSearchJumpReachesAnEarlierEntryBeforeAcknowledgement() throws {
        let (scroll, feed) = try transcript()
        let selected = try XCTUnwrap(feed.entries.first?.id)
        let jump = ConversationSearchJump(sessionID: "test", entryID: selected)
        feed.jump = jump
        settle(for: 5) { feed.appliedJump == jump.requestID }
        XCTAssertEqual(feed.appliedJump, jump.requestID, "A visible exact target must acknowledge the request")
        XCTAssertLessThan(scroll.contentOffset.y + scroll.adjustedContentInset.top, 160,
                          "The first entry must actually be near the viewport, not merely in the transcript")
    }

    func testSendingWhileReadingBackShowsTheNewMessage() throws {
        let (scroll, feed) = try transcript()
        readBack(scroll)
        XCTAssertGreaterThan(gap(scroll), 400)

        feed.entries.append(ChatEntry(.you("Order my usual coffee", delivered: false)))
        settle { self.gap(scroll) < 2 }
        XCTAssertLessThan(gap(scroll), 2, "The message just sent must be in view")
    }

    func testAReplyDoesNotPullYouAwayFromWhatYouAreReading() throws {
        let (scroll, feed) = try transcript()
        readBack(scroll)
        let reading = scroll.contentOffset.y

        feed.entries.append(ChatEntry(.poki("Sent. Mom has it. Anything else?")))
        pump(1)
        XCTAssertEqual(scroll.contentOffset.y, reading, accuracy: 1, "A reply must not pull you away from what you are reading")
    }

    /// Opening and dismissing a saved-message jump only changes scroll position: it must not
    /// unmount the composer, discard unsent text, or replace the active conversation.
    func testSearchJumpAndCancellationKeepUnsentChatDraft() throws {
        let savedChat = UserDefaults.standard.object(forKey: "pokiChat")
        UserDefaults.standard.set("demo", forKey: "pokiChat")
        defer { UserDefaults.standard.set(savedChat, forKey: "pokiChat") }
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app)
        let feed = Feed()
        self.feed = feed
        let window = try show(NavigationStack {
            SearchChatHost(feed: feed)
        }.environment(app).environment(chat))
        settle { Self.find(CapsuleTextView.self, in: window) != nil }
        let field = try XCTUnwrap(Self.find(CapsuleTextView.self, in: window))
        // ChatView's standalone draft is local state, not RootView's persisted pokiDraft.
        // Exercise the actual composer input before navigation, as the owner would.
        let draft = "Draft that must remain unsent"
        field.becomeFirstResponder()
        field.insertText(draft)
        settle { field.plainText == draft }
        XCTAssertEqual(field.plainText, draft)
        field.resignFirstResponder()
        let originalID = chat.sessionID
        let originalEntries = chat.entries

        let selected = try XCTUnwrap(chat.entries.first?.id)
        feed.jump = ConversationSearchJump(sessionID: originalID, entryID: selected)
        pump(0.4)
        let afterJump = try XCTUnwrap(Self.find(CapsuleTextView.self, in: window))
        XCTAssertEqual(afterJump.plainText, "Draft that must remain unsent")
        XCTAssertEqual(chat.entries, originalEntries)
        XCTAssertEqual(chat.sessionID, originalID)

        feed.jump = nil
        pump(0.3)
        let afterCancel = try XCTUnwrap(Self.find(CapsuleTextView.self, in: window))
        XCTAssertEqual(afterCancel.plainText, "Draft that must remain unsent")
        XCTAssertEqual(chat.entries, originalEntries)
        XCTAssertEqual(chat.sessionID, originalID)
    }

    func testReadingBackReservesBottomSpaceForNewestButton() throws {
        let (scroll, _) = try transcript()
        let bottomAtNewest = scroll.adjustedContentInset.bottom
        readBack(scroll)
        XCTAssertGreaterThanOrEqual(
            scroll.adjustedContentInset.bottom - bottomAtNewest, 44,
            "Showing the scroll-to-bottom button must reserve its height at the bottom of the transcript"
        )
    }

    func testScrollingToNewestKeepsTranscriptHorizontallyCenteredAcrossWidths() throws {
        let cases: [(name: String, size: CGSize)] = [
            ("iPhone", CGSize(width: 402, height: 874)),
            ("iPad", CGSize(width: 1000, height: 874)),
        ]

        for testCase in cases {
            let size = testCase.size

            // 1. Short conversation (under viewport height): sending a message triggers toNewest(animated: false).
            let time = ChatEntry(.time(Date()))
            let firstSent = ChatEntry(.you("Open GitHub and star the repository.", delivered: false))
            var completedPlan = ChatEntry(.plan([PlanStep("Starred repository", state: .done)]))
            completedPlan.title = "Star GitHub Repository"
            completedPlan.app = "com.github.stormcrow"
            completedPlan.ended = Date()
            completedPlan.succeeded = true
            let reply = ChatEntry(.poki("You already starred the repository, so Poki left it as is."))
            let shortFeed = Feed(entries: [time, firstSent, completedPlan, reply])
            self.feed = shortFeed

            let shortRoot = try show(Host(feed: shortFeed).environment(\.accessibilityEnabled, true), size: size)
            settle { Self.transcriptScroll(in: shortRoot).map { $0.bounds.width >= size.width - 1 && $0.contentSize.height > 100 } ?? false }
            let shortScroll = try XCTUnwrap(Self.transcriptScroll(in: shortRoot))
            XCTAssertEqual(shortScroll.bounds.width, size.width, accuracy: 1, "\(testCase.name): scroll view width")

            shortFeed.entries.append(ChatEntry(.you("Thanks!", delivered: true)))
            pump(0.6)
            XCTAssertEqual(
                shortScroll.contentOffset.x, 0, accuracy: 0.5,
                "\(testCase.name): short transcript shifted horizontally after sending a message (contentOffset=\(shortScroll.contentOffset))"
            )

            // 2. Long scrollable conversation: opening, streaming/question growth, back-to-newest button,
            // and sending while reading back must all reach the bottom with zero horizontal offset.
            let longFeed = Feed()
            self.feed = longFeed
            let longRoot = try show(Host(feed: longFeed).environment(\.accessibilityEnabled, true), size: size)
            settle { Self.transcriptScroll(in: longRoot).map { $0.contentSize.height > 2000 && $0.bounds.width >= size.width - 1 } ?? false }
            let longScroll = try XCTUnwrap(Self.transcriptScroll(in: longRoot))
            settle { self.gap(longScroll) < 2 }
            XCTAssertLessThan(gap(longScroll), 2, "\(testCase.name): long transcript must open at bottom")
            XCTAssertEqual(
                longScroll.contentOffset.x, 0, accuracy: 0.5,
                "\(testCase.name): initial open shifted horizontally (contentOffset=\(longScroll.contentOffset))"
            )

            let question = ChatQuestion(
                id: "confirm-branch",
                text: "Which branch should Poki inspect next?",
                options: [ChatQuestion.Option(label: "main"), ChatQuestion.Option(label: "release/0.5")],
                suggested: true
            )
            longFeed.entries.append(ChatEntry(.question(question)))
            longFeed.entries.append(ChatEntry(.poki("Streaming update with extra lines to trigger geometry-change auto scroll.\nSecond line.\nThird line.")))
            settle(for: 5) { self.gap(longScroll) < 2 }
            pump(0.3)
            XCTAssertLessThan(gap(longScroll), 2, "\(testCase.name): growing content must keep scrolling to bottom")
            XCTAssertEqual(
                longScroll.contentOffset.x, 0, accuracy: 0.5,
                "\(testCase.name): geometry-change scroll shifted horizontally (contentOffset=\(longScroll.contentOffset))"
            )

            readBack(longScroll)
            XCTAssertGreaterThan(gap(longScroll), 400, "\(testCase.name): reading back must leave bottom")
            settle { Self.button(in: longRoot, id: "chat.latest") != nil }
            let latest = try XCTUnwrap(Self.button(in: longRoot, id: "chat.latest"), "\(testCase.name): back-to-newest button missing")
            XCTAssertTrue(latest.accessibilityActivate(), "\(testCase.name): back-to-newest button must activate")
            settle(for: 5) { self.gap(longScroll) < 2 }
            pump(0.5)
            XCTAssertLessThan(gap(longScroll), 2, "\(testCase.name): animated scroll-to-newest must reach bottom")
            XCTAssertEqual(
                longScroll.contentOffset.x, 0, accuracy: 0.5,
                "\(testCase.name): animated scroll-to-newest shifted horizontally (contentOffset=\(longScroll.contentOffset))"
            )

            readBack(longScroll)
            longFeed.entries.append(ChatEntry(.you("Check the latest status now.", delivered: false)))
            settle(for: 5) { self.gap(longScroll) < 2 }
            pump(0.5)
            XCTAssertLessThan(gap(longScroll), 2, "\(testCase.name): sending while reading back must scroll to newest")
            XCTAssertEqual(
                longScroll.contentOffset.x, 0, accuracy: 0.5,
                "\(testCase.name): sending while reading back shifted horizontally (contentOffset=\(longScroll.contentOffset))"
            )
        }
    }

    func testHomeComposerKeepsItsMarginsInTheDuoLeftPane() throws {
        let (reference, actual) = try duoHomeComposerFrames(size: CGSize(width: 469, height: 669), inDuoSplitView: true)
        XCTAssertEqual(actual.minX, reference.minX, accuracy: 1, "The left safe area moved the composer")
        XCTAssertEqual(actual.maxX, reference.maxX, accuracy: 1, "The right side of the composer moved")
    }

    func testFoldedDuoHomeRespectsItsLeadingSafeArea() throws {
        try XCTSkipUnless(PKInProcess.canUseDuoSplitView(), "Run on the iPhone Duo simulator.")
        XCTAssertFalse(PKInProcess.shared().hasDuoCompanion)
        let (reference, actual) = try duoHomeComposerFrames()
        XCTAssertGreaterThan(actual.minX, reference.minX, "The folded home must respond to the leading safe area")
        XCTAssertGreaterThanOrEqual(actual.minX, 84, "The folded home must keep the composer inside the safe area")
    }

    func testDuoHomeRestoresItsLeadingSafeAreaWhenFoldedDuringACompanionTask() throws {
        try XCTSkipUnless(PKInProcess.canUseDuoSplitView(), "Run on the iPhone Duo simulator.")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let appWindow = try XCTUnwrap(scene.keyWindow)
        let root = try XCTUnwrap(appWindow.rootViewController)
        let fullFrame = appWindow.frame
        let savedInsets = root.additionalSafeAreaInsets
        let native = PKInProcess.shared()
        defer {
            native.endDuoCompanionTask()
            root.additionalSafeAreaInsets = savedInsets
            appWindow.frame = fullFrame
        }

        func composerFrame() -> CGRect? {
            guard let field = Self.find(CapsuleTextView.self, in: root.view), field.bounds.width > 100 else { return nil }
            return field.convert(field.bounds, to: root.view)
        }

        let leadingInset: CGFloat = 84
        // Simulate the system resizing the app window while its scene stays visible.
        appWindow.frame.size.width = (fullFrame.width * 0.75).rounded(.down)
        root.additionalSafeAreaInsets.left = leadingInset
        settle {
            Self.find(LaunchCurtain.Stage.self, in: root.view) == nil &&
                (composerFrame()?.minX ?? leadingInset) < leadingInset
        }
        XCTAssertLessThan(try XCTUnwrap(composerFrame()).minX, leadingInset, "Split View must reclaim the leading inset")
        guard native.beginDuoCompanionTask() else { return XCTFail("The task must start in Split View") }

        appWindow.frame = fullFrame
        settle { (composerFrame()?.minX ?? 0) >= leadingInset }
        XCTAssertEqual(root.view.bounds.width, fullFrame.width, accuracy: 1)
        XCTAssertEqual(native.duoPlacement(), "fullscreen")
        XCTAssertTrue(native.hasDuoCompanionTask)
        let foldedHome = UIGraphicsImageRenderer(bounds: root.view.bounds).image { _ in
            root.view.drawHierarchy(in: root.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: foldedHome)
        attachment.name = "Folded Duo home during a companion task"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(composerFrame()).minX, leadingInset,
                                   "The folded home must keep the composer inside the safe area during the task")
    }

    private func duoHomeComposerFrames(size: CGSize? = nil, inDuoSplitView: Bool = false) throws -> (CGRect, CGRect) {
        try XCTSkipUnless(PKInProcess.canUseDuoSplitView(), "Run on the iPhone Duo simulator.")
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app)
        let root = UIHostingController(rootView: RootView().environment(app).environment(chat)
            .environment(\.inDuoSplitView, inDuoSplitView))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = size ?? scene.screen.bounds.size
        let pane = DuoPaneWindow(windowScene: scene)
        pane.frame = CGRect(origin: .zero, size: size)
        pane.rootViewController = root
        pane.makeKeyAndVisible()
        window = pane

        func composerFrame() throws -> CGRect {
            settle {
                Self.find(LaunchCurtain.Stage.self, in: root.view) == nil
                    && (Self.find(CapsuleTextView.self, in: root.view)?.bounds.width ?? 0) > 100
            }
            XCTAssertNil(Self.find(LaunchCurtain.Stage.self, in: root.view))
            let field = try XCTUnwrap(Self.find(CapsuleTextView.self, in: root.view))
            return field.convert(field.bounds, to: root.view)
        }

        let reference = try composerFrame()
        XCTAssertEqual(root.view.bounds.width, size.width, accuracy: 1)
        XCTAssertEqual(root.view.bounds.height, size.height, accuracy: 1)
        XCTAssertEqual(root.view.safeAreaInsets.left, 0, accuracy: 1)
        XCTAssertEqual(root.view.safeAreaInsets.right, 0, accuracy: 1)
        root.additionalSafeAreaInsets.left = 84
        settle { root.view.safeAreaInsets.left == 84 }
        XCTAssertEqual(root.view.safeAreaInsets.left, 84, accuracy: 1)
        root.view.layoutIfNeeded()
        let actual = try composerFrame()

        let screenshot = UIGraphicsImageRenderer(bounds: root.view.bounds).image { _ in
            root.view.drawHierarchy(in: root.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = "Duo home with a leading safe area"
        attachment.lifetime = .keepAlways
        add(attachment)
        return (reference, actual)
    }

    func testResizingTheRootKeepsAnUnsentDraftInTheSameConversation() throws {
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app)
        let session = chat.sessionID
        let container = UIViewController()
        let root = UIHostingController(rootView: RootView().environment(app).environment(chat))
        container.addChild(root)
        root.view.frame = CGRect(x: 0, y: 0, width: 476, height: 669)
        container.view.addSubview(root.view)
        root.didMove(toParent: container)
        let window = try show(Color.clear)
        window.rootViewController = container
        settle { Self.find(CapsuleTextView.self, in: window) != nil }
        let field = try XCTUnwrap(Self.find(CapsuleTextView.self, in: window))
        let draft = "Keep this draft through rotation"
        field.becomeFirstResponder()
        field.insertText(draft)
        settle { field.text == draft }
        XCTAssertEqual(field.text, draft)
        field.resignFirstResponder()

        for size in [CGSize(width: 669, height: 951), CGSize(width: 951, height: 669), CGSize(width: 476, height: 669)] {
            root.view.frame.size = size
            root.view.setNeedsLayout()
            root.view.layoutIfNeeded()
            pump(0.45)
            XCTAssertEqual(Self.find(CapsuleTextView.self, in: window)?.text, draft)
            XCTAssertEqual(chat.sessionID, session)
        }

    }

    /// The owner's case, on the chat page itself with its demo conversation: a new conversation, the
    /// keyboard up, a message sent, then Poki's reply, the task card growing step by step and the
    /// approval card over the message field. The page stayed at its top, and the reply and the task
    /// card went under the approval card and the keyboard.
    func testANewConversationOnTheChatPageFollowsTheNewestUnderTheKeyboard() throws {
        let saved = UserDefaults.standard.object(forKey: "pokiChat")
        UserDefaults.standard.set("demo", forKey: "pokiChat")
        defer { UserDefaults.standard.set(saved, forKey: "pokiChat") }
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app)
        let window = try show(NavigationStack {
            ChatView(openVoice: {}, openSetup: {}, openModel: {}, openThreads: {})
        }.environment(app).environment(chat))
        settle { Self.find(CapsuleTextView.self, in: window) != nil }
        let field = try XCTUnwrap(Self.find(CapsuleTextView.self, in: window))
        field.becomeFirstResponder()
        settle { field.isFirstResponder }
        pump(1)

        chat.send("Text Mom I’m on my way")
        // The approval card slides in over the message field after the last step.
        settle(for: 12) { chat.demoAsk != nil }
        XCTAssertNotNil(chat.demoAsk, "The demo must reach its approval card")
        pump(1)
        let scroll = try XCTUnwrap(Self.transcriptScroll(in: window))
        XCTAssertLessThan(gap(scroll), 2, "The task card must stay in view above the approval card and the keyboard")
        XCTAssertEqual(scroll.contentOffset.x, 0, accuracy: 0.5, "Auto-scrolling the conversation must not shift it horizontally (contentOffset=\(scroll.contentOffset))")
    }

    // MARK: Fixture

    /// A conversation longer than the screen, under a top bar and above a message field, as on the chat.
    private func transcript() throws -> (UIScrollView, Feed) {
        let feed = Feed()
        self.feed = feed
        let window = try show(Host(feed: feed))
        settle { Self.transcriptScroll(in: window).map { $0.contentSize.height > 2000 } ?? false }
        let scroll = try XCTUnwrap(Self.transcriptScroll(in: window))
        settle { self.gap(scroll) < 2 }
        return (scroll, feed)
    }

    private func show(_ page: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: page)
        window.makeKeyAndVisible()
        self.window = window
        return window
    }

    private func show(_ page: some View, size: CGSize) throws -> UIView {
        let container = UIViewController()
        let root = UIHostingController(rootView: page)
        container.addChild(root)
        root.view.frame = CGRect(origin: .zero, size: size)
        container.view.addSubview(root.view)
        root.didMove(toParent: container)
        let window = try show(Color.clear)
        window.rootViewController = container
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()
        return root.view
    }

    /// The user drags up to read back toward the start of the conversation.
    private func readBack(_ scroll: UIScrollView) {
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y - 900), animated: false)
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        pump(0.5)
    }

    /// How far the end of the conversation is below the visible part, in points.
    private func gap(_ scroll: UIScrollView) -> CGFloat {
        let end = scroll.contentSize.height + scroll.adjustedContentInset.bottom
        return end - (scroll.contentOffset.y + scroll.bounds.height)
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func settle(for seconds: TimeInterval = 3, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The conversation's scroll view: the first one on the page, in front of the home page's.
    private static func transcriptScroll(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, !(scroll is UITextView), !(scroll is MarqueeScrollView) { return scroll }
        for child in view.subviews { if let found = transcriptScroll(in: child) { return found } }
        return nil
    }

    private static func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let found = view as? T { return found }
        for child in view.subviews { if let found = find(type, in: child) { return found } }
        return nil
    }

    private static func frame(offset: CGFloat, top: CGFloat = 0, content: CGFloat, visible: CGFloat) -> ChatFollow.Frame {
        ChatFollow.Frame(ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: offset),
            contentSize: CGSize(width: 400, height: content),
            contentInsets: EdgeInsets(top: top, leading: 0, bottom: 0, trailing: 0),
            containerSize: CGSize(width: 400, height: visible)
        ))
    }

    private static func button(in root: UIView, id: String) -> NSObject? {
        var pending: [NSObject] = [root]
        var visited = Set<ObjectIdentifier>()
        while let item = pending.popLast() {
            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
            let selector = NSSelectorFromString("accessibilityIdentifier")
            let identifier = item.responds(to: selector) ? item.perform(selector)?.takeUnretainedValue() as? String : nil
            if identifier == id, item.accessibilityTraits.contains(.button), !item.accessibilityFrame.isEmpty { return item }
            if let view = item as? UIView { pending.append(contentsOf: view.subviews) }
            if let children = item.accessibilityElements { pending.append(contentsOf: children.compactMap { $0 as? NSObject }) }
            let count = item.accessibilityElementCount()
            if count > 0, count < 1000 {
                for i in 0..<count {
                    if let child = item.accessibilityElement(at: i) as? NSObject { pending.append(child) }
                }
            }
        }
        return nil
    }

    private final class Feed: ObservableObject {
        @Published var jump: ConversationSearchJump?
        @Published var appliedJump: UUID?
        @Published var entries: [ChatEntry]

        init(entries: [ChatEntry]? = nil) {
            self.entries = entries ?? (0..<30).flatMap { i in
                [ChatEntry(.you("Question \(i): what is on my calendar this afternoon?", delivered: true)),
                 ChatEntry(.poki("Answer \(i): a design review at three and a call with the bank at five."))]
            }
        }
    }

    private struct SearchChatHost: View {
        @ObservedObject var feed: Feed
        var body: some View {
            ChatView(openVoice: {}, openSetup: {},
                     openModel: {}, searchJump: feed.jump, openThreads: {})
        }
    }

    private struct Host: View {
        @ObservedObject var feed: Feed
        var body: some View {
            ChatTranscript(entries: feed.entries, jump: feed.jump,
                           onSearchJumpApplied: { feed.appliedJump = $0 }) { EmptyView() }
                .topBar { Color.clear.frame(height: 110) }
                .bottomBar { Color.clear.frame(height: 80) }
        }
    }
}

private final class DuoPaneWindow: UIWindow {
    override var safeAreaInsets: UIEdgeInsets { UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 0) }
}
