/// Profile drafts are independent of temporary new-chat sends.
public struct ProfileDraftBook<Value> {
    private var entries: [String: Value] = [:]

    public init() {}
    public subscript(profile: String) -> Value? {
        get { entries[profile] }
        set { entries[profile] = newValue }
    }

    public mutating func remember(_ draft: Value, for profile: String, isTemporary: Bool) {
        guard !isTemporary else { return }
        entries[profile] = draft
    }
}
