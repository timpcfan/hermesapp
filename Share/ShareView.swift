import HermesKit
import SwiftUI

/// The share extension's screen (`docs/share.md` §2, mockups A/B): what was shared, where it goes,
/// and a note. Native controls throughout; nothing is sent from here.
struct ShareView: View {
    @Bindable var model: ShareModel
    /// Saves the share and asks the system to open the app.
    let onContinue: () -> Void
    /// Closes the extension.
    let onDone: () -> Void
    let onCancel: () -> Void
    @FocusState private var noteFocused: Bool

    var body: some View {
        NavigationStack {
            switch model.phase {
            case .choosing, .saving:
                form
                    .navigationTitle(String(localized: "Send to Hermes"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(String(localized: "Cancel"), action: onCancel)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(String(localized: "Continue"), action: onContinue)
                                .disabled(!model.canContinue)
                        }
                    }
            case .saved(let appOpened):
                outcome(
                    symbol: "tray.and.arrow.down",
                    title: String(localized: "Saved to Hermes"),
                    text: appOpened
                        ? String(localized: "Opening Hermes. You can still change it before you send.")
                        : String(localized: "Open Hermes to send it. It's waiting in the composer, and nothing is sent until you tap Send."),
                    button: String(localized: "Done"),
                    action: onDone
                )
            case .failed(let message):
                outcome(
                    symbol: "exclamationmark.triangle",
                    title: String(localized: "Couldn't Save"),
                    text: message,
                    button: String(localized: "OK"),
                    action: onCancel
                )
            }
        }
        .task { await model.load() }
    }

    // MARK: The form

    private var form: some View {
        List {
            Section(String(localized: "Attachments · \(model.rows.filter(\.isAdded).count)")) {
                ForEach(model.rows) { row in
                    HStack(spacing: 12) {
                        Image(systemName: row.symbol)
                            .font(.title3)
                            .foregroundStyle(row.isAdded ? .secondary : .tertiary)
                            .frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(row.detail)
                                .font(.caption)
                                .foregroundStyle(row.isAdded ? .secondary : Color.red)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            Section(String(localized: "Destination")) {
                if let notice = model.snapshotNotice {
                    Text(notice)
                        .foregroundStyle(.secondary)
                } else {
                    if model.gateways.count > 1 {
                        Picker(String(localized: "Gateway"), selection: $model.gatewayID) {
                            ForEach(model.gateways, id: \.id) { gateway in
                                Text(gateway.name).tag(Optional(gateway.id))
                            }
                        }
                    }
                    Picker(String(localized: "Profile"), selection: $model.profile) {
                        ForEach(model.profiles, id: \.name) { profile in
                            // The gateway's own profile is marked, as it is in the app's New Chat menu.
                            Text(profile.isHome ? String(localized: "\(profile.name)  Default") : profile.name)
                                .tag(Optional(profile.name))
                        }
                    }
                    if let bot = model.botChat {
                        Picker(String(localized: "Send to"), selection: $model.destination) {
                            Text(String(localized: "New chat")).tag(ShareManifest.Destination.newChat)
                            Text(String(localized: "Bot Chat · \(bot.title)")).tag(ShareManifest.Destination.botChat(bot.profile))
                        }
                    } else {
                        // This profile has no Bot Chat: a new chat is the only place it can go.
                        LabeledContent(String(localized: "Send to")) {
                            Text(String(localized: "New chat"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                TextField(String(localized: "What should Hermes do with it? (optional)"), text: $model.note, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($noteFocused)
            } header: {
                Text(String(localized: "Note"))
            } footer: {
                Text(String(localized: "“Continue” opens Hermes. You can still change everything before you send."))
            }
        }
        .overlay {
            if model.phase == .saving {
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
            }
        }
    }

    // MARK: Saved, or not

    private func outcome(symbol: String, title: String, text: String, button: String, action: @escaping () -> Void) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(text)
        } actions: {
            Button(button, action: action)
                .buttonStyle(.borderedProminent)
        }
        .navigationTitle(String(localized: "Send to Hermes"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
