import Foundation

/// The helper teams `delegate_task` steps claim (`docs/helpers.md` §2): stored rows by their
/// steps, and the turn running now by its outline, whose delegate steps are all it has.
public struct TeamClaims: Sendable {
    public private(set) var stored: Set<String> = []
    public private(set) var live: Set<String> = []

    public init() {}

    /// Every claimed call and delegation id, stored rows and the running turn together.
    public var all: Set<String> { stored.union(live) }

    public mutating func setStored(_ items: [TranscriptItem]) {
        stored = Self.claimed(in: items)
    }

    public mutating func setLive(_ turn: AssistantTurn?) {
        live = turn.map { Self.claimed(in: $0) } ?? []
    }

    public static func claimed(in items: [TranscriptItem]) -> Set<String> {
        var claims = Set<String>()
        for item in items {
            if case .assistant(let turn) = item { claims.formUnion(claimed(in: turn)) }
        }
        return claims
    }

    public static func claimed(in turn: AssistantTurn) -> Set<String> {
        var claims = Set<String>()
        for step in turn.steps {
            guard case .tool(let tool) = step, tool.name == "delegate_task" else { continue }
            if let call = tool.callID { claims.insert(call) }
            if let object = HelperTracker.object(tool.result.map(JSONValue.string)),
               let id = object["delegation_id"]?.stringValue { claims.insert(id) }
        }
        return claims
    }
}
