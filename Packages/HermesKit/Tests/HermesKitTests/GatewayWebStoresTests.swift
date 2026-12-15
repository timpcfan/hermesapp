import Foundation
import HermesKit
import Testing

@Suite("Gateway web stores")
struct GatewayWebStoresTests {
    private func defaults() -> UserDefaults {
        let suite = "gateway-web-stores-\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    @Test func removingAGatewayRetiresItsPreviewBrowserAndServerWebStores() {
        let defaults = defaults()
        let gateway = UUID()
        let browser = GatewayWebStores.browserStoreID(gateway: gateway, defaults: defaults)
        let serverWeb = GatewayWebStores.serverWebStoreID(gateway: gateway, defaults: defaults)
        #expect(serverWeb != gateway)

        #expect(GatewayWebStores.inUse(gateways: [gateway], defaults: defaults) == [gateway, browser, serverWeb])

        let retired = GatewayWebStores.retire(gateway: gateway, defaults: defaults)
        #expect(retired == [gateway, browser, serverWeb])
        #expect(GatewayWebStores.madeBrowserStoreID(gateway: gateway, defaults: defaults) == nil)
        #expect(GatewayWebStores.madeServerWebStoreID(gateway: gateway, defaults: defaults) == nil)
        #expect(GatewayWebStores.inUse(gateways: [], defaults: defaults).isEmpty)
    }

    @Test func aRetiredGatewayLeavesAnotherGatewaysStoresAlone() {
        let defaults = defaults()
        let removed = UUID()
        let kept = UUID()
        let keptBrowser = GatewayWebStores.browserStoreID(gateway: kept, defaults: defaults)
        let keptServerWeb = GatewayWebStores.serverWebStoreID(gateway: kept, defaults: defaults)

        _ = GatewayWebStores.browserStoreID(gateway: removed, defaults: defaults)
        _ = GatewayWebStores.serverWebStoreID(gateway: removed, defaults: defaults)
        _ = GatewayWebStores.retire(gateway: removed, defaults: defaults)

        #expect(GatewayWebStores.inUse(gateways: [kept], defaults: defaults) == [kept, keptBrowser, keptServerWeb])
    }
}
