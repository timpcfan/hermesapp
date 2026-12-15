import Foundation

/// The persistent `WKWebsiteDataStore`s a gateway's web pages use. Each is isolated per gateway:
/// the Preview's (its store identifier is the gateway's own id), the in-app browser's, and the
/// official Server Web App's (`docs/web.md` §6.5). Removing a gateway retires all three; the
/// stores are deleted at the next launch, when no page can be using them
/// (`docs/connecting-and-voice.md` §7).
public enum GatewayWebStores {
    private static func browserKey(_ gateway: UUID) -> String {
        "browserController.store.\(gateway.uuidString)"
    }

    private static func serverWebKey(_ gateway: UUID) -> String {
        "serverWeb.store.\(gateway.uuidString)"
    }

    /// The in-app browser's store for `gateway`, made once and reused across launches.
    public static func browserStoreID(gateway: UUID, defaults: UserDefaults = .standard) -> UUID {
        if let text = defaults.string(forKey: browserKey(gateway)), let id = UUID(uuidString: text) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: browserKey(gateway))
        return id
    }

    /// The browser's store identifier, if its browser ever made one.
    public static func madeBrowserStoreID(gateway: UUID, defaults: UserDefaults = .standard) -> UUID? {
        defaults.string(forKey: browserKey(gateway)).flatMap(UUID.init(uuidString:))
    }

    /// The official Server Web App's store for `gateway`, made once and reused across launches.
    /// Never the gateway's id, which is the Preview's store.
    public static func serverWebStoreID(gateway: UUID, defaults: UserDefaults = .standard) -> UUID {
        if let text = defaults.string(forKey: serverWebKey(gateway)), let id = UUID(uuidString: text), id != gateway {
            return id
        }
        var id = UUID()
        while id == gateway { id = UUID() }
        defaults.set(id.uuidString, forKey: serverWebKey(gateway))
        return id
    }

    /// The Server Web App's store identifier, if one was ever made.
    public static func madeServerWebStoreID(gateway: UUID, defaults: UserDefaults = .standard) -> UUID? {
        defaults.string(forKey: serverWebKey(gateway)).flatMap(UUID.init(uuidString:))
    }

    /// The gateway is gone: its keys go now, and the identifiers whose stores `RetiredWebStores`
    /// deletes at the next launch come back. The Preview's id is the gateway's own.
    public static func retire(gateway: UUID, defaults: UserDefaults = .standard) -> [UUID] {
        var ids = [gateway]
        if let id = madeBrowserStoreID(gateway: gateway, defaults: defaults) { ids.append(id) }
        if let id = madeServerWebStoreID(gateway: gateway, defaults: defaults) { ids.append(id) }
        defaults.removeObject(forKey: browserKey(gateway))
        defaults.removeObject(forKey: serverWebKey(gateway))
        return ids
    }

    /// Every store the gateways still in the app use: the Preview's, the browser's and the Server
    /// Web App's. The launch sweep never deletes one of these.
    public static func inUse(gateways: some Sequence<UUID>, defaults: UserDefaults = .standard) -> Set<UUID> {
        var ids: Set<UUID> = []
        for gateway in gateways {
            ids.insert(gateway)
            if let id = madeBrowserStoreID(gateway: gateway, defaults: defaults) { ids.insert(id) }
            if let id = madeServerWebStoreID(gateway: gateway, defaults: defaults) { ids.insert(id) }
        }
        return ids
    }
}
