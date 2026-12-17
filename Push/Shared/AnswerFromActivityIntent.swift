#if os(iOS)
import AppIntents
import Foundation

/// Deny / Allow Once on the Live Activity and in the Dynamic Island (`liveActivityNeedsYou`,
/// `islandExpanded`). Compiled into the widget for its buttons; the system runs it in the app,
/// which answers the gateway. Face ID first: an approval is never one glance from the Lock Screen.
struct AnswerFromActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer Hermes"
    static let description = IntentDescription("Allows or denies the command Hermes is waiting on.")
    static let isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

    @Parameter(title: "Gateway") var gatewayID: String
    @Parameter(title: "Activity") var activityID: String?
    @Parameter(title: "Chat") var sessionID: String
    @Parameter(title: "Profile") var profile: String?
    @Parameter(title: "Request") var requestID: String
    @Parameter(title: "Allow") var allow: Bool

    init() {}

    init(gatewayID: UUID, activityID: String, sessionID: String, profile: String? = nil, requestID: String, allow: Bool) {
        self.gatewayID = gatewayID.uuidString
        self.activityID = activityID
        self.sessionID = sessionID
        self.profile = profile
        self.requestID = requestID
        self.allow = allow
    }

    func perform() async throws -> some IntentResult {
        #if !HERMES_WIDGET
        await ActivityAnswering.answer(
            gatewayID: UUID(uuidString: gatewayID),
            activityID: activityID,
            sessionID: sessionID,
            profile: profile,
            requestID: requestID,
            allow: allow
        )
        #endif
        return .result()
    }
}

/// Only asks the app to render the current encrypted progress. It cannot send or answer.
struct RefreshProgressIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Refresh progress"
    static let isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

    @Parameter(title: "Gateway") var gatewayID: String
    @Parameter(title: "Activity") var activityID: String

    init() {}
    init(gatewayID: UUID, activityID: String) {
        self.gatewayID = gatewayID.uuidString
        self.activityID = activityID
    }

    func perform() async throws -> some IntentResult {
        #if !HERMES_WIDGET
        if let gateway = UUID(uuidString: gatewayID) {
            await TurnActivityController.refreshProgress(id: activityID, gateway: gateway)
        }
        #endif
        return .result()
    }
}
#endif
