import ActivityKit
import HermesPush
import SwiftUI
import WidgetKit

@main
struct HermesWidgets: WidgetBundle {
    var body: some Widget {
        TurnActivityWidget()
        TalkActivityWidget()
        TalkControl()
    }
}

/// Long-turn Live Activity on the Lock Screen and Dynamic Island (`docs/notifications.md` §4).
///
/// One card per gateway adapts across single-task, multi-task (with a footer link to Pilot's
/// same-gateway active tasks list), urgent priority override (needs-you), stale, done/failed,
/// and privacy-redacted states. Gateway updates arrive sealed inside `content-state.sealed`;
/// this widget opens them with the device key and never performs network requests or timers.
struct TurnActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TurnActivityAttributes.self) { context in
            let state = DeviceKey.state(context.state, gateway: context.attributes.gatewayID)
            let showsDetails = DeviceKey.showsDetails()
            let face = DeviceKey.face(gateway: context.attributes.gatewayID, state: state, attributes: context.attributes)
            let otherFaces = DeviceKey.otherFaces(gateway: context.attributes.gatewayID, others: state.others ?? [])
            TurnActivityView(
                activityID: context.activityID,
                attributes: context.attributes,
                state: state,
                isStale: context.isStale,
                showsDetails: showsDetails,
                face: face,
                otherFaces: otherFaces
            )
            .widgetURL(Self.primaryLink(attributes: context.attributes, state: state))
        } dynamicIsland: { context in
            let state = DeviceKey.state(context.state, gateway: context.attributes.gatewayID)
            let attributes = context.attributes
            let showsDetails = DeviceKey.showsDetails()
            let face = DeviceKey.face(gateway: attributes.gatewayID, state: state, attributes: attributes)
            let otherFaces = DeviceKey.otherFaces(gateway: attributes.gatewayID, others: state.others ?? [])
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    IslandExpandedLeading(
                        attributes: attributes,
                        state: state,
                        isStale: context.isStale,
                        showsDetails: showsDetails,
                        face: face
                    )
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HeaderTrailingStatus(
                        state: state,
                        isStale: context.isStale,
                        onDark: true
                    )
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    IslandExpandedBody(
                        activityID: context.activityID,
                        attributes: attributes,
                        state: state,
                        isStale: context.isStale,
                        showsDetails: showsDetails,
                        face: face,
                        otherFaces: otherFaces
                    )
                }
            } compactLeading: {
                CompactLeadingView(
                    state: state,
                    isStale: context.isStale,
                    showsDetails: showsDetails,
                    face: face
                )
            } compactTrailing: {
                CompactTrailingView(
                    state: state,
                    isStale: context.isStale,
                    showsDetails: showsDetails,
                    face: face
                )
            } minimal: {
                MinimalActivityView(
                    state: state,
                    isStale: context.isStale,
                    showsDetails: showsDetails,
                    face: face
                )
            }
            .keylineTint(state.phase == .needsYou ? Palette.warning : nil)
            .widgetURL(Self.primaryLink(attributes: attributes, state: state))
        }
    }

    static var scheme: String {
        #if DEBUG
        "hermesapp-dev"
        #else
        "hermesapp"
        #endif
    }

    /// Opens the session currently displayed on the card (dynamically bound to `state.sessionID`
    /// and `state.profile`, never blindly using stale initial `attributes.sessionID`). When routing
    /// is uncertain, falls back safely to the gateway's active tasks list.
    static func primaryLink(attributes: TurnActivityAttributes, state: TurnActivityState) -> URL {
        if let session = state.resolvedSessionID(fallback: attributes.sessionID) {
            return ChatLink(gateway: attributes.gatewayID, session: session, profile: state.normalizedProfile).url(scheme: scheme)
        }
        return taskListLink(gateway: attributes.gatewayID)
    }

    /// Opens Pilot's same-gateway Active Tasks list (`hermesapp://activities?gateway=<uuid>`).
    static func taskListLink(gateway: UUID) -> URL {
        ActivityListLink(gateway: gateway).url(scheme: scheme)
    }
}

/// Device keys, cached Bot faces and privacy preference from the shared App Group / Keychain.
enum DeviceKey {
    nonisolated(unsafe) private static var cached: [UUID: [PushDeviceKey]] = [:]
    nonisolated(unsafe) private static var token: String?

    static func state(_ content: TurnActivityAttributes.ContentState, gateway: UUID) -> TurnActivityState {
        let keys = cached[gateway] ?? PushShared.current.keys(for: gateway)
        cached[gateway] = keys
        if token == nil { token = PushShared.current.activityToken(creating: false) }
        return content.state(keys: keys, token: token)
    }

    static func showsDetails() -> Bool {
        PushShared.current.preferences.showDetails != .never
    }

    static func face(gateway: UUID, state: TurnActivityState, attributes: TurnActivityAttributes) -> FaceLook? {
        if let localFace = state.face { return localFace }
        if let profile = state.normalizedProfile, let cachedFace = PushShared.current.botFaces(gateway: gateway)[profile] {
            return cachedFace
        }
        // Only fall back to the initial attributes face when displaying the original non-overridden session.
        let resolved = state.resolvedSessionID(fallback: attributes.sessionID)
        if state.isOverride != true, resolved == attributes.sessionID {
            return attributes.face
        }
        return nil
    }

    static func otherFaces(gateway: UUID, others: [TurnActivityState.OtherTask]) -> [FaceLook?] {
        guard !others.isEmpty else { return [] }
        let faces = PushShared.current.botFaces(gateway: gateway)
        return others.prefix(2).map { item in
            guard let profile = TurnActivityState.normalizeProfile(item.profile) else { return nil }
            return faces[profile]
        }
    }
}

// MARK: - Accent & Tone Helpers

private enum ActivityTone {
    /// Adapts a Bot's face hue (or mint accent fallback) for AA legibility on light or dark cards.
    static func accent(for face: FaceLook?, onDark: Bool, increasedContrast: Bool) -> Color {
        guard let color = face?.color else {
            return onDark ? Palette.Accents.mint : Palette.Accents.mintDeep
        }
        let adjusted: FaceColor
        if onDark {
            adjusted = color.luminance < 115 ? color.adjustingLightness(by: increasedContrast ? 0.24 : 0.16) : color
        } else {
            let shift = increasedContrast ? -0.28 : -0.20
            adjusted = color.luminance > 105 ? color.adjustingLightness(by: shift) : color
        }
        return Color(.sRGB, red: adjusted.red, green: adjusted.green, blue: adjusted.blue)
    }

    static func needsYouTitle(for state: TurnActivityState) -> String {
        switch state.effectiveRequestKind {
        case .approval?: String(localized: "Needs confirmation")
        case .password?: String(localized: "Needs a password")
        case .question?, nil: String(localized: "Waiting for reply")
        }
    }

    static func genericPhaseLabel(for state: TurnActivityState, isStale: Bool) -> String {
        switch state.phase {
        case .working:
            return isStale ? String(localized: "Status needs check") : String(localized: "Working")
        case .needsYou:
            return needsYouTitle(for: state)
        case .done:
            return state.ok == false ? String(localized: "Didn’t finish") : String(localized: "Done")
        }
    }

    static func doneLine(for state: TurnActivityState) -> String {
        let result = state.result?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if state.ok == false {
            return result.isEmpty ? String(localized: "Didn’t finish. Tap to see why.") : result
        }
        if result.isEmpty { return String(localized: "Done. Tap to view.") }
        return result
    }
}

// MARK: - Lock Screen Card (Height <= 160 pt)

/// Fusion 02 unified Lock Screen card (`liveActivity`, `liveActivityNeedsYou`, `liveActivityDone`).
struct TurnActivityView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let activityID: String
    let attributes: TurnActivityAttributes
    let state: TurnActivityState
    let isStale: Bool
    let showsDetails: Bool
    let face: FaceLook?
    let otherFaces: [FaceLook?]

    @Environment(\.redactionReasons) private var redactionReasons
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var hidesDetails: Bool {
        redactionReasons.contains(.privacy) || !showsDetails
    }

    private var onDark: Bool { colorScheme == .dark }
    private var accent: Color { ActivityTone.accent(for: face, onDark: onDark, increasedContrast: contrast == .increased) }
    private var matchesOriginalSession: Bool {
        state.isOverride != true && state.resolvedSessionID(fallback: attributes.sessionID) == attributes.sessionID
    }
    private var displayedTitle: String {
        let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return title }
        return matchesOriginalSession ? attributes.chatTitle : String(localized: "Chat")
    }
    private var displayedBot: String {
        if let bot = state.bot, !bot.isEmpty { return bot }
        if matchesOriginalSession, let bot = attributes.bot, !bot.isEmpty { return bot }
        return "Hermes"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header: Bot Face/identity + elapsed/countdown/status
            HStack(alignment: .center, spacing: 6) {
                ActivityBadge(face: hidesDetails ? nil : face, state: state, isStale: isStale, size: 22)
                if hidesDetails {
                    Text("Hermes")
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                } else if state.phase == .needsYou {
                    Text(ActivityTone.needsYouTitle(for: state))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.warning)
                        .lineLimit(1)
                } else {
                    HStack(spacing: 4) {
                        Text(displayedBot)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                        Text("· \(attributes.gatewayName)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                HeaderTrailingStatus(state: state, isStale: isStale, onDark: onDark)
            }
            .frame(minHeight: 22)

            if hidesDetails {
                PrivacyRedactedBody(state: state, isStale: isStale, onDark: onDark)
            } else {
                contentBody
            }
        }
        .padding(.horizontal, 15)
        // Keep the parallel task row inside the Lock Screen budget without shrinking its text.
        .padding(.vertical, typeSize >= .xxxLarge && state.effectiveOtherCount > 0 && state.phase != .needsYou ? 6 : 11)
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var contentBody: some View {
        switch state.phase {
        case .needsYou:
            NeedsYouBody(
                activityID: activityID,
                attributes: attributes,
                state: state,
                title: displayedTitle,
                isStale: isStale,
                onDark: onDark
            )
        case .done:
            VStack(alignment: .leading, spacing: 3) {
                Text(displayedTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(ActivityTone.doneLine(for: state))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if state.effectiveOtherCount > 0 {
                MultiTaskFooterBar(
                    gatewayID: attributes.gatewayID,
                    otherCount: state.effectiveOtherCount,
                    others: state.others ?? [],
                    otherFaces: otherFaces,
                    onDark: onDark
                )
            }
        case .working:
            if isStale {
                VStack(alignment: .leading, spacing: 3) {
                    Text(displayedTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("No recent updates. Tap to check status.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            } else {
                WorkingFocusRow(
                    title: displayedTitle,
                    state: state,
                    accent: accent,
                    onDark: onDark
                )
            }
            if state.effectiveOtherCount > 0 {
                MultiTaskFooterBar(
                    gatewayID: attributes.gatewayID,
                    otherCount: state.effectiveOtherCount,
                    others: state.others ?? [],
                    otherFaces: otherFaces,
                    onDark: onDark
                )
            }
        }
    }
}

// MARK: - Shared Body Components

private struct HeaderTrailingStatus: View {
    let state: TurnActivityState
    let isStale: Bool
    let onDark: Bool

    var body: some View {
        switch state.phase {
        case .working:
            if isStale {
                HStack(spacing: 4) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.caption2.weight(.semibold))
                    Text("Not updated")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(onDark ? Color.white.opacity(0.68) : Color.secondary)
                .lineLimit(1)
            } else if let started = state.startedAt {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.caption2.weight(.medium))
                    Text(timerInterval: started...Date.distantFuture, countsDown: false)
                        .font(.footnote.monospacedDigit().weight(.medium))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 64, alignment: .trailing)
                }
                .foregroundStyle(onDark ? Color.white.opacity(0.75) : Color.secondary)
                .lineLimit(1)
            }
        case .needsYou:
            HStack(spacing: 4) {
                Image(systemName: state.effectiveRequestKind == .question ? "questionmark.circle" : "exclamationmark.circle")
                    .font(.caption2.weight(.semibold))
                if state.effectiveRequestKind == .approval, !isStale, let expires = state.expiresAt, expires > .now {
                    Text(timerInterval: Date.now...expires, countsDown: true)
                        .font(.footnote.monospacedDigit().weight(.semibold))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 56, alignment: .trailing)
                } else if state.effectiveRequestKind == .approval, (state.isApprovalExpired() || isStale) {
                    Text("Expired")
                        .font(.caption.weight(.semibold))
                } else {
                    Text(state.effectiveRequestKind == .approval ? "Waiting" : "Reply ›")
                        .font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(Palette.warning)
            .lineLimit(1)
        case .done:
            HStack(spacing: 4) {
                Image(systemName: state.ok == false ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                Text(state.ok == false ? "Didn’t finish" : "Done")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(state.ok == false ? Palette.danger : Palette.success)
            .lineLimit(1)
        }
    }
}

private struct WorkingFocusRow: View {
    let title: String
    let state: TurnActivityState
    let accent: Color
    let onDark: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(onDark ? Color.white.opacity(0.70) : Color.secondary)
                    .lineLimit(1)
                Text(state.step ?? String(localized: "Working"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(onDark ? Color.white : Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                if let lastStep = state.lastStep, !lastStep.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Palette.success)
                            .accessibilityHidden(true)
                        Text(lastStep)
                            .font(.caption)
                            .foregroundStyle(onDark ? Color.white.opacity(0.72) : Color.secondary)
                            .lineLimit(1)
                        if let at = state.lastStepAt {
                            Spacer(minLength: 4)
                            Text(at, style: .relative)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(onDark ? Color.white.opacity(0.60) : Color.secondary)
                                .multilineTextAlignment(.trailing)
                                .lineLimit(1)
                                .frame(maxWidth: 68, alignment: .trailing)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if state.hasPlan, let progress = state.progress {
                ProgressRing(
                    done: progress.done,
                    total: progress.total,
                    tint: accent,
                    onDark: onDark,
                    size: 52,
                    lineWidth: 4,
                    showsCount: true
                )
            }
        }
    }
}

private struct NeedsYouBody: View {
    let activityID: String
    let attributes: TurnActivityAttributes
    let state: TurnActivityState
    let title: String
    let isStale: Bool
    let onDark: Bool

    var body: some View {
        let canQuick = state.canQuickApprove(
            fallbackSessionID: attributes.sessionID,
            hidesDetails: false,
            isStale: isStale
        )
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(onDark ? Color.white : Color.primary)
                .lineLimit(1)

            if canQuick,
               let command = state.command,
               let requestID = state.requestID,
               let sessionID = state.resolvedSessionID(fallback: attributes.sessionID) {
                // Only show Deny / Allow Once when the entire command fits in the actual rendered
                // width and height without truncation; otherwise fall back to open-only (no buttons).
                ViewThatFits(in: [.horizontal, .vertical]) {
                    QuickApproveCandidate(
                        command: command,
                        gatewayID: attributes.gatewayID,
                        activityID: activityID,
                        sessionID: sessionID,
                        profile: state.normalizedProfile,
                        requestID: requestID,
                        onDark: onDark
                    )
                    OpenOnlyGuidanceView(
                        guidance: String(localized: "Command is too long to confirm here. Open chat to review."),
                        actionHint: actionHint,
                        onDark: onDark
                    )
                }
            } else {
                OpenOnlyGuidanceView(
                    guidance: guidanceLine,
                    actionHint: actionHint,
                    onDark: onDark
                )
            }
        }
    }

    private var guidanceLine: String {
        if state.effectiveRequestKind == .approval {
            if state.isApprovalExpired() || isStale {
                return String(localized: "This request expired or needs a fresh check in the chat.")
            }
            if state.smartDenied == true || state.openOnly == true || state.surface == PaymentFill.surface
                || PaymentFill.isPaymentFill(state.command) || state.answerable == false
                || state.answer == nil {
                return String(localized: "Open the chat to review and confirm this request.")
            }
            return String(localized: "Command is too long to confirm here. Open chat to review.")
        }
        return state.question ?? String(localized: "Open chat to reply.")
    }

    private var actionHint: String {
        state.effectiveRequestKind == .approval
            ? String(localized: "Review full command ›")
            : String(localized: "Open chat to reply ›")
    }
}

private struct QuickApproveCandidate: View {
    let command: String
    let gatewayID: UUID
    let activityID: String
    let sessionID: String
    let profile: String?
    let requestID: String
    let onDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(command)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(onDark ? Color.white.opacity(0.86) : Color.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            AnswerButtons(
                gatewayID: gatewayID,
                activityID: activityID,
                sessionID: sessionID,
                profile: profile,
                requestID: requestID,
                onDark: onDark
            )
        }
    }
}

private struct OpenOnlyGuidanceView: View {
    let guidance: String
    let actionHint: String
    let onDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(guidance)
                .font(.footnote)
                .foregroundStyle(onDark ? Color.white.opacity(0.78) : Color.secondary)
                .lineLimit(2)
            Text(actionHint)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.warning)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PrivacyRedactedBody: View {
    let state: TurnActivityState
    let isStale: Bool
    let onDark: Bool

    var body: some View {
        let total = 1 + state.effectiveOtherCount
        VStack(alignment: .leading, spacing: 6) {
            Rectangle()
                .fill(onDark ? Color.white.opacity(0.14) : Palette.hairline)
                .frame(height: 0.5)
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(state.phase == .needsYou ? Palette.warning : (onDark ? Color.white.opacity(0.8) : Color.secondary))
                    .accessibilityHidden(true)
                Text(ActivityTone.genericPhaseLabel(for: state, isStale: isStale))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(onDark ? Color.white : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(total > 1 ? String(localized: "\(total) active · Unlock to view") : String(localized: "Unlock to view"))
                    .font(.caption)
                    .foregroundStyle(onDark ? Color.white.opacity(0.68) : Color.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct MultiTaskFooterBar: View {
    let gatewayID: UUID
    let otherCount: Int
    let others: [TurnActivityState.OtherTask]
    let otherFaces: [FaceLook?]
    let onDark: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(onDark ? Color.white.opacity(0.15) : Palette.hairline)
                .frame(height: 0.5)
                .padding(.top, 2)
            Link(destination: TurnActivityWidget.taskListLink(gateway: gatewayID)) {
                HStack(spacing: 6) {
                    OtherFacesPair(faces: otherFaces, onDark: onDark)
                    Text("\(otherCount) more")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(onDark ? Color.white : Color.primary)
                        .fixedSize()
                    if !summaryText.isEmpty {
                        Text(summaryText)
                            .font(.caption)
                            .foregroundStyle(onDark ? Color.white.opacity(0.70) : Color.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 4)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(onDark ? Color.white.opacity(0.55) : Color.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(summaryText.isEmpty ? "\(otherCount) more active tasks. Open task list." : "\(otherCount) more active tasks: \(summaryText). Open task list.")
        }
    }

    private var summaryText: String {
        guard !others.isEmpty else { return "" }
        let parts = others.prefix(2).map { item in
            let verb = item.needsYou == true ? String(localized: "Waiting") : item.shortAction
            return "\(item.title) · \(verb)"
        }
        let joined = parts.joined(separator: "  ")
        return otherCount > 2 ? "\(joined) …" : joined
    }
}

private struct OtherFacesPair: View {
    let faces: [FaceLook?]
    let onDark: Bool

    var body: some View {
        let count = max(1, min(faces.count, 2))
        HStack(spacing: -5) {
            ForEach(0..<count, id: \.self) { index in
                if let look = faces.indices.contains(index) ? faces[index] : nil {
                    StillFace(look: look, mood: .working, size: 17, time: 0.6)
                        .frame(width: 17, height: FacePainter.height(forWidth: 17))
                } else {
                    Circle()
                        .fill(onDark ? Color.white.opacity(0.18) : Palette.ink.opacity(0.85))
                        .frame(width: 17, height: 17)
                        .overlay {
                            HermesWing()
                                .fill(Color.white)
                                .padding(4)
                        }
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Progress Ring & Avatar Badges

struct ProgressRing: View {
    let done: Int
    let total: Int
    let tint: Color
    let onDark: Bool
    let size: CGFloat
    let lineWidth: CGFloat
    let showsCount: Bool

    private var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(done) / Double(total)))
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(onDark ? Color.white.opacity(0.18) : Palette.controlFill, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if showsCount {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text("\(done)")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(tint)
                    Text("/\(total)")
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(onDark ? Color.white.opacity(0.72) : Color.secondary)
                }
                .minimumScaleFactor(0.75)
                .lineLimit(1)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel("Completed \(done) of \(total) steps")
    }
}

/// Bot Face or Hermes wing badge sized for header, compact and minimal Island regions.
struct ActivityBadge: View {
    let face: FaceLook?
    let state: TurnActivityState
    let isStale: Bool
    let size: CGFloat

    var body: some View {
        if let face {
            StillFace(look: face, mood: mood, size: size, time: 0.6)
                .frame(width: size, height: FacePainter.height(forWidth: size))
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(Color.black)
                .frame(width: size, height: size)
                .overlay {
                    HermesWing()
                        .fill(state.phase == .needsYou ? Palette.warning : Color.white)
                        .padding(size * 0.24)
                }
                .overlay {
                    Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                }
                .accessibilityHidden(true)
        }
    }

    private var mood: FaceMood {
        switch state.phase {
        case .done: .idle
        case .needsYou: .listening
        case .working: isStale ? .idle : .working
        }
    }
}

/// Kept intact for `TalkActivityWidget`.
struct AppTile: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(.black)
            .frame(width: 40, height: 40)
            .overlay {
                HermesWing()
                    .fill(.white)
                    .padding(9)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }
}

/// Deny and Allow Once, bound to the requesting task's dynamic activity/session/profile/requestID, behind Face ID.
struct AnswerButtons: View {
    let gatewayID: UUID
    let activityID: String
    let sessionID: String
    let profile: String?
    let requestID: String
    let onDark: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button(intent: AnswerFromActivityIntent(gatewayID: gatewayID, activityID: activityID, sessionID: sessionID, profile: profile, requestID: requestID, allow: false)) {
                Text("Deny")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.danger)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(onDark ? AnyShapeStyle(Color.white.opacity(0.14)) : AnyShapeStyle(.fill.tertiary), in: .capsule)
            }
            .buttonStyle(.plain)
            Button(intent: AnswerFromActivityIntent(gatewayID: gatewayID, activityID: activityID, sessionID: sessionID, profile: profile, requestID: requestID, allow: true)) {
                Text("Allow Once")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(onDark ? Color.black : Palette.onInk)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(onDark ? AnyShapeStyle(Color.white) : AnyShapeStyle(Palette.ink), in: .capsule)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Dynamic Island Regions

private struct IslandExpandedLeading: View {
    let attributes: TurnActivityAttributes
    let state: TurnActivityState
    let isStale: Bool
    let showsDetails: Bool
    let face: FaceLook?

    @Environment(\.redactionReasons) private var redactionReasons

    private var hidesDetails: Bool { redactionReasons.contains(.privacy) || !showsDetails }
    private var matchesOriginalSession: Bool {
        state.isOverride != true && state.resolvedSessionID(fallback: attributes.sessionID) == attributes.sessionID
    }
    private var displayedBot: String {
        if let bot = state.bot, !bot.isEmpty { return bot }
        if matchesOriginalSession, let bot = attributes.bot, !bot.isEmpty { return bot }
        return "Hermes"
    }

    var body: some View {
        HStack(spacing: 6) {
            ActivityBadge(face: hidesDetails ? nil : face, state: state, isStale: isStale, size: 22)
            if hidesDetails {
                Text("Hermes")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            } else if state.phase == .needsYou {
                Text(ActivityTone.needsYouTitle(for: state))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.warning)
                    .lineLimit(1)
            } else {
                Text(displayedBot)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
    }
}

private struct IslandExpandedBody: View {
    let activityID: String
    let attributes: TurnActivityAttributes
    let state: TurnActivityState
    let isStale: Bool
    let showsDetails: Bool
    let face: FaceLook?
    let otherFaces: [FaceLook?]

    @Environment(\.redactionReasons) private var redactionReasons
    @Environment(\.colorSchemeContrast) private var contrast

    private var hidesDetails: Bool { redactionReasons.contains(.privacy) || !showsDetails }
    private var accent: Color { ActivityTone.accent(for: face, onDark: true, increasedContrast: contrast == .increased) }
    private var matchesOriginalSession: Bool {
        state.isOverride != true && state.resolvedSessionID(fallback: attributes.sessionID) == attributes.sessionID
    }
    private var displayedTitle: String {
        let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return title }
        return matchesOriginalSession ? attributes.chatTitle : String(localized: "Chat")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if hidesDetails {
                PrivacyRedactedBody(state: state, isStale: isStale, onDark: true)
            } else {
                switch state.phase {
                case .needsYou:
                    NeedsYouBody(
                        activityID: activityID,
                        attributes: attributes,
                        state: state,
                        title: displayedTitle,
                        isStale: isStale,
                        onDark: true
                    )
                case .done:
                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayedTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(ActivityTone.doneLine(for: state))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.76))
                            .lineLimit(2)
                    }
                    if state.effectiveOtherCount > 0 {
                        MultiTaskFooterBar(
                            gatewayID: attributes.gatewayID,
                            otherCount: state.effectiveOtherCount,
                            others: state.others ?? [],
                            otherFaces: otherFaces,
                            onDark: true
                        )
                    }
                case .working:
                    if isStale {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(displayedTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text("No recent updates. Tap to check status.")
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(2)
                        }
                    } else {
                        WorkingFocusRow(
                            title: displayedTitle,
                            state: state,
                            accent: accent,
                            onDark: true
                        )
                    }
                    if state.effectiveOtherCount > 0 {
                        MultiTaskFooterBar(
                            gatewayID: attributes.gatewayID,
                            otherCount: state.effectiveOtherCount,
                            others: state.others ?? [],
                            otherFaces: otherFaces,
                            onDark: true
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }
}

private struct CompactLeadingView: View {
    let state: TurnActivityState
    let isStale: Bool
    let showsDetails: Bool
    let face: FaceLook?

    @Environment(\.redactionReasons) private var redactionReasons
    private var hidesDetails: Bool { !showsDetails || redactionReasons.contains(.privacy) }

    @Environment(\.colorSchemeContrast) private var contrast

    private var accent: Color { ActivityTone.accent(for: hidesDetails ? nil : face, onDark: true, increasedContrast: contrast == .increased) }

    var body: some View {
        if state.phase == .needsYou {
            Image(systemName: state.effectiveRequestKind == .question ? "questionmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Palette.warning)
                .accessibilityLabel(ActivityTone.needsYouTitle(for: state))
        } else if state.phase == .working, !isStale, state.hasPlan, let progress = state.progress {
            ZStack {
                ProgressRing(
                    done: progress.done,
                    total: progress.total,
                    tint: accent,
                    onDark: true,
                    size: 24,
                    lineWidth: 2.5,
                    showsCount: false
                )
                ActivityBadge(face: hidesDetails ? nil : face, state: state, isStale: false, size: 15)
            }
            .accessibilityLabel("Completed \(progress.done) of \(progress.total) steps")
        } else {
            ActivityBadge(face: hidesDetails ? nil : face, state: state, isStale: isStale, size: 20)
                .accessibilityLabel(hidesDetails ? "Hermes Pilot" : (state.bot ?? "Hermes"))
        }
    }
}

private struct CompactTrailingView: View {
    let state: TurnActivityState
    let isStale: Bool
    let showsDetails: Bool
    let face: FaceLook?

    @Environment(\.redactionReasons) private var redactionReasons
    @Environment(\.colorSchemeContrast) private var contrast

    private var hidesDetails: Bool { redactionReasons.contains(.privacy) || !showsDetails }
    private var accent: Color { ActivityTone.accent(for: face, onDark: true, increasedContrast: contrast == .increased) }

    var body: some View {
        switch state.phase {
        case .needsYou:
            if state.effectiveRequestKind == .approval, !isStale, let expires = state.expiresAt, expires > .now {
                Text(timerInterval: Date.now...expires, countsDown: true)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Palette.warning)
                    .frame(maxWidth: 46, alignment: .trailing)
            } else {
                Text(state.effectiveRequestKind == .approval ? "Confirm" : "Reply")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.warning)
                    .lineLimit(1)
            }
        case .done:
            Image(systemName: state.ok == false ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(state.ok == false ? Palette.danger : Palette.success)
                .accessibilityLabel(state.ok == false ? "Didn’t finish" : "Done")
        case .working:
            if isStale {
                Text("Check")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.70))
                    .lineLimit(1)
            } else if !hidesDetails, let short = state.shortAction, !short.isEmpty {
                Text(short)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .frame(maxWidth: 58, alignment: .trailing)
            } else if let started = state.startedAt {
                Text(timerInterval: started...Date.distantFuture, countsDown: false)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: 48, alignment: .trailing)
            }
        }
    }
}

private struct MinimalActivityView: View {
    let state: TurnActivityState
    let isStale: Bool
    let showsDetails: Bool
    let face: FaceLook?

    @Environment(\.redactionReasons) private var redactionReasons
    private var hidesDetails: Bool { !showsDetails || redactionReasons.contains(.privacy) }

    @Environment(\.colorSchemeContrast) private var contrast

    private var accent: Color { ActivityTone.accent(for: hidesDetails ? nil : face, onDark: true, increasedContrast: contrast == .increased) }

    var body: some View {
        switch state.phase {
        case .needsYou:
            Image(systemName: state.effectiveRequestKind == .question ? "questionmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Palette.warning)
                .accessibilityLabel(ActivityTone.needsYouTitle(for: state))
        case .done:
            Image(systemName: state.ok == false ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(state.ok == false ? Palette.danger : Palette.success)
                .accessibilityLabel(state.ok == false ? "Didn’t finish" : "Done")
        case .working:
            if isStale {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .accessibilityLabel("Not updated")
            } else if state.hasPlan, let progress = state.progress {
                ProgressRing(
                    done: progress.done,
                    total: progress.total,
                    tint: accent,
                    onDark: true,
                    size: 20,
                    lineWidth: 2.5,
                    showsCount: false
                )
            } else {
                ActivityBadge(face: hidesDetails ? nil : face, state: state, isStale: false, size: 20)
                    .accessibilityLabel(hidesDetails ? "Hermes Pilot" : (state.bot ?? "Hermes"))
            }
        }
    }
}