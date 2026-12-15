import Foundation
import Testing
@testable import HermesKit

struct SessionBranchTests {
    private func message(_ id: Int?, _ role: String = "user", _ text: String, kind: String? = nil) -> SessionMessage {
        SessionMessage(id: id, role: role, content: .text(text), displayKind: kind)
    }

    @Test func legacyBranchRequestOmitsOmitMessages() {
        let params = SessionBranch.legacyParams(sessionID: "rt-1", count: 3, idempotencyKey: "key-1")
        #expect(Set(params.keys) == ["session_id", "count", "idempotency_key"])
        #expect(params["session_id"] == .string("rt-1"))
        #expect(params["count"] == .number(3))
        #expect(params["idempotency_key"] == .string("key-1"))
        #expect(params["omit_messages"] == nil)
    }

    @Test func branchCountAndEndpointSkipHiddenRows() {
        let rows = [
            message(1, "user", "One"),
            message(2, "assistant", "Reply"),
            message(3, "user", "Hidden nudge", kind: "hidden"),
            message(4, "assistant", "", kind: "hidden"),
            message(5, "user", "Next"),
        ]
        #expect(SessionBranch.plan(at: .through("tm2"), in: rows)
                == SessionBranch.Plan(count: 2, throughMessageID: 2))
        #expect(SessionBranch.plan(at: .before("m5"), in: rows)
                == SessionBranch.Plan(count: 2, throughMessageID: 2))
    }

    @Test func hiddenRowsBeforeAPointDoNotCountOrBecomeTheEndpoint() {
        let rows = [
            message(1, "user", "Hidden", kind: "hidden"),
            message(2, "user", "First visible"),
        ]
        #expect(SessionBranch.plan(at: .before("m2"), in: rows)
                == SessionBranch.Plan(count: 0, throughMessageID: nil))
        #expect(SessionBranch.plan(at: .through("m2"), in: rows)
                == SessionBranch.Plan(count: 1, throughMessageID: 2))
    }

    @Test func missingTargetIsNotBeforeTheFirstMessage() {
        let rows = [message(1, "user", "One"), message(2, "assistant", "Reply")]
        #expect(SessionBranch.plan(at: .before("m404"), in: rows) == nil)
        #expect(SessionBranch.plan(at: .through("tm404"), in: rows) == nil)
        #expect(SessionBranch.plan(at: .before("m1"), in: rows)
                == SessionBranch.Plan(count: 0, throughMessageID: nil))
        #expect(SessionBranch.decide(at: .through("tm404"), in: rows, authority: true, loadedAll: true)
                == .failure(.messageNotFound))
        #expect(SessionBranch.decide(at: .before("m404"), in: rows, authority: false, loadedAll: true)
                == .failure(.messageNotFound))
    }

    @Test func incompleteHistoryNeverBranchesFromPartialRows() {
        let rows = [message(1, "user", "One"), message(2, "assistant", "Reply")]
        #expect(SessionBranch.decide(at: .through("tm2"), in: rows, authority: false, loadedAll: false)
                == .failure(.incompleteHistory))
        #expect(SessionBranch.decide(at: .before("m1"), in: rows, authority: true, loadedAll: false)
                == .failure(.incompleteHistory))
        #expect(SessionBranch.decide(at: .through("tm404"), in: rows, authority: true, loadedAll: false)
                == .failure(.incompleteHistory))
        // An authority branch whose endpoint is already loaded doesn't need earlier pages.
        #expect(SessionBranch.decide(at: .through("tm2"), in: rows, authority: true, loadedAll: false)
                == .authority(throughMessageID: 2))
    }

    @Test func decisionsChooseNewChatAuthorityAndLegacy() {
        let rows = [message(1, "user", "One"), message(2, "assistant", "Reply")]
        #expect(SessionBranch.decide(at: .before("m1"), in: rows, authority: true, loadedAll: true) == .newChat)
        #expect(SessionBranch.decide(at: .before("m1"), in: rows, authority: false, loadedAll: true) == .newChat)
        #expect(SessionBranch.decide(at: .through("tm2"), in: rows, authority: true, loadedAll: true)
                == .authority(throughMessageID: 2))
        #expect(SessionBranch.decide(at: .through("tm2"), in: rows, authority: false, loadedAll: true)
                == .legacy(count: 2))
    }
}
