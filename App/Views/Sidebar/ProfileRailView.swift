import HermesKit
import SwiftUI

/// Single-select Profile Rail on the leading edge of Mac and iPad split views (and compact Mac
/// narrow overlays). Clicking a profile switches only the sidebar's chat list and never touches
/// `workspace.selection`.
struct ProfileRailView: View {
    let workspace: BotWorkspace
    /// Overrides the width mode when non-nil (e.g., `true` in `SidebarOverChat`). On macOS when
    /// nil, follows `@AppStorage("railShowsNames")`; on iPad always shows names (68 pt).
    var compactOverride: Bool?
    /// Top inset reserved for window chrome (e.g. macOS traffic lights).
    var topSafePadding: CGFloat = 0

    @AppStorage(PreferenceKey.railShowsNames) private var railShowsNames = true
    @AppStorage(PreferenceKey.showsBotMainChat) private var showsBotMainChat = true
    @State private var agentSheetTarget: AgentSheetTarget?
    @State private var isManagingPositions = false
    @State private var showsManageProfiles = false
    @Environment(WindowRouter.self) private var router: WindowRouter?

    private var isCompact: Bool {
        if let compactOverride { return compactOverride }
        #if os(macOS)
        return !railShowsNames
        #else
        return false
        #endif
    }

    private var railWidth: CGFloat {
        if isCompact { return 54 }
        #if os(macOS)
        return 82
        #else
        return 68
        #endif
    }

    var body: some View {
        let profiles = workspace.visibleProfiles
        let selected = workspace.selectedProfile
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: isCompact ? 8 : 6) {
                    ForEach(Array(profiles.enumerated()), id: \.element) { index, profile in
                        ProfileRailRow(
                            isManagingPositions: $isManagingPositions,
                            profile: profile,
                            index: index,
                            isSelected: profile == selected,
                            isCompact: isCompact,
                            showsBotMainChat: showsBotMainChat,
                            workspace: workspace,
                            onOpenAgent: { agentSheetTarget = $0 },
                            onManageProfiles: { showsManageProfiles = true }
                        )
                    }
                }
                .padding(.top, max(6, topSafePadding))
                .padding(.bottom, 8)
            }

            #if os(macOS)
            if isManagingPositions {
                Button("Done") { isManagingPositions = false }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                    .frame(height: SidebarMetrics.footerHeight)
            } else if let roster = workspace.roster {
                railFooter(roster: roster)
            }
            #else
            if let roster = workspace.roster {
                railFooter(roster: roster)
            }
            #endif
        }
        .onDisappear { isManagingPositions = false }
        .frame(width: railWidth)
        .frame(maxHeight: .infinity)
        .background(Theme.rail)
        .animation(Theme.snappy, value: isCompact)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Profiles")
        .agentSheet(workspace: workspace, target: $agentSheetTarget)
        .sheet(isPresented: $showsManageProfiles) {
            AgentManageProfilesSheet(workspace: workspace)
        }
        .onReceive(NotificationCenter.default.publisher(for: AgentSheetRequest.notification)) { note in
            guard let target = (note.object as? AgentSheetRequest)?.claim(botID: workspace.bot.id, windowID: router?.windowID) else { return }
            agentSheetTarget = target
        }
    }

    private func railFooter(roster: BotRoster) -> some View {
        RailNewBotButton(isEnabled: roster.isConnected) {
            roster.isCreatingBot = true
        }
        .frame(maxWidth: .infinity)
        #if os(macOS)
        .frame(height: SidebarMetrics.footerHeight)
        #else
        .padding(.vertical, 6)
        .frame(minHeight: SidebarMetrics.footerHeight)
        #endif
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.5)
        }
    }
}

/// Full-width rail row that hosts the leading selection bar outside `.draggable(profile)` so the
/// bar is never clipped by the drag wrapper or dragged away with the avatar, and isolates drop
/// targeting state to the single hovered row.
private struct ProfileRailRow: View {
    @Binding var isManagingPositions: Bool
    let profile: String
    let index: Int
    let isSelected: Bool
    let isCompact: Bool
    let showsBotMainChat: Bool
    let workspace: BotWorkspace
    let onOpenAgent: (AgentSheetTarget) -> Void
    let onManageProfiles: () -> Void

    @State private var isDropTargeted = false

    private var allowsReordering: Bool {
        #if os(macOS)
        return isManagingPositions
        #else
        return true
        #endif
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if isSelected {
                Capsule()
                    .fill(Theme.link)
                    .frame(width: 3, height: 22)
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            let item = ProfileRailItem(
                isManagingPositions: $isManagingPositions,
                profile: profile,
                index: index,
                isSelected: isSelected,
                isCompact: isCompact,
                isDropTargeted: isDropTargeted,
                showsBotMainChat: showsBotMainChat,
                workspace: workspace,
                onOpenAgent: onOpenAgent,
                onManageProfiles: onManageProfiles
            )
            Group {
                if allowsReordering {
                    item
                        .draggable(profile)
                        .dropDestination(for: String.self) { items, _ in
                            isDropTargeted = false
                            guard allowsReordering, let dropped = items.first, dropped != profile,
                                  workspace.visibleProfiles.contains(dropped) else { return false }
                            withAnimation(Theme.snappy) {
                                workspace.moveProfile(dropped, to: profile)
                            }
                            return true
                        } isTargeted: { targeted in
                            isDropTargeted = targeted
                        }
                } else {
                    item
                }
            }
            .frame(maxWidth: .infinity)
        }
        .onChange(of: isManagingPositions) { isDropTargeted = false }
        .frame(maxWidth: .infinity)
        .onDisappear { isDropTargeted = false }
    }
}

private struct ProfileRailItem: View {
    @Binding var isManagingPositions: Bool
    let profile: String
    let index: Int
    let isSelected: Bool
    let isCompact: Bool
    let isDropTargeted: Bool
    let showsBotMainChat: Bool
    let workspace: BotWorkspace
    let onOpenAgent: (AgentSheetTarget) -> Void
    let onManageProfiles: () -> Void

    #if os(macOS)
    @AppStorage(PreferenceKey.railShowsNames) private var railShowsNames = true
    #endif
    @Environment(\.appearsActive) private var appearsActive
    @State private var isHovered = false

    private var shortcutLabel: String? {
        index < 9 ? "⌘\(index + 1)" : nil
    }

    private var state: ProfileAvatarState {
        _ = showsBotMainChat
        return workspace.profileAvatarState(for: profile)
    }

    private var avatarSize: CGFloat {
        if isCompact { return 34 }
        #if os(macOS)
        return 36
        #else
        return 35
        #endif
    }

    private var itemWidth: CGFloat {
        if isCompact { return 44 }
        #if os(macOS)
        return 64
        #else
        return 58
        #endif
    }

    private var itemMinHeight: CGFloat {
        if isCompact { return 44 }
        #if os(macOS)
        return 58
        #else
        return 56
        #endif
    }

    var body: some View {
        Group {
            if isManagingPositions {
                itemLabel
            } else {
                Button { workspace.selectProfile(profile) } label: { itemLabel }
            }
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { isHovered = $0 && appearsActive }
        .onChange(of: appearsActive) { _, active in
            if !active { isHovered = false }
        }
        .onDisappear { isHovered = false }
        .help(isManagingPositions ? String(localized: "Drag to reorder") : helpText)
        .contextMenu {
            if isManagingPositions {
                Button("Done") { isManagingPositions = false }
            } else {
                contextMenuContent
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("rail.profile.\(profile)")
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var itemLabel: some View {
        VStack(spacing: isCompact ? 0 : 4) {
            ProfileAvatarView(
                profile: profile,
                workspace: workspace,
                state: state,
                size: avatarSize,
                dotsStyle: .rail
            )
            #if os(macOS)
            .modifier(RailWiggle(active: isManagingPositions, reduceMotion: reduceMotion, index: index))
            #endif
            if !isCompact {
                Text(profile)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Theme.primaryText : Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: itemWidth - 4)
                    .opacity(state.isOffline ? 0.6 : 1)
            }
        }
        .frame(width: itemWidth)
        .frame(minHeight: itemMinHeight)
        .padding(.top, isCompact ? 0 : 8)
        .padding(.bottom, isCompact ? 0 : 5)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isSelected ? Theme.rowSelected : (isHovered ? Theme.rowHover : .clear))
        )
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.link, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var helpText: String {
        if let shortcutLabel {
            return "\(profile) (\(shortcutLabel))"
        }
        return profile
    }

    private var spokenLabel: String {
        var parts = [profile]
        switch state.corner {
        case .needsYou: parts.append(String(localized: "needs you"))
        case .failed: parts.append(String(localized: "failed"))
        case .unread(let count): parts.append(String(localized: "\(count) unread"))
        case .mutedUnread(let count): parts.append(String(localized: "\(count) muted unread"))
        case .none: break
        }
        switch state.work {
        case .working: parts.append(String(localized: "working"))
        case .backgroundOnly: parts.append(String(localized: "background work running"))
        case .idle: break
        }
        if state.isOffline { parts.append(String(localized: "offline")) }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        Button("View Agent…", systemImage: "person.text.rectangle") {
            onOpenAgent(AgentSheetTarget(profile: profile))
        }
        if let bot = workspace.roster?.bot(named: profile) {
            Button("Open Bot Chat", systemImage: "bubble.left") {
                workspace.selectProfile(profile)
                workspace.pick(.bot(bot.name))
            }
        }
        Button("New Chat in \(profile)", systemImage: "square.and.pencil") {
            workspace.selectProfile(profile)
            workspace.startNewChat(in: profile)
        }
        Divider()
        // Keeps this profile out of the rail on this device (`docs/inbox.md` §9). The rail always
        // keeps one, so the last one showing has nothing to hide to.
        Button("Hide \(profile) from Rail", systemImage: "eye.slash") {
            workspace.hideProfile(profile)
        }
        .disabled(!workspace.canHideProfile(profile))
        Button("Manage Profiles…", systemImage: "person.2") {
            onManageProfiles()
        }
        #if os(macOS)
        Button("Manage Positions", systemImage: "arrow.up.arrow.down") {
            isManagingPositions = true
        }
        Toggle("Show Profile Names", isOn: $railShowsNames)
        #endif
    }
}

#if os(macOS)
private struct RailWiggle: ViewModifier {
    let active: Bool
    let reduceMotion: Bool
    let index: Int

    @ViewBuilder func body(content: Content) -> some View {
        if active && !reduceMotion {
            content.phaseAnimator([-3.0, 3.0]) { avatar, angle in
                avatar.rotationEffect(.degrees(index.isMultiple(of: 2) ? angle : -angle))
            } animation: { _ in .easeInOut(duration: 0.14) }
        } else if active {
            content.overlay { Circle().stroke(Theme.link, lineWidth: 1.5) }
        } else {
            content
        }
    }
}
#endif

private struct RailNewBotButton: View {
    let isEnabled: Bool
    let action: () -> Void

    @Environment(\.appearsActive) private var appearsActive
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(isHovered && isEnabled ? Theme.primaryText : Theme.secondaryText)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovered && isEnabled ? Theme.rowHover : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { isHovered = $0 && appearsActive }
        .onChange(of: appearsActive) { _, active in
            if !active { isHovered = false }
        }
        .onDisappear { isHovered = false }
        .help("New Bot (⇧⌘N)")
        .accessibilityLabel("New Bot")
        .accessibilityIdentifier("rail.newBot")
    }
}