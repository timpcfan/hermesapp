import Foundation

/// Decisions for loading a Bot chat as the app launches, when opening the chat and connecting to
/// the Bots interleave (`ConversationModel.reloadBotChat`, `botChatReconnected`, `botRosterChanged`).
public enum BotChatColdStart {
    /// Whether an in-flight load token still owns the chat and may write state or ask again.
    public static func isActiveLoad(
        token: UUID,
        currentToken: UUID?,
        isCancelled: Bool,
        isTornDown: Bool = false
    ) -> Bool {
        !isCancelled && !isTornDown && currentToken == token
    }

    /// A load started offline with no stored session id yet ended after checking the device copy.
    /// If the roster came online (or reported the Bot's session) meanwhile, its callback left the
    /// chat to this load: ask once more so the chat doesn't stay on its placeholder.
    public static func shouldReloadAfterOfflineMiss(
        isConnected: Bool,
        hasCanonicalSession: Bool,
        isActive: Bool
    ) -> Bool {
        isActive && (isConnected || hasCanonicalSession)
    }

    /// A load failed while the Bots came back or moved; ask once more before showing an error.
    /// Bounded: requires an actual transition back online (`!startedConnected && isConnectedNow`)
    /// or a reconnect event, so a load that starts and stays offline never loops.
    public static func shouldReloadAfterFailure(
        startedConnected: Bool,
        isConnectedNow: Bool = true,
        reconnectsChanged: Bool,
        fetchAgain: Bool,
        isEmpty: Bool,
        isActive: Bool
    ) -> Bool {
        guard isActive else { return false }
        let cameBack = (!startedConnected && isConnectedNow) || reconnectsChanged
        return fetchAgain || (cameBack && isEmpty)
    }

    /// News about a Bot arrived: load its chat when it is still on the loading placeholder with
    /// no load under way, no quiet retry scheduled, and the conversation has not been torn down.
    public static func shouldReloadOnRosterChange(
        isLoading: Bool,
        isFetching: Bool,
        hasQuietRetry: Bool,
        isTornDown: Bool = false
    ) -> Bool {
        !isTornDown && isLoading && !isFetching && !hasQuietRetry
    }

    /// Whether a fetched Bot Chat transcript still belongs to the Bot's current canonical session.
    /// Allows a confirmed server compression redirect (`transcriptSessionID == currentCanonicalID`)
    /// and rejects a stale session A when the roster moved canonical to B mid-load under the same token.
    public static func matchesCanonical(
        resolvedSessionID: String,
        transcriptSessionID: String,
        currentCanonicalID: String?
    ) -> Bool {
        guard let currentCanonicalID else { return true }
        return currentCanonicalID == resolvedSessionID || currentCanonicalID == transcriptSessionID
    }
}
