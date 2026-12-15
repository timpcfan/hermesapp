import Foundation
import HermesKit
import WebKit

/// Per-gateway `WKWebsiteDataStore` isolation for the in-app official Hermes Web App
/// (`AGENT-DESIGN.md` §7.3, `SPIKE-AUTH.md` §5.1).
///
/// Its own store identifier comes from `GatewayWebStores`, apart from the Inspector's
/// `BrowserController` and `PreviewController`. Clearing browsing data in Browser settings
/// therefore never wipes Web App session state, and untrusted web pages never share storage with
/// the server's own Web App.
enum ServerWebStore {
    /// The persistent data store identifier for `gateway`, created once and reused across sessions.
    static func dataStoreID(gateway: UUID, defaults: UserDefaults = .standard) -> UUID {
        GatewayWebStores.serverWebStoreID(gateway: gateway, defaults: defaults)
    }

    /// The isolated `WKWebsiteDataStore` for `gateway`'s official Web App.
    static func dataStore(for gateway: UUID) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: dataStoreID(gateway: gateway))
    }

    /// Clears all cookies and storage inside `gateway`'s Server Web store (e.g. after sign-out).
    static func clearData(gateway: UUID, defaults: UserDefaults = .standard) async {
        guard let id = GatewayWebStores.madeServerWebStoreID(gateway: gateway, defaults: defaults) else { return }
        let store = WKWebsiteDataStore(forIdentifier: id)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
}
