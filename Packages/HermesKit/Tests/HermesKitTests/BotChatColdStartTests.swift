import Foundation
import Testing
@testable import HermesKit

/// Cold-start interleavings between opening a Bot chat and the Bot roster connecting: bounded
/// catch-up reloads, no cross-writes after cancellation or session switch, and a single fetch
/// on a normal launch.
@Suite("Bot chat cold-start reload")
struct BotChatColdStartTests {
    @Test func offlineMissReloadsOnceWhenRosterArrivesMeanwhile() {
        let token = UUID()
        let active = BotChatColdStart.isActiveLoad(token: token, currentToken: token, isCancelled: false)
        #expect(BotChatColdStart.shouldReloadAfterOfflineMiss(isConnected: true, hasCanonicalSession: false, isActive: active))
        #expect(BotChatColdStart.shouldReloadAfterOfflineMiss(isConnected: false, hasCanonicalSession: true, isActive: active))
        #expect(!BotChatColdStart.shouldReloadAfterOfflineMiss(isConnected: false, hasCanonicalSession: false, isActive: active))

        // Cancelled or superseded load never reloads.
        let cancelled = BotChatColdStart.isActiveLoad(token: token, currentToken: token, isCancelled: true)
        let superseded = BotChatColdStart.isActiveLoad(token: token, currentToken: UUID(), isCancelled: false)
        let cleared = BotChatColdStart.isActiveLoad(token: token, currentToken: nil, isCancelled: false)
        #expect(!BotChatColdStart.shouldReloadAfterOfflineMiss(isConnected: true, hasCanonicalSession: true, isActive: cancelled))
        #expect(!BotChatColdStart.shouldReloadAfterOfflineMiss(isConnected: true, hasCanonicalSession: true, isActive: superseded))
        #expect(!BotChatColdStart.shouldReloadAfterOfflineMiss(isConnected: true, hasCanonicalSession: true, isActive: cleared))
    }

    @Test func failureReloadIsBoundedToReconnectOrPendingNews() {
        // Started offline and failed while coming back -> retry once when placeholder is empty.
        #expect(BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: false, reconnectsChanged: false, fetchAgain: false, isEmpty: true, isActive: true
        ))
        // Started connected, reconnect bumped mid-flight -> retry once when placeholder is empty.
        #expect(BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: true, reconnectsChanged: true, fetchAgain: false, isEmpty: true, isActive: true
        ))
        // Second failure while already connected with no new reconnect -> bounded, settles as failed.
        #expect(!BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: true, reconnectsChanged: false, fetchAgain: false, isEmpty: true, isActive: true
        ))
        // Already showing items and no pending roster news -> shows banner instead of looping.
        #expect(!BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: false, reconnectsChanged: true, fetchAgain: false, isEmpty: false, isActive: true
        ))
        // Explicit `fetchAgain` (roster moved mid-load) still catches up while active.
        #expect(BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: true, reconnectsChanged: false, fetchAgain: true, isEmpty: false, isActive: true
        ))
        // Cancelled or superseded load never retries.
        #expect(!BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: false, reconnectsChanged: true, fetchAgain: true, isEmpty: true, isActive: false
        ))
        // Still offline (startedConnected == false && isConnectedNow == false, no reconnect):
        // must NOT reload after failure, preventing infinite offline cold-start reload loops.
        #expect(!BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: false, isConnectedNow: false, reconnectsChanged: false,
            fetchAgain: false, isEmpty: true, isActive: true
        ))
        // Started offline and genuinely came online (isConnectedNow == true): reloads once.
        #expect(BotChatColdStart.shouldReloadAfterFailure(
            startedConnected: false, isConnectedNow: true, reconnectsChanged: false,
            fetchAgain: false, isEmpty: true, isActive: true
        ))
    }

    @Test func rosterChangeLoadsPlaceholderOnlyWhenIdleWithoutQuietRetry() {
        #expect(BotChatColdStart.shouldReloadOnRosterChange(isLoading: true, isFetching: false, hasQuietRetry: false))
        #expect(!BotChatColdStart.shouldReloadOnRosterChange(isLoading: true, isFetching: true, hasQuietRetry: false))
        #expect(!BotChatColdStart.shouldReloadOnRosterChange(isLoading: true, isFetching: false, hasQuietRetry: true))
        #expect(!BotChatColdStart.shouldReloadOnRosterChange(isLoading: false, isFetching: false, hasQuietRetry: false))
        #expect(!BotChatColdStart.shouldReloadOnRosterChange(isLoading: true, isFetching: false, hasQuietRetry: false, isTornDown: true))
        let token = UUID()
        #expect(!BotChatColdStart.isActiveLoad(token: token, currentToken: token, isCancelled: false, isTornDown: true))
    }

    @Test func canonicalIdentityGuardRejectsStaleSessionAndAllowsCompressionRedirect() {
        #expect(BotChatColdStart.matchesCanonical(resolvedSessionID: "sess-A", transcriptSessionID: "sess-A", currentCanonicalID: "sess-A"))
        #expect(BotChatColdStart.matchesCanonical(resolvedSessionID: "sess-A", transcriptSessionID: "sess-A", currentCanonicalID: nil))
        // Confirmed server compression redirect A -> B where roster also moved to B: accepted.
        #expect(BotChatColdStart.matchesCanonical(resolvedSessionID: "sess-A", transcriptSessionID: "sess-B", currentCanonicalID: "sess-B"))
        // Stale session A returned after canonical moved to B (not a redirect): rejected!
        #expect(!BotChatColdStart.matchesCanonical(resolvedSessionID: "sess-A", transcriptSessionID: "sess-A", currentCanonicalID: "sess-B"))
    }

    /// Simulates the exact cold-start interleavings (`reloadBotChat` + `botChatReconnected` +
    /// `botRosterChanged`): bounded retries, normal single fetch, and zero cross-write on cancel
    /// or chat switch.
    @Test func coldStartInterleavingsAreBoundedAndNeverCrossWrite() {
        enum State: Equatable { case idle, loading, loaded(String), failed }

        final class Harness {
            var state: State = .idle
            var fetchToken: UUID?
            var fetchAgain = false
            var hasQuietRetry = false
            var reconnectGeneration = 0
            var isConnected = false
            var canonicalSession: String?
            var fetchCount = 0
            var writtenSessions: [String] = []

            var isFetching: Bool { fetchToken != nil }

            func startLoad() -> (token: UUID, startedConnected: Bool, reconnects: Int) {
                fetchToken = nil
                fetchAgain = false
                if case .loaded = state {} else { state = .loading }
                let token = UUID()
                fetchToken = token
                return (token, isConnected, reconnectGeneration)
            }

            func cancelAndSwitchAway() {
                fetchToken = nil
                hasQuietRetry = false
            }

            func reconnected() -> Bool {
                reconnectGeneration &+= 1
                isConnected = true
                if state == .loading || state == .failed, !isFetching {
                    _ = startLoad()
                    return true
                }
                return false
            }

            func rosterChanged(session: String?) -> Bool {
                canonicalSession = session
                if BotChatColdStart.shouldReloadOnRosterChange(
                    isLoading: state == .loading, isFetching: isFetching, hasQuietRetry: hasQuietRetry
                ) {
                    _ = startLoad()
                    return true
                }
                return false
            }

            func finishOfflineMiss(token: UUID, cancelled: Bool = false) -> Bool {
                defer { if fetchToken == token { fetchToken = nil } }
                let active = BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: cancelled)
                if BotChatColdStart.shouldReloadAfterOfflineMiss(
                    isConnected: isConnected, hasCanonicalSession: canonicalSession != nil, isActive: active
                ) {
                    _ = startLoad()
                    return true
                }
                return false
            }

            func finishSuccess(token: UUID, session: String, cancelled: Bool = false) {
                defer { if fetchToken == token { fetchToken = nil } }
                guard BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: cancelled) else { return }
                fetchCount += 1
                writtenSessions.append(session)
                state = .loaded(session)
            }

            func finishFailure(token: UUID, startedConnected: Bool, reconnects: Int, cancelled: Bool = false) -> Bool {
                defer { if fetchToken == token { fetchToken = nil } }
                let active = BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: cancelled)
                guard active, startedConnected || isConnected else { return false }
                fetchCount += 1
                if BotChatColdStart.shouldReloadAfterFailure(
                    startedConnected: startedConnected,
                    reconnectsChanged: reconnectGeneration != reconnects,
                    fetchAgain: fetchAgain,
                    isEmpty: { if case .loaded = state { return false }; return true }(),
                    isActive: active
                ) {
                    _ = startLoad()
                    return true
                }
                state = .failed
                return false
            }
        }

        // 1. Normal connected launch: fetches strictly once.
        do {
            let h = Harness()
            h.isConnected = true
            h.canonicalSession = "s-bot"
            let load = h.startLoad()
            #expect(!h.reconnected()) // already fetching, does not start a second load
            h.finishSuccess(token: load.token, session: "s-bot")
            #expect(h.fetchCount == 1)
            #expect(h.state == .loaded("s-bot"))
        }

        // 2. Cold start offline -> roster connects mid-load -> bounded catch-up -> succeeds once.
        do {
            let h = Harness()
            let load1 = h.startLoad()
            #expect(!h.reconnected()) // sees load1 fetching, leaves it to load1
            #expect(h.finishOfflineMiss(token: load1.token)) // load1 kicks off load2
            let load2Token = h.fetchToken!
            h.finishSuccess(token: load2Token, session: "s-bot")
            #expect(h.fetchCount == 1)
            #expect(h.state == .loaded("s-bot"))
        }

        // 3. Cold start failure while connecting -> retries once -> repeat failure settles as failed (bounded).
        do {
            let h = Harness()
            let load1 = h.startLoad()
            #expect(!h.reconnected())
            #expect(h.finishFailure(token: load1.token, startedConnected: load1.startedConnected, reconnects: load1.reconnects))
            let load2Token = h.fetchToken!
            let load2Reconnects = h.reconnectGeneration
            #expect(!h.finishFailure(token: load2Token, startedConnected: true, reconnects: load2Reconnects))
            #expect(h.fetchCount == 2)
            #expect(h.state == .failed)
        }

        // 4. Cancelled / switched session never cross-writes or triggers a retry.
        do {
            let h = Harness()
            let loadA = h.startLoad()
            h.isConnected = true
            h.cancelAndSwitchAway()
            let loadB = h.startLoad()
            h.finishSuccess(token: loadA.token, session: "session-A", cancelled: false)
            #expect(!h.finishFailure(token: loadA.token, startedConnected: false, reconnects: 0, cancelled: true))
            #expect(h.writtenSessions.isEmpty)
            h.finishSuccess(token: loadB.token, session: "session-B")
            #expect(h.writtenSessions == ["session-B"])
            #expect(h.state == .loaded("session-B"))
        }

        // 5. Offline miss ended before roster arrived -> rosterChanged wakes placeholder once.
        do {
            let h = Harness()
            let load1 = h.startLoad()
            #expect(!h.finishOfflineMiss(token: load1.token))
            #expect(h.state == .loading && !h.isFetching)
            #expect(h.rosterChanged(session: "s-bot"))
            #expect(h.isFetching)
            h.finishSuccess(token: h.fetchToken!, session: "s-bot")
            #expect(h.fetchCount == 1)
            #expect(h.state == .loaded("s-bot"))
        }
    }
}
