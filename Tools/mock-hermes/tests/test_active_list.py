"""`session.active_list` mirrors Hermes Agent 1.0's Session Authority (`gateway/session_controls.py`
and `gateway/session_active_list.py`): scoped to the requested profile (or launch profile when
omitted), refusing unknown profiles with 4001 `profile_mismatch`, and broadcasting profile-scoped
`sessions.changed` events when injected live states change.

    python3 -I -m unittest discover -s Tools/mock-hermes/tests -p test_active_list.py
"""

import unittest

from test_audio import Socket
from test_sending import MockCase, TOKEN


class ActiveListAuthority(MockCase):
    flags = ("--cross-profile", "--session-authority", "--hermes-version", "1.0.0")

    def setUp(self):
        self.events = []
        self.next_id = 0
        status, _ = self.call("POST", "/api/mock/active-sessions", {"clear": True})
        self.assertEqual(status, 200)

    def connect(self):
        ws = Socket(self.port, f"/api/ws?token={TOKEN}")
        self.addCleanup(ws.close)
        ws.sock.settimeout(10)
        return ws

    def test_active_list_is_scoped_per_profile_and_refuses_unknown_profile(self):
        status, body = self.call("GET", "/api/profiles/sessions?profile=researcher&limit=10")
        self.assertEqual(status, 200)
        researcher_sid = body["sessions"][0]["id"]

        ws = self.connect()
        # Inject active sessions in both default and researcher profiles.
        status, _ = self.call("POST", "/api/mock/active-sessions", {
            "sessions": [
                {"profile": "default", "session_key": "api_1760_welcome", "status": "working", "preview": "Default work"},
                {"profile": "researcher", "session_key": researcher_sid, "status": "working", "preview": "Research work"},
            ]
        })
        self.assertEqual(status, 200)

        # Default (omitted profile) returns only default's session, NOT researcher's.
        default_res = self.rpc(ws, "session.active_list", {})["result"]["sessions"]
        self.assertEqual([row["session_key"] for row in default_res], ["api_1760_welcome"])

        # Researcher returns only researcher's session, NOT default's.
        res_rows = self.rpc(ws, "session.active_list", {"profile": "researcher"})["result"]["sessions"]
        self.assertEqual([row["session_key"] for row in res_rows], [researcher_sid])
        self.assertEqual(res_rows[0]["status"], "working")

        # Unknown profile is refused with 4001 profile_mismatch.
        err = self.rpc(ws, "session.active_list", {"profile": "ghost"})["error"]
        self.assertEqual(err["code"], 4001)
        self.assertEqual(err["data"]["reason"], "profile_mismatch")

        # Unknown param is refused with 4001 invalid_params.
        bad = self.rpc(ws, "session.active_list", {"bogus": True})["error"]
        self.assertEqual(bad["code"], 4001)
        self.assertEqual(bad["data"]["reason"], "invalid_params")

        # Setting idle clears only that session.
        status, _ = self.call("POST", "/api/mock/active-sessions", {
            "profile": "researcher", "session_key": researcher_sid, "status": "idle",
        })
        self.assertEqual(status, 200)
        self.assertEqual(self.rpc(ws, "session.active_list", {"profile": "researcher"})["result"]["sessions"], [])
        self.assertEqual(
            [row["session_key"] for row in self.rpc(ws, "session.active_list", {})["result"]["sessions"]],
            ["api_1760_welcome"],
        )

    def test_detached_session_is_in_sessions_and_history_but_absent_from_active_list(self):
        ws = self.connect()
        # Create an unanswered oneshot session in a non-default profile (researcher) and in default.
        for profile, sid in (("default", "oneshot_default_1"), ("researcher", "oneshot_researcher_1")):
            status, res = self.call("POST", "/api/mock/detached-session", {
                "session_id": sid,
                "profile": profile,
                "source": "oneshot",
                "title": f"Notion hook ({profile})",
                "prompt": "Handle Notion comment #42",
            })
            self.assertEqual(status, 200)
            self.assertEqual(res["source"], "oneshot")
            self.assertEqual(res["message_count"], 1)

            # Appears in /api/profiles/sessions with source="oneshot" and message_count=1.
            status, listing = self.call("GET", f"/api/profiles/sessions?profile={profile}&limit=50")
            self.assertEqual(status, 200)
            row = next((r for r in listing["sessions"] if r["id"] == sid), None)
            self.assertIsNotNone(row)
            self.assertEqual(row["source"], "oneshot")
            self.assertEqual(row["message_count"], 1)

            # History ends on the unanswered user prompt.
            status, hist = self.call("GET", f"/api/sessions/{sid}/messages?profile={profile}&limit=12&order=latest")
            self.assertEqual(status, 200)
            self.assertEqual(len(hist["messages"]), 1)
            self.assertEqual(hist["messages"][-1]["role"], "user")

            # Absent from session.active_list.
            active_rows = self.rpc(ws, "session.active_list", {"profile": profile})["result"]["sessions"]
            self.assertNotIn(sid, [r["session_key"] for r in active_rows])

            # Appending an assistant reply updates history and message_count without entering active_list.
            status, done = self.call("POST", "/api/mock/detached-session", {
                "session_id": sid,
                "profile": profile,
                "reply": "Replied on Notion comment #42.",
            })
            self.assertEqual(status, 200)
            self.assertEqual(done["message_count"], 2)
            status, hist2 = self.call("GET", f"/api/sessions/{sid}/messages?profile={profile}&limit=12&order=latest")
            self.assertEqual(status, 200)
            self.assertEqual(hist2["messages"][-1]["role"], "assistant")

            # Clean up.
            status, _ = self.call("POST", "/api/mock/detached-session", {
                "session_id": sid, "profile": profile, "delete": True,
            })
            self.assertEqual(status, 200)


if __name__ == "__main__":
    unittest.main()
