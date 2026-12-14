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


if __name__ == "__main__":
    unittest.main()
