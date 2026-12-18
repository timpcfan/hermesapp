import Foundation
import HermesKit
import Observation

/// Main-actor bridge to `PromptHistoryStore` for one `BotWorkspace`.
///
/// Keeps only the active `(connectionID, profile)` scope's sanitized prompt history in memory,
/// triggers on-demand 60s coalesced `prompt.history.list` loads, clears on switch/disconnect, and
/// dispatches route-bound asynchronous `prompt.history.add` calls after confirmed hand-typed sends.
@MainActor
@Observable
final class PromptHistoryController {
    @ObservationIgnored private let store = PromptHistoryStore()
    private(set) var activeScope: PromptHistoryScope?
    private(set) var cachedEntries: [String] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var epoch: UInt64 = 0

    func entries(for scope: PromptHistoryScope?) -> [String] {
        guard let scope, scope == activeScope else { return [] }
        return cachedEntries
    }

    func activate(scope: PromptHistoryScope?) {
        guard scope != activeScope else { return }
        loadTask?.cancel()
        loadTask = nil
        epoch &+= 1
        activeScope = scope
        cachedEntries = []
        let store = self.store
        Task { await store.activate(scope: scope) }
    }

    func clear() {
        loadTask?.cancel()
        loadTask = nil
        epoch &+= 1
        activeScope = nil
        cachedEntries = []
        let store = self.store
        Task { await store.clear() }
    }

    func loadIfNeeded(scope: PromptHistoryScope, roster: BotRoster) {
        activate(scope: scope)
        // Coalesce while a load for this exact `(scope, epoch)` is already in flight.
        guard loadTask == nil else { return }
        let expectedEpoch = epoch
        let store = self.store
        loadTask = Task { [weak self, weak roster] in
            defer {
                if let self, self.epoch == expectedEpoch {
                    self.loadTask = nil
                }
            }
            guard let roster else { return }
            let loaded = await store.loadIfNeeded(scope: scope) { method, params in
                try await roster.promptHistoryRequest(
                    method,
                    params: params,
                    expectedConnectionID: scope.connectionID
                )
            }
            guard !Task.isCancelled, let self,
                  self.activeScope == scope,
                  self.epoch == expectedEpoch else { return }
            if let loaded {
                self.cachedEntries = loaded
            } else {
                let current = await store.entries(for: scope)
                guard !Task.isCancelled,
                      self.activeScope == scope,
                      self.epoch == expectedEpoch else { return }
                self.cachedEntries = current
            }
        }
    }

    /// Asynchronously records a confirmed hand-typed plain-text prompt bound to its send-time
    /// route. Never logs prompt content and never echoes when `remembered == false`.
    func recordAcceptedSend(
        text: String,
        route: PromptHistoryScope,
        submissionID: String,
        roster: BotRoster,
        onOutcome: (@MainActor (PromptHistoryStore.RecordOutcome) -> Void)? = nil
    ) {
        guard PromptHistoryFilter.isSafePlainUserPrompt(text) else { return }
        let store = self.store
        let expectedEpoch = epoch
        Task { [weak self, weak roster] in
            guard let roster else { return }
            let outcome = await store.recordAcceptedSend(
                text: text,
                route: route,
                submissionID: submissionID
            ) { method, params in
                try await roster.promptHistoryRequest(
                    method,
                    params: params,
                    expectedConnectionID: route.connectionID
                )
            }
            guard let self else { return }
            onOutcome?(outcome)
            if outcome == .remembered, self.activeScope == route, self.epoch == expectedEpoch {
                let updated = await store.entries(for: route)
                guard self.activeScope == route, self.epoch == expectedEpoch else { return }
                self.cachedEntries = updated
            }
        }
    }
}
