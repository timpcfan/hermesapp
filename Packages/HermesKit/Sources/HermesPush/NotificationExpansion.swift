import Foundation
import UserNotifications

/// What the long-pressed notification shows, and which actions it offers, under Settings →
/// Notifications → Show Message Text (`docs/notifications.md` §2 Hidden details, §3).
public enum NotificationExpansion: Sendable, Equatable {
    /// Show Message Text is off: only the kind and the gateway, as the banner says.
    case hidden(title: String, body: String)
    /// The request itself: command and risk, question, or card body, with its context and footer.
    case request(Request)
    /// The notice couldn't be opened with this device's key: show nothing.
    case unavailable

    public struct Request: Sendable, Equatable {
        public var heading: String
        public var context: String
        public var command: String?
        public var risk: String?
        public var cardBody: String?
        public var questionsNote: String?
        public var footer: String
    }

    public init(
        notice: PushNotice, gatewayName: String?, slot: Int?,
        showDetails: PushPreferences.ShowDetails, now: Date = .now
    ) {
        let presentation = NoticePresentation(
            notice, gatewayName: gatewayName, slot: slot, showDetails: showDetails
        )
        guard !presentation.hidesDetails else {
            self = .hidden(title: presentation.title, body: presentation.body)
            return
        }
        let heading: String
        switch notice.kind {
        case .approval:
            heading = (notice.command?.isEmpty ?? true)
                ? String(localized: "\(notice.bot ?? "Hermes") needs your permission", bundle: .module)
                : String(localized: "Run this command?", bundle: .module)
        case .question:
            heading = notice.questions.first?.question ?? notice.body
        case .cardNeedsYou:
            heading = String(localized: "\(notice.bot ?? "Hermes") needs you", bundle: .module)
        default:
            heading = notice.title
        }
        let place = notice.kind == .cardNeedsYou
            ? (notice.cardTitle ?? notice.summary)
            : (notice.summary.isEmpty ? notice.subtitle : notice.summary)
        let context = [place, gatewayName ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let command: String? = notice.kind == .approval
            ? notice.command.flatMap { $0.isEmpty ? nil : $0 }
            : nil
        let risk: String? = if notice.kind == .approval,
            let detail = notice.detail?.trimmingCharacters(in: .whitespaces), !detail.isEmpty {
            detail.prefix(1).uppercased() + detail.dropFirst()
        } else {
            nil
        }
        let cardBody: String? = notice.kind == .cardNeedsYou && !notice.body.isEmpty ? notice.body : nil
        let questionsNote: String? = notice.kind == .question && notice.questions.count > 1
            ? String(localized: "\(notice.questions.count) questions. Answer the first here, or open Hermes for all of them.", bundle: .module)
            : nil
        let footer: String
        if notice.kind == .cardNeedsYou {
            footer = String(localized: "Reply answers it on the card, and the card goes back to Ready.", bundle: .module)
        } else if notice.kind == .question {
            footer = notice.isExpired(now: now)
                ? String(localized: "This question has expired.", bundle: .module)
                : String(localized: "Hermes is waiting for your answer.", bundle: .module)
        } else {
            footer = notice.expiryText(now: now) ?? String(localized: "Hermes is paused until you answer.", bundle: .module)
        }
        self = .request(Request(
            heading: heading, context: context, command: command, risk: risk,
            cardBody: cardBody, questionsNote: questionsNote, footer: footer
        ))
    }

    /// The actions the long-pressed notification offers: a question's choices become its actions.
    /// With details hidden it offers none, so nothing is approved or chosen blind; tapping the
    /// notification still opens the app.
    public static func actions(
        for notice: PushNotice, showDetails: PushPreferences.ShowDetails
    ) -> [UNNotificationAction] {
        guard showDetails != .never else { return [] }
        return NotificationCatalog.actions(for: NoticePresentation.category(for: notice), choices: notice.actionChoices)
    }
}
