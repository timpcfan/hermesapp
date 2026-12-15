import HermesPush
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The long-pressed approval or question (`blocks/notifications.elyx` `notificationExpanded`,
/// `notificationExpandedQuestion`): the command, its risk and how long is left, or the question.
/// A question's choices become its actions (`notificationActionsQuestion`), each answering in
/// the background; the system menu can't hold more, so the rest stay in the app. With Show
/// Message Text off (`notificationHidden`), it shows only the kind and the gateway and offers no
/// actions, so nothing is approved or chosen blind (`docs/notifications.md` §2 Hidden details).
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private var host: UIHostingController<RequestDetail>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        let shared = PushShared.current
        let expansion: NotificationExpansion
        let actions: [UNNotificationAction]
        // What the envelope says, never the plain copy beside it, which the relay could have
        // written (`NotificationDelegate.notice(from:isRemote:)` in the app).
        if let envelope = PushEnvelope(payload: content.userInfo[PushUserInfo.envelope]),
           let opened = shared.open(envelope) {
            var notice = opened.notice
            notice.nameBot(chats: shared.botChats(gateway: opened.gateway.appID), names: shared.botNames(gateway: opened.gateway.appID))
            let showDetails = shared.preferences.showDetails
            expansion = NotificationExpansion(
                notice: notice, gatewayName: opened.gateway.name, slot: opened.gateway.slot,
                showDetails: showDetails
            )
            actions = NotificationExpansion.actions(for: notice, showDetails: showDetails)
        } else {
            extensionContext?.notificationActions = []
            // A reused extension must not keep the previous notice's details on screen.
            guard host != nil else { return }
            expansion = .unavailable
            actions = []
        }
        // This controller can be reused for the next notification in the same thread: replace
        // both its content and its actions every time, never keeping the previous request's.
        let detail = RequestDetail(expansion: expansion)
        if let host {
            host.rootView = detail
        } else {
            let host = UIHostingController(rootView: detail)
            host.view.backgroundColor = .clear
            host.sizingOptions = [.preferredContentSize]
            addChild(host)
            host.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: view.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            host.didMove(toParent: self)
            self.host = host
        }
        extensionContext?.notificationActions = actions
        host?.view.layoutIfNeeded()
        preferredContentSize = host?.view.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude)) ?? preferredContentSize
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        preferredContentSize = container.preferredContentSize
    }
}

/// The expanded request, drawn on the system's notification material.
struct RequestDetail: View {
    let expansion: NotificationExpansion

    var body: some View {
        switch expansion {
        case .hidden(let title, let body):
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(body)
                    .font(.body)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        case .request(let detail):
            request(detail)
        case .unavailable:
            EmptyView()
        }
    }

    private func request(_ detail: NotificationExpansion.Request) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(detail.heading)
                    .font(.headline)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if !detail.context.isEmpty {
                    Text(detail.context)
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            if let command = detail.command {
                VStack(alignment: .leading, spacing: 8) {
                    Text(command)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(Palette.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let risk = detail.risk {
                        Label(risk, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.warning)
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.surface, in: .rect(cornerRadius: 14))
            }
            if let body = detail.cardBody {
                Text(body)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.surface, in: .rect(cornerRadius: 14))
            }
            if let note = detail.questionsNote {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
            }
            Text(detail.footer)
                .font(.caption)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
