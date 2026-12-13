import XCTest

/// A new chat always shows its composer (`docs/composer.md` §1, §6). A tester on iOS 26 saw a new
/// chat whose bottom bar kept its room and drew nothing in it. An approval card rising over the
/// composer did that: its command box sized itself in a second pass (`docs/quick-actions.md` §1). These open
/// a new chat from each place and state that could leave the bar empty, and check the composer's
/// field is there to type in each time. Start the mock first:
/// `python3 -I Tools/mock-hermes/backend.py --port 19119 --gateway-port 18642`.
final class NewChatComposerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The restored new-chat profile can differ from the gateway's home profile.
    @MainActor
    func testColdRestoredProfileKeepsOriginalDraftWhenReconstructing() throws {
        var app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"])
        if app.textViews.firstMatch.waitForExistence(timeout: 3) {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        let rail = app.buttons.matching(NSPredicate(format: "label == 'researcher' OR label BEGINSWITH 'researcher,'")).firstMatch
        XCTAssertTrue(rail.waitForExistence(timeout: 60))
        rail.tap()
        let compose = app.tabBars.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Chat'")).firstMatch
        XCTAssertTrue(compose.waitForExistence(timeout: 15))
        compose.tap()
        let menuChoice = app.buttons["newChat.profile.researcher"].firstMatch
        if menuChoice.waitForExistence(timeout: 3) { menuChoice.tap() }
        let history = "Cold Profile History"
        let first = try composerField(in: app)
        first.tap()
        first.typeText(history)
        app.buttons["Send"].firstMatch.tap()
        XCTAssertTrue(app.buttons["More"].firstMatch.waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["Stop"].firstMatch.waitForNonExistence(timeout: 60))
        let pencil = app.buttons["New chat"].firstMatch
        XCTAssertTrue(pencil.waitForExistence(timeout: 15))
        pencil.tap()
        let researcher = app.buttons["newChat.profile.researcher"].firstMatch
        if researcher.waitForExistence(timeout: 3) { researcher.tap() }
        XCTAssertTrue(chatHeader(in: app).waitForExistence(timeout: 15))
        try expect(timeout: 15, "new chat did not choose researcher") { chatHeader(in: app).label.contains("researcher") }
        app.terminate()

        app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US", "-HERMES_OPEN", "draft"])
        defer { app.terminate() }
        let field = try composerField(in: app)
        try expect(timeout: 15, "cold-start draft is not in researcher") { chatHeader(in: app).label.contains("researcher") }
        field.tap()
        field.typeText("B-COLD-ORIGINAL")
        let drawer = app.buttons["Show sidebar"].firstMatch
        if drawer.exists { drawer.tap() } else { app.navigationBars.buttons.element(boundBy: 0).tap() }
        // The mock labels its newly created researcher sessions Untitled until renamed.
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Untitled, desktop · researcher'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        row.tap()
        try waitForSent(history, in: app)
        let more = app.buttons["More"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30))
        more.tap()
        let action = app.buttons["Reconstruct chat from here"].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 15))
        XCTAssertTrue(action.isEnabled)
        action.tap()
        XCTAssertTrue((try composerField(in: app).value as? String ?? "").contains("来源会话："))
        let drafts = app.buttons["chat.drafts"].firstMatch
        XCTAssertTrue(drafts.waitForExistence(timeout: 15))
        drafts.tap()
        let original = app.buttons.matching(NSPredicate(format: "label CONTAINS 'B-COLD-ORIGINAL'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 15))
        original.tap()
        XCTAssertTrue((try composerField(in: app).value as? String ?? "").contains("B-COLD-ORIGINAL"))
    }

    @MainActor
    func testReconstructionPrefillsAndDraftsCanBeReopened() throws {
        let app = launch(["-HERMES_SEND", "hello there"])
        try waitForSent("hello there", in: app)
        let more = app.buttons["More"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 60))
        try newChatFromToolbar(in: app)
        let original = try composerField(in: app)
        original.tap()
        original.typeText("ORIGINAL-DRAFT")
        let drawer = app.buttons["Show sidebar"].firstMatch
        if drawer.exists { drawer.tap() } else { app.navigationBars.buttons.element(boundBy: 0).tap() }
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'hello there'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(more.waitForExistence(timeout: 30))
        more.tap()
        let action = app.buttons["Reconstruct chat from here"].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        XCTAssertTrue(action.isEnabled)
        action.tap()
        let reconstructed = try composerField(in: app)
        XCTAssertTrue((reconstructed.value as? String ?? "").contains("来源会话："))
        let drafts = app.buttons["chat.drafts"].firstMatch
        XCTAssertTrue(drafts.waitForExistence(timeout: 10))
        drafts.tap()
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS 'ORIGINAL-DRAFT'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        saved.tap()
        XCTAssertTrue((try composerField(in: app).value as? String ?? "").contains("ORIGINAL-DRAFT"))
        drafts.tap()
        let prefill = app.buttons.matching(NSPredicate(format: "label CONTAINS '截止消息'")).firstMatch
        XCTAssertTrue(prefill.waitForExistence(timeout: 10))
        prefill.tap()
        XCTAssertTrue((try composerField(in: app).value as? String ?? "").contains("来源会话："))
        app.terminate()
    }

    /// From a Hermes chat, by the toolbar and by the chat list, in light and dark, with the
    /// getting-started checklist and without it.
    @MainActor
    func testANewChatFromAHermesChatShowsTheComposer() throws {
        let phone = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = phone }
        for (appearance, name) in [(XCUIDevice.Appearance.light, "light"), (.dark, "dark")] {
            XCUIDevice.shared.appearance = appearance
            for checklist in [true, false] {
                let app = launch(["-HERMES_SEND", "hello there"], checklist: checklist)
                try waitForSent("hello there", in: app)
                let label = "\(name)-\(checklist ? "checklist" : "no-checklist")"
                try newChatFromToolbar(in: app)
                try expectComposer(in: app, "hermes-chat-toolbar-\(label)")
                try newChatFromList(in: app)
                try expectComposer(in: app, "hermes-chat-list-\(label)")
                app.terminate()
            }
        }
    }

    /// From a Bot Chat and from the Bots page.
    @MainActor
    func testANewChatFromABotChatOrTheBotsPageShowsTheComposer() throws {
        var app = launch(["-HERMES_OPEN", "bot:researcher"])
        XCTAssertTrue(app.buttons["botChatTitle"].waitForExistence(timeout: 60), "the Bot Chat didn't open")
        Thread.sleep(forTimeInterval: 2)
        try newChatFromList(in: app)
        try expectComposer(in: app, "bot-chat-list")
        app.terminate()

        app = launch(["-HERMES_OPEN", "bots"])
        let bot = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Research Buddy'")).firstMatch
        XCTAssertTrue(bot.waitForExistence(timeout: 60), "the Bots page didn't open")
        Thread.sleep(forTimeInterval: 2)
        try newChatFromList(in: app)
        try expectComposer(in: app, "bots-page-list")
    }

    /// From a chat with an approval card up, and with the card stepped aside for the dock while
    /// the person types. XCTest runs a class's tests in name order, and this one's name puts it
    /// first: after all the others had run against the same mock, the blank bar didn't show.
    @MainActor
    func testACardUpLeavesTheComposerAndANewChatsComposerDrawn() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = launch(["-HERMES_SEND", "approve the cleanup"])
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Approval needed'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 60), "no approval card")
        Thread.sleep(forTimeInterval: 1)
        try expectComposer(in: app, "card-up")
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "card-up-toolbar")

        try openFirstChat(in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 30), "the card went")
        let field = try composerField(in: app)
        field.tap()
        field.typeText("a note")
        // Only a phone docks the card while typing; a full-screen iPad keeps it up above the composer.
        if UIDevice.current.userInterfaceIdiom == .phone {
            let dock = app.descendants(matching: .any)["needsYouDock"].firstMatch
            XCTAssertTrue(dock.waitForExistence(timeout: 10), "the card didn't step aside for the dock")
        }
        attach("card-docked")
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "card-docked-toolbar")
    }

    /// A command taller than the card's command box: the box stops at its cap and scrolls, and
    /// the answers and the composer stay on screen, upright and turned. Turned, a phone has less
    /// room than the card, which then scrolls above the composer (`docs/quick-actions.md` §1).
    @MainActor
    func testALongCommandScrollsInsideItsCardAboveTheComposer() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = launch(["-HERMES_SEND", "approve script"])
        // The scroll view carries the command as its label; its text inside does too, and is taller.
        let box = app.scrollViews.matching(NSPredicate(format: "label BEGINSWITH %@", "python3 - <<'PY'")).firstMatch
        XCTAssertTrue(box.waitForExistence(timeout: 60), "no command box")
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        for (orientation, name) in [(UIDeviceOrientation.portrait, "portrait"), (.landscapeLeft, "landscape")] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 1.5)
            // A turned iPhone caps the box at 96 pt, but its accessibility frame reads taller than
            // what's drawn there, so it's only checked to be under the upright cap.
            let capped: () -> Bool = phone && orientation.isLandscape
                ? { box.frame.height < 188 } : { abs(box.frame.height - 190) <= 2 }
            try expect(timeout: 5, "\(name): the box is \(box.frame.height) pt tall, not capped", capped)
            let allow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Allow Once'")).firstMatch
            try expect(timeout: 5, "\(name): Allow Once isn't on screen") { allow.isHittable }
            try expectComposer(in: app, "long-command-\(name)")
            // Turned, the card is taller than the room under the top bar: it opens at its answers
            // with the command scrolled away above them, and scrolls back down to it.
            let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Allowing covers'")).firstMatch
            for _ in 0..<3 where !box.isHittable {
                drag(note, by: 150)
                Thread.sleep(forTimeInterval: 1)
            }
            XCTAssertTrue(box.isHittable, "\(name): the card didn't scroll to the command")
            try expectComposer(in: app, "long-command-\(name)-card-scrolled")
            box.swipeUp()
            Thread.sleep(forTimeInterval: 1)
            attach("long-command-\(name)-scrolled")
            let title = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Run this command?'")).firstMatch
            for _ in 0..<3 where !allow.isHittable {
                drag(title, by: -150)
                Thread.sleep(forTimeInterval: 1)
            }
            XCTAssertTrue(allow.isHittable, "\(name): Allow Once can't be scrolled back to")
            try expectComposer(in: app, "long-command-\(name)-answers")
        }
    }

    /// With the software keyboard up in the chat being left, by the toolbar and by the list.
    @MainActor
    func testANewChatWhileTheKeyboardIsUpShowsTheComposer() throws {
        let app = launch(["-HERMES_SEND", "hello there"])
        try waitForSent("hello there", in: app)
        for (via, open) in [("toolbar", newChatFromToolbar), ("list", newChatFromList)] {
            let field = try composerField(in: app)
            field.tap()
            field.typeText("half a thought")
            let keyboard = app.keyboards.firstMatch.waitForExistence(timeout: 5)
            attach("keyboard-\(keyboard ? "software" : "hardware")-before-\(via)")
            try open(app)
            try expectComposer(in: app, "keyboard-\(keyboard ? "software" : "hardware")-\(via)")
        }
    }

    /// Right after coming back from the Home Screen, with the model sheet open when it left, and
    /// after locking and unlocking.
    @MainActor
    func testANewChatAfterTheBackgroundShowsTheComposer() throws {
        let app = launch(["-HERMES_SEND", "hello there"])
        try waitForSent("hello there", in: app)

        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "home-screen-and-back")

        try openModelSheet(in: app)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        attach("sheet-back-from-home")
        closeModelSheet(in: app)
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "sheet-back-from-home-toolbar")

        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1)
        XCUIDevice.shared.press(.home)
        app.activate()
        try newChatFromList(in: app)
        try expectComposer(in: app, "lock-and-unlock-list")
    }

    /// After choosing another model for a chat, and in landscape and back.
    @MainActor
    func testANewChatAfterAModelChangeOrTurningShowsTheComposer() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"])
        // A new chat starts in the profile this device chose last, which another test may have
        // left on Research Buddy, whose one model leaves nothing to change to: start this one in
        // the gateway's own profile, whose list has many.
        XCTAssertTrue(newChat(in: app, profile: "default"), "New Chat didn't offer the profiles; start the mock with --cross-profile")
        let field = try composerField(in: app)
        field.tap()
        field.typeText("hello there")
        app.buttons["Send"].firstMatch.tap()
        try waitForSent("hello there", in: app)
        try openModelSheet(in: app)
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model: '")).firstMatch
        let before = picker.label
        let current = String(before.dropFirst("Model: ".count))
        let other = app.buttons.matching(NSPredicate(
            format: "NOT (label BEGINSWITH 'Model') AND NOT (label CONTAINS %@) AND NOT (label BEGINSWITH 'Gateway default') AND NOT (label IN {'Done', 'Refresh models', 'Add Key…', 'Sheet Grabber'}) AND NOT (label BEGINSWITH 'Show all')", current))
            .allElementsBoundByIndex.first { $0.isHittable && !$0.isSelected && $0.frame.minY > 150 && $0.frame.height >= 36 }
        XCTAssertNotNil(other, "no other model to choose")
        // Near a row's top, not its activation point: the reasoning controls pinned under the
        // list cover the lower half of the last rows, and a centre tap would land on them.
        other?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        closeModelSheet(in: app)
        try expect(timeout: 10, "the model didn't change (still \(before))") { picker.label != before }
        attach("model-changed")
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "model-changed-toolbar")

        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.5)
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "landscape-toolbar")
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 1.5)
        try expectComposer(in: app, "landscape-and-back")
    }

    /// During Talk, from the chat behind the minimised call. A simulator has no speech model, so
    /// the call stops at once ("Talk stopped") and stays up with End: the chat behind it is the same.
    @MainActor
    func testANewChatDuringTalkShowsTheComposer() throws {
        let app = launch(["-HERMES_TALK_TO", "hermes"])
        let end = app.buttons.matching(NSPredicate(format: "label IN {'End call', 'End'}")).firstMatch
        XCTAssertTrue(end.waitForExistence(timeout: 60), "no call")
        addTeardownBlock { @MainActor in
            guard app.state == .runningForeground, end.exists else { return }
            end.tap()
        }
        Thread.sleep(forTimeInterval: 2)
        attach("talk-call")
        let minimise = app.buttons["Minimise"].firstMatch
        XCTAssertTrue(minimise.waitForExistence(timeout: 10), "no Minimise")
        minimise.tap()
        Thread.sleep(forTimeInterval: 1)
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "talk-toolbar")
        try newChatFromList(in: app)
        try expectComposer(in: app, "talk-list")
        end.tap()
        XCTAssertTrue(end.waitForNonExistence(timeout: 10), "the call didn't end")
        try expectComposer(in: app, "talk-ended")
    }

    /// At the largest Dynamic Type size, by the toolbar and by the list.
    @MainActor
    func testANewChatAtTheLargestTextSizeShowsTheComposer() throws {
        let app = launch(["-HERMES_SEND", "hello there",
                          "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        try waitForSent("hello there", in: app)
        try newChatFromToolbar(in: app)
        try expectComposer(in: app, "largest-text-toolbar")
        try newChatFromList(in: app)
        try expectComposer(in: app, "largest-text-list")
    }

    /// The new chat remains in its chosen profile when its runtime has to be resumed.
    /// Run the mock with --cross-profile so the profile picker is available.
    @MainActor
    func testANewChatsChosenProfileSurvivesAReclaimedRuntime() async throws {
        let first = "Profile routing first \(UUID().uuidString)"
        let second = "Profile routing second \(UUID().uuidString)"
        let app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"])
        defer { app.terminate() }
        // New Chat asks for its profile before the chat exists (docs/inbox.md §9), and the chat
        // keeps that profile for good.
        XCTAssertTrue(newChat(in: app, profile: "researcher"), "New Chat didn't offer the profiles; start the mock with --cross-profile")
        XCTAssertTrue(chatHeader(in: app).waitForExistence(timeout: 15), "the chat didn't open")
        // The profile arrives with the chat's own routing, a moment after the bar draws it home;
        // it is named as the chat list names it, the profile's own name.
        try expect(timeout: 15, "the chat didn't start in researcher") {
            chatHeader(in: app).label.contains("researcher")
        }
        let firstField = try composerField(in: app)
        firstField.tap()
        firstField.typeText(first)
        app.buttons["Send"].firstMatch.tap()

        let bundle = Bundle(for: NewChatComposerUITests.self)
        let address = bundle.object(forInfoDictionaryKey: "HermesMockBackend") as? String ?? "http://127.0.0.1:19119"
        let backend = try XCTUnwrap(URL(string: address))
        let (pageData, _) = try await URLSession.shared.data(from: backend)
        let page = String(decoding: pageData, as: UTF8.self)
        let start = try XCTUnwrap(page.range(of: "__HERMES_SESSION_TOKEN__=\"")?.upperBound)
        let end = try XCTUnwrap(page[start...].firstIndex(of: "\""))
        let token = String(page[start..<end])
        func request(_ path: String, method: String = "GET") async throws -> [String: Any] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: path, relativeTo: backend)))
            request.httpMethod = method
            request.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        // A row's preview follows the newest message, so the chat is found by what was sent in it,
        // among the newest chats in that profile.
        var stored: String?
        for _ in 0..<60 {
            let list = try await request("api/profiles/sessions?limit=200")
            let rows = (list["sessions"] as? [[String: Any]] ?? [])
                .filter { $0["profile"] as? String == "researcher" }
                .sorted { ($0["started_at"] as? Double ?? 0) > ($1["started_at"] as? Double ?? 0) }
            for row in rows.prefix(4) {
                guard let candidate = row["id"] as? String else { continue }
                let transcript = try await request("api/sessions/\(candidate)/messages?profile=researcher")
                let messages = transcript["messages"] as? [[String: Any]] ?? []
                if messages.contains(where: { $0["role"] as? String == "user" && ($0["content"] as? String)?.contains(first) == true }) {
                    stored = candidate
                    break
                }
            }
            if stored != nil { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        let id = try XCTUnwrap(stored, "the first prompt was not stored")
        // Wait for the first answer before reclaiming the runtime.
        var messages: [[String: Any]] = []
        for _ in 0..<60 {
            let transcript = try await request("api/sessions/\(id)/messages?profile=researcher")
            messages = transcript["messages"] as? [[String: Any]] ?? []
            if messages.contains(where: { $0["role"] as? String == "assistant" }) { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertTrue(messages.contains { $0["role"] as? String == "assistant" })
        XCTAssertTrue(app.buttons["Stop"].waitForNonExistence(timeout: 30), "the first turn must finish before its runtime can be reclaimed")
        let reclaimed = try await request("api/mock/close-sessions", method: "POST")
        XCTAssertGreaterThan(reclaimed["closed"] as? Int ?? 0, 0, "the mock must actually reclaim a runtime")
        let field = try composerField(in: app)
        field.tap()
        field.typeText(second)
        app.buttons["Send"].firstMatch.tap()
        for _ in 0..<60 {
            let transcript = try await request("api/sessions/\(id)/messages?profile=researcher")
            messages = transcript["messages"] as? [[String: Any]] ?? []
            if messages.contains(where: { ($0["content"] as? String)?.contains(second) == true }) { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertEqual(messages.filter { $0["role"] as? String == "user" && ($0["content"] as? String)?.contains(first) == true }.count, 1)
        XCTAssertEqual(messages.filter { $0["role"] as? String == "user" && ($0["content"] as? String)?.contains(second) == true }.count, 1,
                       "resuming must send the second prompt to the same profile and stored chat")
        attach("chosen-profile-after-runtime-reclaimed")
    }

    /// New Chat asks which profile first, from a menu on the compose button (`docs/inbox.md` §9),
    /// and the chat opens with that profile's own models. Run the mock with --cross-profile.
    @MainActor
    func testNewChatsProfileMenuOpensTheChatWithThatProfilesModels() throws {
        let app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"])
        defer { app.terminate() }
        // iOS 26 floats the compose circle over the list; from iOS 27 it is the tab bar's
        // prominent tab, which the bar reports by its title.
        let floating = app.buttons["tab.compose"].firstMatch
        let prominent = app.tabBars.buttons["New Chat"].firstMatch
        // Wait for either: iOS 26's round button, or iOS 27's prominent tab.
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline, !floating.exists, !prominent.exists { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertTrue(floating.exists || prominent.exists, "no compose button")
        let compose = floating.exists ? floating : prominent
        // The menu needs the roster's profiles, read once Bot Mode connects.
        let researcher = app.buttons["newChat.profile.researcher"].firstMatch
        var opened = false
        for _ in 0..<20 {
            compose.tap()
            if researcher.waitForExistence(timeout: 3) { opened = true; break }
            // Without the menu the tap opened a plain new chat: back to the list and try again.
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap() }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(opened, "New Chat didn't offer the profiles; start the mock with --cross-profile")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'newChat.profile.'"))
        XCTAssertGreaterThanOrEqual(rows.count, 2, "the menu lists every profile")
        attach("new-chat-profile-menu")
        researcher.tap()

        // The chat starts in Research Buddy (the "researcher" profile), its top bar naming that
        // profile, and its composer's chip naming that profile's default model.
        XCTAssertTrue(chatHeader(in: app).waitForExistence(timeout: 15), "the chat didn't open")
        try expect(timeout: 15, "the chat didn't start in researcher") {
            chatHeader(in: app).label.contains("researcher")
        }
        let model = app.buttons["Model: Hermes 4 70B"].firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 20), "the title didn't show Research Buddy's default model")
        model.tap()
        // Only Research Buddy's provider: none of the gateway's own list.
        XCTAssertTrue(app.staticTexts["Nous Portal"].waitForExistence(timeout: 10) || app.buttons.matching(NSPredicate(format: "label CONTAINS 'Hermes 4 70B'")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts["OpenRouter"].exists, "the gateway's own providers showed in another profile's list")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Claude Sonnet'")).firstMatch.exists)
        attach("new-chat-researcher-models")
    }

    /// Screenshots of the three menus the compose circle and the chat screen's pencil open, in
    /// dark mode: they are drawn by the app now, with no popover arrow to square a corner.
    @MainActor
    func testProfileMenusLookLikeTheBotTabsNewMenu() throws {
        let phone = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = phone }
        XCUIDevice.shared.appearance = .dark
        let app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"])
        defer { app.terminate() }
        let floating = app.buttons["tab.compose"].firstMatch
        let prominent = app.tabBars.buttons["New Chat"].firstMatch
        XCTAssertTrue(floating.waitForExistence(timeout: 60) || prominent.waitForExistence(timeout: 5), "no compose button")
        func compose() -> XCUIElement { floating.exists ? floating : prominent }
        let researcher = app.buttons["newChat.profile.researcher"].firstMatch
        var opened = false
        for _ in 0..<20 {
            compose().tap()
            if researcher.waitForExistence(timeout: 3) { opened = true; break }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap() }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(opened)
        Thread.sleep(forTimeInterval: 1)
        attach("menu-chats-profiles")
        researcher.tap()
        Thread.sleep(forTimeInterval: 2)

        // The chat screen's pencil.
        let pencil = app.buttons["New chat"].firstMatch
        XCTAssertTrue(pencil.waitForExistence(timeout: 15))
        pencil.tap()
        Thread.sleep(forTimeInterval: 1.5)
        attach("menu-chat-pencil")
        pencil.tap()
        Thread.sleep(forTimeInterval: 1)

        // The Bot tab's New panel, from the same circle.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        Thread.sleep(forTimeInterval: 1)
        app.tabBars.buttons["Bots"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1.5)
        let plus = app.tabBars.buttons["New"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "no New on the Bot tab")
        plus.tap()
        XCTAssertTrue(app.buttons["New Bot"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        attach("menu-bots-new")
    }

    /// A second tap on the circle while its panel is up must not leave a black screen, and
    /// changing tab must close the panel (`docs/inbox.md` §9).
    @MainActor
    func testTheComposePanelClosesOnASecondTapAndOnATabChange() throws {
        let app = launch(["-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"])
        defer { app.terminate() }
        let floating = app.buttons["tab.compose"].firstMatch
        let prominent = app.tabBars.buttons["New Chat"].firstMatch
        XCTAssertTrue(floating.waitForExistence(timeout: 60) || prominent.waitForExistence(timeout: 5), "no compose button")
        func compose() -> XCUIElement { floating.exists ? floating : prominent }
        let researcher = app.buttons["newChat.profile.researcher"].firstMatch
        var opened = false
        for _ in 0..<20 {
            compose().tap()
            if researcher.waitForExistence(timeout: 3) { opened = true; break }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap() }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(opened)
        Thread.sleep(forTimeInterval: 1)
        attach("panel-open")
        compose().tap()
        Thread.sleep(forTimeInterval: 1.5)
        attach("panel-second-tap")
        XCTAssertFalse(researcher.exists, "a second tap didn't close the panel")
        XCTAssertTrue(app.staticTexts["All Profiles"].waitForExistence(timeout: 5) || app.cells.firstMatch.exists,
                      "the list is gone: a black screen")
        // Open again, then change tab: the panel must go.
        if !researcher.exists { compose().tap() }
        XCTAssertTrue(researcher.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        let bots = app.tabBars.buttons["Bots"].firstMatch
        XCTAssertTrue(bots.waitForExistence(timeout: 5))
        bots.tap()
        Thread.sleep(forTimeInterval: 1.5)
        attach("panel-tab-change")
        XCTAssertFalse(researcher.exists, "the panel stayed open across a tab change")
    }

    // MARK: Helpers

    /// The composer's field, typed into and on screen above the keyboard, and the composer's
    /// trailing button with it: a bar that keeps its room and draws nothing has neither.
    @MainActor
    private func expectComposer(in app: XCUIApplication, _ name: String) throws {
        let field = try composerField(in: app)
        try expect(timeout: 10, "\(name): the composer's field isn't on screen") { field.isHittable }
        let window = app.windows.firstMatch.frame
        let keyboardTop = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame.minY : window.maxY
        XCTAssertTrue(field.frame.height >= 20 && field.frame.minY >= window.minY && field.frame.maxY <= keyboardTop + 1,
                      "\(name): the composer's field sits at \(field.frame), outside \(window) above \(keyboardTop)")
        // Stop while a turn runs (the chat with the card), Talk or Send otherwise.
        let action = app.buttons.matching(NSPredicate(format: "label IN {'Talk', 'Send', 'Stop'}")).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5) && action.isHittable, "\(name): no Talk, Send or Stop button")
        attach(name)
    }

    /// The top bar's title and, under it, the profile (`ChatHeaderTitle`): one element, not a
    /// control.
    @MainActor
    private func chatHeader(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["chatHeaderTitle"].firstMatch
    }

    @MainActor
    private func composerField(in app: XCUIApplication) throws -> XCUIElement {
        let view = app.textViews.firstMatch
        if view.waitForExistence(timeout: 15) { return view }
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.exists, "no composer field")
        return field
    }

    @MainActor
    private func waitForSent(_ text: String, in app: XCUIApplication) throws {
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 60), "the chat didn't open")
        Thread.sleep(forTimeInterval: 1)
    }

    @MainActor
    private func newChatFromToolbar(in app: XCUIApplication) throws {
        let button = app.buttons["New chat"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 15), "no New chat in the toolbar")
        button.tap()
        // With profiles, the pencil asks which one the chat runs in first; this one goes in the
        // gateway's own.
        let own = app.buttons["newChat.profile.default"].firstMatch
        if own.waitForExistence(timeout: 2) { own.tap() }
        Thread.sleep(forTimeInterval: 1)
    }

    /// New Chat on the chat list: in the drawer behind Show Sidebar on builds that have one,
    /// otherwise on the list the back button returns to.
    @MainActor
    private func newChatFromList(in app: XCUIApplication) throws {
        let drawer = app.buttons["Show sidebar"].firstMatch
        if drawer.exists {
            drawer.tap()
            let row = app.buttons["New Chat"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), "no New Chat in the drawer")
            Thread.sleep(forTimeInterval: 0.5)
            row.tap()
        } else {
            let compose = app.buttons["sidebar.compose"].firstMatch
            if !compose.isHittable, UIDevice.current.userInterfaceIdiom == .phone {
                let back = app.navigationBars.buttons.element(boundBy: 0)
                XCTAssertTrue(back.waitForExistence(timeout: 10), "no back button")
                back.tap()
            }
            XCTAssertTrue(compose.waitForExistence(timeout: 10), "no New Chat on the chat list")
            // In Bots mode the list's compose button makes Bots, so a new chat starts from Chats.
            let chats = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chats'")).firstMatch
            if compose.label == "New", chats.exists {
                chats.tap()
                try expect(timeout: 5, "the list didn't switch to Chats") { compose.label == "New Chat" }
            }
            try expect(timeout: 5, "New Chat isn't on screen") { compose.isHittable }
            compose.tap()
        }
        Thread.sleep(forTimeInterval: 1)
    }

    /// New Chat from the list, choosing `profile` from its menu (`docs/inbox.md` §9): the round
    /// button on iOS 26, the bar's prominent tab from iOS 27. The menu needs the roster's profiles,
    /// read once Bot Mode connects, so it retries until they arrive.
    @MainActor
    private func newChat(in app: XCUIApplication, profile: String) -> Bool {
        let floating = app.buttons["tab.compose"].firstMatch
        let prominent = app.tabBars.buttons["New Chat"].firstMatch
        // A chat opened over the list (the app reopens what it showed last): New Chat is behind it.
        if !floating.exists, !prominent.exists, app.textViews.firstMatch.exists {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline, !floating.exists, !prominent.exists { Thread.sleep(forTimeInterval: 0.5) }
        let row = app.buttons["newChat.profile.\(profile)"].firstMatch
        for _ in 0..<20 {
            if floating.exists {
                floating.tap()
            } else if prominent.exists {
                prominent.tap()
            } else {
                return false
            }
            if row.waitForExistence(timeout: 3) {
                row.tap()
                return true
            }
            // Without the menu the tap opened a plain new chat: back to the list and try again.
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap() }
            Thread.sleep(forTimeInterval: 1)
        }
        return false
    }

    /// Opens the first chat with a message in it, from wherever the list is.
    @MainActor
    private func openFirstChat(in app: XCUIApplication) throws {
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'approve the cleanup'")).firstMatch
        let drawer = app.buttons["Show sidebar"].firstMatch
        var turned = false
        if drawer.exists {
            drawer.tap()
        } else if UIDevice.current.userInterfaceIdiom == .phone {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        } else if !row.exists {
            // An upright iPad puts the sidebar away; turned, it sits beside the chat.
            XCUIDevice.shared.orientation = .landscapeLeft
            turned = true
        }
        XCTAssertTrue(row.waitForExistence(timeout: 15), "no row for the chat with the card")
        row.tap()
        Thread.sleep(forTimeInterval: 1)
        if turned {
            XCUIDevice.shared.orientation = .portrait
            Thread.sleep(forTimeInterval: 1.5)
        }
    }

    @MainActor
    private func openModelSheet(in app: XCUIApplication) throws {
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model: '")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 15), "no model picker")
        picker.tap()
        XCTAssertTrue(app.navigationBars["Model"].waitForExistence(timeout: 10), "the model sheet didn't open")
        Thread.sleep(forTimeInterval: 1)
    }

    @MainActor
    private func closeModelSheet(in app: XCUIApplication) {
        let done = app.navigationBars["Model"].buttons["Done"]
        if done.exists { done.tap() }
        _ = app.navigationBars["Model"].waitForNonExistence(timeout: 5)
    }

    @MainActor
    private func expect(timeout: TimeInterval, _ message: @autoclosure () -> String, _ check: () -> Bool) throws {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline, !check() { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertTrue(check(), message())
    }

    /// Drags from the middle of an element by `dy` points. A coordinate drag, because on a turned
    /// iPhone the card's texts are drawn but read an empty visible frame in its clipped scroll
    /// view, so XCUITest refuses to swipe them.
    @MainActor
    private func drag(_ element: XCUIElement, by dy: CGFloat) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func launch(_ arguments: [String], checklist: Bool = true) -> XCUIApplication {
        let bundle = Bundle(for: NewChatComposerUITests.self)
        func setting(_ key: String, _ fallback: String) -> String {
            (bundle.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        }
        let app = XCUIApplication()
        app.launchArguments = [
            "-HERMES_BOOTSTRAP_URL", setting("HermesMockGateway", "http://127.0.0.1:18642"),
            "-HERMES_BOOTSTRAP_KEY", "dev-key-0123456789abcdef",
            "-HERMES_BOOTSTRAP_BACKEND", setting("HermesMockBackend", "http://127.0.0.1:19119"),
            "-HERMES_TIPS", "hide", "-HERMES_WHATS_NEW", "NO", "-HERMES_PASTEBOARD", "none",
            "-push.primeDeclines", "2", "-welcome.checklist.hidden", checklist ? "NO" : "YES",
        ] + arguments
        app.launch()
        // The ask to install the app's plugin, on a fresh install.
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 5) { notNow.tap() }
        return app
    }
}
