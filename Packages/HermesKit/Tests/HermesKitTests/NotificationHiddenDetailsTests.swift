import Foundation
@testable import HermesPush
import Testing
import UserNotifications

/// Show Message Text off hides the request in the long-pressed notification too, and no action
/// can approve or choose what the person never saw (`docs/notifications.md` §2 Hidden details, §3).
@Suite struct NotificationHiddenDetailsTests {
    static let now = Date(timeIntervalSince1970: 1_792_000_000)

    static func approval() -> PushNotice {
        var notice = PushNotice(
            kind: .approval, id: "r1", title: "Hermes needs your OK", body: "Open Hermes to answer.",
            subtitle: "Disk cleanup", summary: "Disk cleanup", sessionID: "s1", requestID: "req-1",
            expiresAt: now.addingTimeInterval(300), command: "rm -rf ~/snapshots/2026-0[1-8]-*",
            detail: "recursive delete"
        )
        notice.bot = "Ada"
        return notice
    }

    static func venueApproval() -> PushNotice {
        var notice = PushNotice(
            kind: .approval, id: "r2", title: "Hermes needs your OK", body: "Open Hermes to answer.",
            summary: "Home Server setup", sessionID: "s2", requestID: "req-2", command: "brew upgrade"
        )
        notice.bot = "Ada"
        return notice
    }

    static func question(choices: [String] = ["Postgres", "SQLite"]) -> PushNotice {
        var notice = PushNotice(
            kind: .question, id: "q1", body: "Which database should I use?", summary: "Migration", sessionID: "s3"
        )
        notice.questions = [.init(question: "Which database should I use?", choices: choices)]
        return notice
    }

    static func multiQuestion() -> PushNotice {
        var notice = PushNotice(
            kind: .question, id: "q2", body: "Which database should I use?", summary: "Migration", sessionID: "s4"
        )
        notice.questions = [
            .init(question: "Which database should I use?", choices: ["Postgres", "SQLite"]),
            .init(question: "Which region?"),
        ]
        notice.expiresAt = now.addingTimeInterval(-1)
        return notice
    }

    static func card() -> PushNotice {
        var notice = PushNotice(
            kind: .cardNeedsYou, id: "c1", body: "Which category: Developer Tools or Productivity?",
            summary: "Write the App Store listing"
        )
        notice.cardTitle = "Write the App Store listing"
        notice.bot = "Ada"
        return notice
    }

    static func memorySave() -> PushNotice {
        var notice = PushNotice(
            kind: .approval, id: "m1", body: "Vegetarian.",
            command: "Vegetarian; avoids flights after 21:00.",
            detail: "Save to memory: add to user profile"
        )
        notice.category = "MEMORY"
        return notice
    }

    @Test func collapsedNotificationStaysHidden() {
        let content = UNMutableNotificationContent()
        let presentation = NoticePresentation(
            Self.approval(), gatewayName: "Home Server", slot: 2, showDetails: .never
        )
        presentation.apply(to: content)
        #expect(presentation.hidesDetails)
        #expect(content.title == "Hermes")
        #expect(content.subtitle.isEmpty)
        #expect(content.body == "Needs your OK on Home Server")
        #expect(!content.body.contains("rm -rf"))
        // The category stays per gateway slot for its hidden-preview placeholder; the actions it
        // carries are dropped when it's registered with Show Message Text off.
        #expect(content.categoryIdentifier == "APPROVAL.2")
    }

    @Test func hiddenDetailsReplaceTheExpandedRequest() {
        let expansion = NotificationExpansion(
            notice: Self.approval(), gatewayName: "Home Server", slot: 2,
            showDetails: .never, now: Self.now
        )
        #expect(expansion == .hidden(title: "Hermes", body: "Needs your OK on Home Server"))

        let question = NotificationExpansion(
            notice: Self.question(), gatewayName: "Home Server", slot: 2,
            showDetails: .never, now: Self.now
        )
        #expect(question == .hidden(title: "Hermes", body: "Has a question on Home Server"))

        let card = NotificationExpansion(
            notice: Self.card(), gatewayName: "Home Server", slot: 2,
            showDetails: .never, now: Self.now
        )
        #expect(card == .hidden(title: "Hermes", body: "A card needs you on Home Server"))

        let memory = NotificationExpansion(
            notice: Self.memorySave(), gatewayName: "Home Server", slot: 2,
            showDetails: .never, now: Self.now
        )
        #expect(memory == .hidden(title: "Hermes", body: "Wants to remember something on Home Server"))
    }

    @Test func normalAndUnlockedDetailsStillShowTheRequest() {
        let visible = NotificationExpansion(
            notice: Self.approval(), gatewayName: "Home Server", slot: 2,
            showDetails: .always, now: Self.now
        )
        let unlocked = NotificationExpansion(
            notice: Self.approval(), gatewayName: "Home Server", slot: 2,
            showDetails: .unlocked, now: Self.now
        )
        #expect(unlocked == visible)
        guard case .request(let detail) = visible else {
            Issue.record("Expected the request details")
            return
        }
        #expect(detail.heading == "Run this command?")
        #expect(detail.context == "Disk cleanup · Home Server")
        #expect(detail.command == "rm -rf ~/snapshots/2026-0[1-8]-*")
        #expect(detail.risk == "Recursive delete")
        #expect(detail.cardBody == nil && detail.questionsNote == nil)
        #expect(detail.footer == Self.approval().expiryText(now: Self.now))

        let question = NotificationExpansion(
            notice: Self.multiQuestion(), gatewayName: "Home Server", slot: 2,
            showDetails: .always, now: Self.now
        )
        guard case .request(let questionDetail) = question else {
            Issue.record("Expected the question details")
            return
        }
        #expect(questionDetail.heading == "Which database should I use?")
        #expect(questionDetail.context == "Migration · Home Server")
        #expect(questionDetail.command == nil && questionDetail.risk == nil && questionDetail.cardBody == nil)
        #expect(questionDetail.questionsNote == "2 questions. Answer the first here, or open Hermes for all of them.")
        #expect(questionDetail.footer == "This question has expired.")

        let card = NotificationExpansion(
            notice: Self.card(), gatewayName: "Home Server", slot: 2,
            showDetails: .always, now: Self.now
        )
        guard case .request(let cardDetail) = card else {
            Issue.record("Expected the card details")
            return
        }
        #expect(cardDetail.heading == "Ada needs you")
        #expect(cardDetail.context == "Write the App Store listing · Home Server")
        #expect(cardDetail.cardBody == "Which category: Developer Tools or Productivity?")
        #expect(cardDetail.footer == "Reply answers it on the card, and the card goes back to Ready.")
    }

    @Test func hiddenDetailsOfferNoChoicesOrQuickApprovalActions() {
        let approval = Self.venueApproval()
        #expect(NotificationExpansion.actions(for: approval, showDetails: .never).isEmpty)
        #expect(NotificationExpansion.actions(for: approval, showDetails: .always).map(\.identifier)
            == ["approval.once", "approval.deny", "approval.more"])

        let question = Self.question()
        #expect(NotificationExpansion.actions(for: question, showDetails: .never).isEmpty)
        #expect(NotificationExpansion.actions(for: question, showDetails: .always).map(\.identifier)
            == ["question.choice.0", "question.choice.1", "reply"])

        let card = Self.card()
        #expect(NotificationExpansion.actions(for: card, showDetails: .never).isEmpty)
        #expect(NotificationExpansion.actions(for: card, showDetails: .always).map(\.identifier) == ["reply", "open"])

        let memory = Self.memorySave()
        #expect(NotificationExpansion.actions(for: memory, showDetails: .never).isEmpty)
        #expect(NotificationExpansion.actions(for: memory, showDetails: .always).map(\.identifier)
            == ["memory.save", "memory.dontsave"])

        // A reused extension asking for the next notification gets its own actions, never the
        // previous question's choices.
        let next = NotificationExpansion.actions(for: approval, showDetails: .never)
        #expect(next.isEmpty)
    }

    @Test func hiddenDetailsRegisterCategoriesWithoutActions() {
        let slots = [2: "Home Server"]
        let localQuestion = ["QUESTION.local.q1": ["Postgres", "SQLite"]]
        let hidden = NotificationCatalog.categories(
            slots: slots, questionChoices: localQuestion, showDetails: .never
        )
        for identifier in [
            "APPROVAL.2", "QUESTION.2", "REPLY.2", "MESSAGE.2", "TASK.2", "MEMORY.2",
            "CARD.2", "BOARD.2", "QUESTION.local.q1",
        ] {
            let category = hidden.first { $0.identifier == identifier }
            #expect(category != nil, "Missing \(identifier)")
            #expect(category?.actions.isEmpty == true, "\(identifier) still offers actions")
        }
        #if os(iOS)
        // The slot categories stay for a locked phone's hidden preview, which names the gateway.
        #expect(hidden.first { $0.identifier == "APPROVAL.2" }?.hiddenPreviewsBodyPlaceholder
            == "Needs your OK on Home Server")
        #endif

        let shown = NotificationCatalog.categories(
            slots: slots, questionChoices: localQuestion, showDetails: .always
        )
        #expect(shown.first { $0.identifier == "APPROVAL.2" }?.actions.map(\.identifier)
            == ["approval.once", "approval.deny", "approval.more"])
        #expect(shown.first { $0.identifier == "MEMORY.2" }?.actions.map(\.identifier)
            == ["memory.save", "memory.dontsave"])
        #expect(shown.first { $0.identifier == "QUESTION.local.q1" }?.actions.map(\.identifier)
            == ["question.choice.0", "question.choice.1", "reply"])
        // With Show Previews at When Unlocked the text appears once unlocked, so actions stay.
        let unlocked = NotificationCatalog.categories(showDetails: .unlocked)
        #expect(unlocked.first { $0.identifier == "APPROVAL" }?.actions.count == 3)
    }

    @Test func showedRequiresDetailsThatWereActuallyDisplayed() {
        let approval = Self.venueApproval()
        let shownHidden = NoticePresentation(approval, gatewayName: "Home Server", slot: 2, showDetails: .never)
        #expect(shownHidden.hidesDetails)
        #expect(!shownHidden.matchesShownBody(shownHidden.body))

        let shown = NoticePresentation(approval, gatewayName: "Home Server", slot: 2, showDetails: .always)
        #expect(shown.matchesShownBody(shown.body))
        #expect(!shown.matchesShownBody("Open Hermes to answer."))
        #expect(!shown.matchesShownBody("Open Hermes to see it."))
        #expect(!shown.matchesShownBody(shownHidden.body))
        #expect(!shownHidden.matchesShownBody(shown.body))

        let unlocked = NoticePresentation(approval, gatewayName: "Home Server", slot: 2, showDetails: .unlocked)
        #expect(unlocked.matchesShownBody(unlocked.body))

        let question = Self.question()
        let hiddenQuestion = NoticePresentation(question, gatewayName: "Home Server", slot: 2, showDetails: .never)
        #expect(!hiddenQuestion.matchesShownBody(hiddenQuestion.body))
        let visibleQuestion = NoticePresentation(question, gatewayName: "Home Server", slot: 2, showDetails: .always)
        #expect(visibleQuestion.matchesShownBody(visibleQuestion.body))
        #expect(!visibleQuestion.matchesShownBody("Open Hermes to answer."))

        for notice in [Self.memorySave(), Self.card()] {
            let hidden = NoticePresentation(notice, gatewayName: "Home Server", slot: 2, showDetails: .never)
            #expect(!hidden.matchesShownBody(hidden.body))
            let visible = NoticePresentation(notice, gatewayName: "Home Server", slot: 2, showDetails: .always)
            #expect(visible.matchesShownBody(visible.body))
        }
    }
}
