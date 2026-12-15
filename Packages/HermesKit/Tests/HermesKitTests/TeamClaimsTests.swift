import Testing
@testable import HermesKit

@Suite("Helper team claims")
struct TeamClaimsTests {
    @Test func storedRowsAndTheRunningTurnClaimTheirTeams() {
        let stored = AssistantTurn(id: "stored", steps: [
            .tool(ToolActivity(
                id: "s1", callID: "call_stored", name: "delegate_task",
                result: #"{"delegation_id":"deleg_stored"}"#, status: .succeeded)),
            .tool(ToolActivity(id: "s2", callID: "call_other", name: "read_file", status: .succeeded)),
        ])
        let live = AssistantTurn(id: "live", steps: [
            .tool(ToolActivity(id: "l1", callID: "call_live", name: "delegate_task", status: .running)),
            .tool(ToolActivity(
                id: "l2", callID: "call_live_stored", name: "delegate_task",
                result: #"{"delegation_id":"deleg_live"}"#, status: .succeeded)),
        ], state: .streaming)

        var claims = TeamClaims()
        claims.setStored([.assistant(stored)])
        claims.setLive(live.outline)
        #expect(claims.all == ["call_stored", "deleg_stored", "call_live", "call_live_stored", "deleg_live"])

        claims.setLive(nil)
        #expect(claims.all == ["call_stored", "deleg_stored"])
    }
}
