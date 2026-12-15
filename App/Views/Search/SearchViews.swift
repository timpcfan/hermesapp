import HermesKit
import SwiftUI

// Search results (`docs/search.md`, `screens/iphone/drawer.elyx` → `drawerSearch`): the chat list on
// iPhone and the sidebar on iPad and Mac show these in place of the history while searching.

/// The filter chips, the count line, then one row per chat.
struct SearchResultsSection: View {
    let workspace: BotWorkspace

    private var search: ChatSearch { workspace.search }

    var body: some View {
        SearchChips(search: search, workspace: workspace)
            .modifier(SidebarRowInsets())
        if let line = statusLine {
            HStack(spacing: 6) {
                Text(line)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(search.reach == .fullText || search.reach == .titlesFirst ? Theme.secondaryText : Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if search.isLoading { Spinner(size: .mini) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .padding(.bottom, 6)
            .modifier(SidebarRowInsets())
            .accessibilityAddTraits(.updatesFrequently)
        }
        Group {
            ForEach(search.hits) { hit in
                SearchResultRow(hit: hit, time: search.time(of: hit), place: search.place(of: hit),
                                runs: search.runs(of: hit), isSelected: isSelected(hit)) {
                    workspace.open(hit)
                }
            }
        }
        // The previous results stay, dimmed, while the next ones load.
        .opacity(search.isLoading && search.showsEarlierQuery ? 0.5 : 1)
        .animation(.smooth(duration: 0.2), value: search.isLoading)
    }

    private var statusLine: String? {
        switch search.reach {
        case .savedTitles: String(localized: "Showing saved chats only. Connect to search everything.")
        case .titlesOnly:
            // Why there's no full text, and what brings it (`docs/setup.md` §4.7).
            switch workspace.setup.facts.botMode {
            case .signInNeeded, .refused: String(localized: "Searching titles only. Sign in to this server to search what was said.")
            case .connecting, .unreachable, .wrongServer: String(localized: "Searching titles only until this server answers.")
            case .notLinked, .online: String(localized: "Searching titles only. Connect to a Hermes backend to search what was said.")
            }
        case .titlesFirst: String(localized: "Titles that match · searching what was said…")
        case .fullText: search.failure ?? search.countLine
        }
    }

    private func isSelected(_ hit: ChatSearch.Hit) -> Bool {
        if let botName = hit.botName { return workspace.selection == .bot(botName) }
        let keys = hit.result.rowKeys(home: workspace.bot.profileName)
        return keys.contains { workspace.selection == .session($0) }
    }
}

/// All / Chats / Bots / Tasks.
struct SearchChips: View {
    @Bindable var search: ChatSearch
    let workspace: BotWorkspace

    private var filters: [ChatSearch.Filter] {
        let home = workspace.bot.profileName
        let bots = workspace.roster?.visibleBots ?? []
        let canSearchBots = SessionSearch.botProfile(named: workspace.selectedProfile, in: bots, home: home) != nil
        return ChatSearch.Filter.allCases.filter { filter in
            switch filter {
            case .bots: canSearchBots
            default: true
            }
        }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(filters) { filter in
                    let selected = search.filter == filter
                    Button {
                        search.filter = filter
                    } label: {
                        Text(filter.title)
                            .font(.footnote.weight(selected ? .semibold : .regular))
                            .foregroundStyle(Theme.primaryText)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(selected ? Theme.controlFill : Color.clear, in: Capsule())
                            .overlay { Capsule().strokeBorder(selected ? Color.clear : Theme.hairline, lineWidth: 1) }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.vertical, 6)
        }
        .scrollClipDisabled()
    }
}

/// One chat found (`searchResultRow`): the title and time, the snippet with the matched words
/// bold, then where it lives.
struct SearchResultRow: View {
    let hit: ChatSearch.Hit
    /// `ChatSearch.time(of:)`: the chat's row time, not Hermes' activity.
    let time: Date?
    let place: ChatSearch.Place?
    /// `ChatSearch.runs(of:)`: the snippet's runs, marked by the gateway or, for a plain CJK
    /// excerpt, by the words typed in.
    let runs: [SnippetRun]
    var isSelected = false
    var isCompact = false
    let action: () -> Void

    var body: some View {
        SidebarRow(isSelected: isSelected, height: isCompact ? 64 : 76, action: action) {
            content
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    // A settled chat's result is a shade quieter, as its row in Settled is.
                    .foregroundStyle(place?.isSettled == true ? Theme.secondaryText : Theme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let date = time {
                    Text(Formatting.shortRelative(date))
                        .font(.caption)
                        .foregroundStyle(Theme.tertiaryText)
                }
            }
            SearchSnippet(runs: runs, prefix: author)
                .lineLimit(isCompact ? 1 : 2)
            if let place {
                SearchPlaceLine(place: place)
            }
        }
        .padding(.vertical, 8)
    }

    private var title: String {
        hit.result.title ?? hit.result.preview.flatMap { $0.isEmpty ? nil : String($0.prefix(60)) } ?? String(localized: "Untitled chat")
    }

    /// Who wrote the matched message when it wasn't the person. Tool output never reaches a row:
    /// `ChatSearch` drops those hits (`docs/search.md` §2).
    private var author: String? {
        guard hit.result.role == "assistant" else { return nil }
        if let place, case .bot(let bot, _) = place { return bot.displayName.isEmpty ? bot.name : bot.displayName }
        return String(localized: "Hermes")
    }

    private var accessibilityText: String {
        var parts = [title]
        if let date = time { parts.append(Formatting.relativePhrase(date)) }
        let snippet = runs.map(\.text).joined()
        parts.append(String(localized: "matched: \(author.map { "\($0): " } ?? "")\(snippet)"))
        if let place { parts.append(SearchPlaceLine.text(for: place)) }
        return parts.joined(separator: ", ")
    }
}

/// The snippet: matched words in primary semibold, the rest secondary; no markers.
struct SearchSnippet: View {
    let runs: [SnippetRun]
    var prefix: String?
    var font: Font = .footnote

    var body: some View {
        Text(attributed)
            .font(font)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        var text = AttributedString()
        if let prefix {
            var head = AttributedString("\(prefix): ")
            head.foregroundColor = Theme.secondaryText
            text += head
        }
        for run in runs {
            var piece = AttributedString(run.text.replacingOccurrences(of: "\n", with: " "))
            piece.foregroundColor = run.isMatch ? Theme.primaryText : Theme.secondaryText
            if run.isMatch { piece.font = font.weight(.semibold) }
            text += piece
        }
        return text
    }
}

/// Where a chat lives: the Bot's face, the task glyph, or Settled.
struct SearchPlaceLine: View {
    let place: ChatSearch.Place

    var body: some View {
        HStack(spacing: 6) {
            switch place {
            case .bot(_, let appearance):
                BotFace(appearance: appearance, size: 16)
            case .task:
                Image(systemName: "calendar.badge.clock")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
            case .settled:
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.tertiaryText)
                    .accessibilityHidden(true)
            }
            Text(Self.text(for: place))
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
        }
    }

    static func text(for place: ChatSearch.Place) -> String {
        switch place {
        case .bot(let bot, _): bot.displayName.isEmpty ? bot.name : bot.displayName
        case .task(let name): String(localized: "Task run · \(name)")
        case .settled: String(localized: "Settled")
        }
    }
}

/// Nothing found (`drawerNoResults`), with Search All when a chip narrowed it.
struct SearchEmptyState: View {
    let search: ChatSearch

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 26))
                .foregroundStyle(Theme.secondaryText)
                .accessibilityHidden(true)
            Text("No chats mention “\(search.shownQuery)”")
                .font(.headline)
                .foregroundStyle(Theme.primaryText)
                .multilineTextAlignment(.center)
            if search.filter != .all {
                Button("Search All") { search.filter = .all }
                    .font(.subheadline.weight(.semibold))
                    .cardButton()
                    .padding(.top, 2)
            } else {
                Text("Try a different word, or a shorter one.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 24)
    }
}

/// In-chat find (⌘F): looks through the loaded transcript; ↑ older, ↓ newer, Esc closes.
struct FindInChatBar: View {
    @Bindable var conversation: ConversationModel
    @FocusState private var focused: Bool

    var body: some View {
        let matches = conversation.findMatches.count
        HStack(spacing: 8) {
            Image(systemName: "text.magnifyingglass")
                .foregroundStyle(Theme.secondaryText)
                .accessibilityHidden(true)
            TextField("Find in chat", text: Binding(get: { conversation.findText ?? "" }, set: { conversation.find($0) }))
                .textFieldStyle(.plain)
                .focused($focused)
                .autocorrectionDisabled()
                .onSubmit { conversation.stepFind(-1) }
                .onKeyPress(.escape) {
                    conversation.findText = nil
                    return .handled
                }
            if !(conversation.findText ?? "").isEmpty {
                Text(matches == 0 ? String(localized: "No matches") : String(localized: "\(conversation.findIndex + 1) of \(matches)"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Button("Previous Match", systemImage: "chevron.up") { conversation.stepFind(-1) }
                .labelStyle(.iconOnly)
                .disabled(matches < 2)
            Button("Next Match", systemImage: "chevron.down") { conversation.stepFind(1) }
                .labelStyle(.iconOnly)
                .disabled(matches < 2)
            Button("Done") { conversation.findText = nil }
                .fontWeight(.semibold)
        }
        .buttonStyle(.plain)
        .font(.subheadline)
        .padding(.horizontal, 14)
        .frame(height: 40)
        .glassEffect(.regular, in: Capsule())
        .frame(maxWidth: 560)
        .padding(.horizontal, 16)
        .onAppear { focused = true }
    }
}
