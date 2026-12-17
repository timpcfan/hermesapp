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
            let state = DeviceKey.state(context.state, attributes: context.attributes, isStale: context.isStale)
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
            // Let the Lock Screen composite the wallpaper. A full-card SwiftUI Material renders black here.
            .activityBackgroundTint(.clear)
            .widgetURL(Self.primaryLink(attributes: context.attributes, state: state))
        } dynamicIsland: { context in
            let state = DeviceKey.state(context.state, attributes: context.attributes, isStale: context.isStale)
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
    static func state(_ content: TurnActivityAttributes.ContentState, attributes: TurnActivityAttributes,
                      isStale: Bool) -> TurnActivityState {
        let gateway = attributes.gatewayID
        // A locked Keychain or a recently rotated device key must not poison subsequent updates.
        let shared = PushShared.current
        let keyRead = content.sealed == nil ? nil : shared.activityKeys(for: gateway)
        let keys = keyRead?.keys ?? []
        let read = content.local == nil ? nil : shared.activityTokenRead()
        let expected = read?.token
        switch shared.activityForDisplay(content, attributes: attributes, keys: keys, keyStatus: keyRead?.status,
                                         expectedToken: expected, isStale: isStale) {
        case .success(var state):
            if let kind = state.basicKind, state.phase == .working {
                state.step = ActivityTone.progress(kind)
                state.shortAction = ActivityTone.compactProgress(kind)
            }
            return state
        case .failure(let failure):
            // Only a missing Keychain read can use the app-pinned local proof. A known
            // mismatch, a sealed update and a request always keep their strict path.
            if failure == .tokenUnavailable, expected == nil, content.sealed == nil,
               content.local?.phase == content.phase,
               let display = shared.readOnlyActivity(content.local, token: content.token,
                                                     gateway: gateway, nonce: attributes.displayNonce) {
                return display
            }
            // A failed snapshot may refer to a different chat. Do not reuse the launch chat,
            // avatar or any action. Keep the diagnostic local to the presentation layer.
            let message: String
            switch failure {
            case .missingToken: message = ActivityTone.label("Local proof missing", "本地更新缺少校验码")
            case .tokenUnavailable:
                let code = read.map { " (\($0.status))" } ?? ""
                message = ActivityTone.label("Local key unavailable", "本地校验码不可用") + code
            case .tokenMismatch: message = ActivityTone.label("Local proof changed", "本地校验码不匹配")
            case .empty: message = ActivityTone.label("No update data", "未收到进度内容")
            case .keyUnavailable:
                if let status = keyRead?.status {
                    message = ActivityTone.label("Progress encrypted", "进度已加密") + " (\(status))"
                } else {
                    message = ActivityTone.label("Gateway not linked", "未找到推送网关关联")
                }
            case .decryption: message = ActivityTone.label("Cannot decrypt update", "推送内容解密失败")
            case .decoding: message = ActivityTone.label("Invalid update format", "推送数据格式异常")
            }
            if content.phase == .done {
                return TurnActivityState(phase: .working, step: ActivityTone.label("Ended · Open Pilot for result", "任务已结束，打开 Pilot 查看结果"),
                                         openOnly: true, routeUncertain: true)
            }
            var fallback = TurnActivityState(phase: content.phase, step: message, openOnly: true, routeUncertain: true)
            fallback.canRefreshProgress = failure == .keyUnavailable && keyRead?.status != nil
                && content.phase == .working && content.local == nil && content.token == nil && attributes.displayNonce != nil
            return fallback
        }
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
    // Both failed and successful turns end with phase=done. Only donePlan asserts success.
    static func outcomeIcon(_ state: TurnActivityState) -> String {
        if state.basicKind == .done { return "stop.circle" }
        return state.ok == false ? "xmark.circle.fill" : "checkmark.circle.fill"
    }

    static func outcomeLabel(_ state: TurnActivityState) -> String {
        if state.basicKind == .done { return label("Ended", "已结束") }
        return state.ok == false ? label("Interrupted", "已中断") : label("Done", "已完成")
    }

    static func outcomeColor(_ state: TurnActivityState) -> Color {
        if state.basicKind == .done { return .secondary }
        return state.ok == false ? Palette.danger : Palette.success
    }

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
            return outcomeLabel(state)
        }
    }

    static func label(_ english: String, _ chinese: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
    }

    static func progress(_ kind: ActivityProgressKind) -> String {
        switch kind {
        case .work: label("Working", "处理中")
        case .search: label("Searching", "搜索中")
        case .read: label("Reading", "读取中")
        case .write: label("Writing", "撰写中")
        case .build: label("Building", "构建中")
        case .test: label("Testing", "测试中")
        case .think: label("Thinking", "思考中")
        case .inspectCode: label("Inspecting code", "正在检查代码")
        case .runTests: label("Running tests", "正在运行测试")
        case .fetchPage: label("Fetching a page", "正在获取网页")
        case .editFile: label("Editing a file", "正在编辑文件")
        case .planTasks: label("Planning tasks", "正在规划任务")
        case .buildApp: label("Building the app", "正在构建应用")
        case .done: label("Open Pilot for the result", "打开 Pilot 查看结果")
        case .donePlan: label("Plan complete", "计划已完成")
        }
    }

    static func compactProgress(_ kind: ActivityProgressKind) -> String {
        switch kind {
        case .inspectCode: label("Code", "检查代码")
        case .runTests: label("Tests", "测试")
        case .fetchPage: label("Web", "获取网页")
        case .editFile: label("Editing", "编辑")
        case .planTasks: label("Planning", "规划")
        case .buildApp: label("Building", "构建")
        default: progress(kind)
        }
    }

    static func duration(_ interval: TimeInterval) -> String {
        if interval < 1 { return label("<1 s", "不到 1 秒") }
        return Duration.seconds(interval).formatted(.time(pattern: interval >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    static func action(_ value: String?) -> String {
        let verb = value ?? "Working"
        let translations = ["Working": "处理中", "Thinking": "思考中", "Searching": "搜索中", "Reading": "读取中",
            "Writing": "撰写中", "Running": "执行中", "Planning": "规划中", "Editing": "编辑中", "Sending": "发送中",
            "Reading files": "正在读取文件", "Editing files": "正在编辑文件", "Searching files": "正在搜索文件",
            "Running code": "正在运行代码", "Running a command": "正在执行命令", "Searching the web": "正在搜索网页",
            "Loading a skill": "正在读取技能", "Browsing": "浏览中", "Delegating": "分派中", "Checking": "检查中"]
        if verb.hasPrefix("Completed step "), let done = verb.split(separator: " ").dropFirst(2).first {
            return label(verb, "已完成第 \(done) 步")
        }
        return label(verb, translations[verb] ?? verb)
    }

    static func doneLine(for state: TurnActivityState) -> String {
        if let kind = state.basicKind {
            var line = progress(kind)
            if let plan = state.progress { line += " · \(plan.done)/\(plan.total)" }
            return line
        }
        if let result = TurnActivityState.sanitizedSummary(state.result, maxBytes: 120),
           !["Done.", "Done", "Stopped.", "Didn't finish.", "Didn’t finish", "Nothing to report.", "[SILENT]", "NO_REPLY"].contains(result) {
            return result
        }
        if state.ok == false { return label("Open the chat to check the issue", "打开会话查看中断原因") }
        if let step = state.lastStep, !step.isEmpty { return label("Last update · ", "最近动态 · ") + action(step) }
        return label("No text summary", "本轮没有文字摘要")
    }
}

// MARK: - Lock Screen Card (Height <= 160 pt)

private struct RefreshProgressButton: View {
    let gatewayID: UUID
    let activityID: String

    var body: some View {
        Button(intent: RefreshProgressIntent(gatewayID: gatewayID, activityID: activityID)) {
            Label(ActivityTone.label("Refresh", "刷新"), systemImage: "arrow.clockwise")
                .font(.footnote.weight(.semibold))
                .lineLimit(1).fixedSize().padding(.horizontal, 12).frame(minHeight: 40)
                .background(.primary.opacity(0.12), in: .capsule)
        }.buttonStyle(.plain)
    }
}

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
        TurnActivityState.usefulTitle(state.title)
            ?? (matchesOriginalSession ? TurnActivityState.usefulTitle(attributes.chatTitle) : nil)
            ?? ActivityTone.label("Pilot task", "Pilot 任务")
    }
    private var displayedBot: String {
        if let bot = state.bot, !bot.isEmpty { return bot }
        if matchesOriginalSession, let bot = attributes.bot, !bot.isEmpty { return bot }
        return "Hermes"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(hidesDetails ? "Hermes Pilot" : displayedBot)
                    .font(.footnote.bold()).lineLimit(1)
                if !hidesDetails && state.phase == .needsYou {
                    Text(ActivityTone.needsYouTitle(for: state)).font(.caption.bold()).foregroundStyle(Palette.warning).lineLimit(1)
                }
                Spacer(minLength: 4)
                if !hidesDetails && state.phase == .done, let start = state.startedAt, let end = state.endedAt, end >= start {
                    Text(ActivityTone.duration(end.timeIntervalSince(start)))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                HeaderTrailingStatus(state: state, isStale: isStale, onDark: onDark)
            }
            if hidesDetails {
                PrivacyRedactedBody(state: state, isStale: isStale, onDark: onDark)
            } else if state.phase == .needsYou {
                NeedsYouBody(activityID: activityID, attributes: attributes, state: state,
                             title: displayedTitle, isStale: isStale, onDark: onDark)
            } else {
                HStack(spacing: 10) {
                    ActivityBadge(face: face, state: state, isStale: isStale, size: 30)
                        .frame(width: 38, height: 38).background(.primary.opacity(0.10), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayedTitle).font(.subheadline.bold()).lineLimit(1)
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(state.phase == .done && typeSize < .xxxLarge ? 2 : 1)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if state.canRefreshProgress && !isStale {
                        RefreshProgressButton(gatewayID: attributes.gatewayID, activityID: activityID)
                    } else if state.hasPlan, let progress = state.progress, state.phase != .done {
                        ProgressRing(done: progress.done, total: progress.total, tint: accent,
                                     onDark: onDark, size: 38, lineWidth: 3, showsCount: true)
                    } else if state.effectiveOtherCount > 0 {
                        Text("+\(state.effectiveOtherCount)").font(.footnote.bold()).monospacedDigit()
                            .frame(minWidth: 36, minHeight: 36).background(.primary.opacity(0.10), in: Circle())
                    }
                }
                if state.effectiveOtherCount > 0 {
                    MultiTaskFooterBar(gatewayID: attributes.gatewayID, otherCount: state.effectiveOtherCount,
                                       others: state.others ?? [], otherFaces: otherFaces, onDark: onDark)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, typeSize >= .xxxLarge ? 7 : 12)
        .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var detail: String {
        if state.phase == .done {
            let summary = ActivityTone.doneLine(for: state)
            if state.basicKind == nil, let progress = state.progress, state.hasPlan {
                return summary + ActivityTone.label(" · Plan ", " · 计划 ") + "\(progress.done)/\(progress.total)"
            }
            return summary
        }
        if isStale { return ActivityTone.label("Check progress in chat", "进度暂未更新，打开会话查看") }
        if state.startedAt == nil && state.step == nil { return ActivityTone.label("No step or start time", "未提供步骤和开始时间") }
        let current = ActivityTone.action(state.step)
        if let last = state.lastStep, !last.isEmpty, last != state.step { return current + " · " + ActivityTone.action(last) }
        return current
    }
}

// MARK: - Shared Body Components

private struct HeaderTrailingStatus: View {
    let state: TurnActivityState
    let isStale: Bool
    let onDark: Bool
    @Environment(\.redactionReasons) private var redactionReasons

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
            } else if let started = state.startedAt, state.basicKind == nil || !redactionReasons.contains(.privacy) {
                let elapsed = Text(timerInterval: started...Date.distantFuture, countsDown: false)
                // WidgetKit can render an inline symbol black. Tint the clock and digits as one run.
                let clock = Text(Image(systemName: "clock")).font(.caption).baselineOffset(-1)
                let run = Text("\(clock)\u{2009}\(elapsed)")
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                run.hidden().overlay {
                    (onDark ? Color.white.opacity(0.75) : Color.secondary).mask(run)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(elapsed)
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
                Image(systemName: ActivityTone.outcomeIcon(state))
                    .font(.caption.weight(.semibold))
                Text(ActivityTone.outcomeLabel(state))
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(ActivityTone.outcomeColor(state))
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
                Text(ActivityTone.action(state.step))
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
                        Text(ActivityTone.action(lastStep))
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
                    OtherFacesPair(faces: Array(otherFaces.prefix(otherCount)), onDark: onDark)
                    Text(ActivityTone.label("\(otherCount) more", "另有 \(otherCount) 项"))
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
            return TurnActivityState.usefulTitle(item.title) ?? ActivityTone.action(verb)
        }
        let joined = parts.joined(separator: "  ·  ")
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
        TurnActivityState.usefulTitle(state.title)
            ?? (matchesOriginalSession ? TurnActivityState.usefulTitle(attributes.chatTitle) : nil)
            ?? ActivityTone.label("Pilot task", "Pilot 任务")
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
                        if state.basicKind != nil, let start = state.startedAt, let end = state.endedAt {
                            Text(ActivityTone.duration(end.timeIntervalSince(start)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        }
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
                    } else if state.canRefreshProgress {
                        HStack {
                            Text(state.step ?? "").font(.footnote).lineLimit(1)
                            Spacer(minLength: 4)
                            RefreshProgressButton(gatewayID: attributes.gatewayID, activityID: activityID)
                        }.foregroundStyle(.white)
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
        } else if state.phase == .working, !isStale, state.basicKind == nil || !hidesDetails,
                  state.hasPlan, let progress = state.progress {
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
            Image(systemName: ActivityTone.outcomeIcon(state))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ActivityTone.outcomeColor(state))
                .accessibilityLabel(ActivityTone.outcomeLabel(state))
        case .working:
            if isStale {
                Text("Check")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.70))
                    .lineLimit(1)
            } else if state.routeUncertain == true && state.basicKind == nil {
                Image(systemName: "exclamationmark.circle").accessibilityLabel("Check status")
            } else if !hidesDetails, let short = state.shortAction, !short.isEmpty {
                Text(state.effectiveOtherCount > 0 ? "+\(state.effectiveOtherCount)" : ActivityTone.action(short))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .frame(maxWidth: 58, alignment: .trailing)
            } else if let started = state.startedAt, state.basicKind == nil || !hidesDetails {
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
            Image(systemName: ActivityTone.outcomeIcon(state))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ActivityTone.outcomeColor(state))
                .accessibilityLabel(ActivityTone.outcomeLabel(state))
        case .working:
            if isStale {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .accessibilityLabel("Not updated")
            } else if state.basicKind == nil || !hidesDetails, state.hasPlan, let progress = state.progress {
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