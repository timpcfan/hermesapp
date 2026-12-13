/// In-memory new-chat drafts, ordered by most recent selection within each profile.
public struct ProfileDraftBook<Value: AnyObject> {
    private var entries: [String: [Value]] = [:]

    public init() {}
    public subscript(profile: String) -> Value? {
        get { entries[profile]?.last }
        set {
            guard let value = newValue else { entries[profile] = nil; return }
            var drafts = entries[profile] ?? []
            drafts.removeAll { $0 === value }
            drafts.append(value)
            entries[profile] = drafts
        }
    }

    public func all(for profile: String) -> [Value] { entries[profile] ?? [] }

    public mutating func remove(_ value: Value, for profile: String) {
        entries[profile]?.removeAll { $0 === value }
        if entries[profile]?.isEmpty == true { entries[profile] = nil }
    }
}
