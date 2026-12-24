"""The session authority's `session.mutate` and `session.detach` (mutations.py), shaped like Hermes's own
(gateway/session_controls.py@v1.0.0:822-870, 1007-1028): the fences `session.resume` carries, exact
params, a lost race refused with the fresh fences, `session_busy` mid-turn, a retry applied once, and the
old one-call methods answering -32601.

    python3 -I -m unittest discover -s Tools/mock-hermes/tests -p test_mutations.py
"""

import importlib.util
import pathlib
import time
import unittest

from test_sending import MockCase, TOKEN

MOCK = pathlib.Path(__file__).resolve().parent.parent


class Mutations(MockCase):
    flags = ("--session-relay",)

    def messages(self, stored):
        status, page = self.call("GET", f"/api/sessions/{stored}/messages", port=self.gateway)
        self.assertEqual(status, 200)
        return page["data"]

    def chat_with_a_turn(self):
        ws, sid, stored = self.open_chat()
        self.submit(ws, sid, "hello", submission_id=f"turn-{time.time()}")
        self.until_event(ws, "message.complete")
        time.sleep(0.3)
        return ws, sid, stored

    def fences(self, ws, stored):
        return self.rpc(ws, "session.resume", {"session_id": stored, "omit_messages": True})["result"]

    def mutate(self, ws, snapshot, operation, payload, request_id, **override):
        params = {"session_id": snapshot["session_id"], "request_id": request_id,
                  "expected_revision": snapshot["revision"], "expected_generation": snapshot["execution_generation"],
                  "operation": operation, "payload": payload, **override}
        return self.rpc(ws, "session.mutate", params)

    def test_resume_carries_fences_and_no_turn_start(self):
        ws, _sid, stored = self.chat_with_a_turn()
        snapshot = self.fences(ws, stored)
        for key in ("subscription_id", "revision", "execution_generation", "stored_session_id"):
            self.assertIn(key, snapshot)
        self.assertEqual(snapshot["stored_session_id"], stored)
        self.assertNotIn("turn_started_at", snapshot)
        self.assertNotIn("inflight", snapshot)

    def test_branch_copies_through_a_message_and_bumps_the_revision(self):
        ws, _sid, stored = self.chat_with_a_turn()
        rows = self.messages(stored)
        snapshot = self.fences(ws, stored)
        answer = self.mutate(ws, snapshot, "branch", {"through_message_id": rows[0]["id"]}, "branch-1")
        child = answer["result"]["branched_session_id"]
        self.assertEqual(answer["result"]["copied_messages"], 1)
        self.assertEqual([row["content"] for row in self.messages(child)], [rows[0]["content"]])
        self.assertEqual(self.fences(ws, stored)["revision"], snapshot["revision"] + 1)

    def test_the_same_request_id_is_applied_once(self):
        ws, _sid, stored = self.chat_with_a_turn()
        rows = self.messages(stored)
        snapshot = self.fences(ws, stored)
        first = self.mutate(ws, snapshot, "branch", {"through_message_id": rows[0]["id"]}, "once")
        again = self.mutate(ws, snapshot, "branch", {"through_message_id": rows[0]["id"]}, "once")
        self.assertEqual(first["result"], again["result"])

    def test_a_model_mutation_switches_the_model_and_bumps_the_revision(self):
        ws, _sid, stored = self.open_chat()
        snapshot = self.fences(ws, stored)
        answer = self.mutate(ws, snapshot, "model",
                             {"model": "openai/gpt-5", "provider": "openrouter", "reasoning": "high"}, "model-1")
        result = answer["result"]
        self.assertEqual((result["operation"], result["model"], result["provider"]),
                         ("model", "openai/gpt-5", "openrouter"))
        self.assertEqual(result["revision"], snapshot["revision"] + 1)
        self.assertEqual(result["execution_generation"], snapshot["execution_generation"])
        after = self.fences(ws, stored)
        self.assertEqual(after["revision"], snapshot["revision"] + 1)
        self.assertEqual((after["info"]["model"], after["info"]["provider"]), ("openai/gpt-5", "openrouter"))

    def test_an_expensive_model_mutation_waits_for_a_confirm_token_for_its_target(self):
        ws, _sid, stored = self.open_chat()
        snapshot = self.fences(ws, stored)
        payload = {"model": "anthropic/claude-opus-4.6", "provider": "openrouter"}
        refused = self.mutate(ws, snapshot, "model", payload, "guard-1")["result"]
        self.assertEqual(refused["status"], "confirmation_required")
        self.assertIs(refused["confirm_required"], True)
        token = refused["confirm"]
        self.assertTrue(token)
        self.assertEqual(self.fences(ws, stored)["info"]["model"], "anthropic/claude-sonnet-4.6")
        # The token names one target: another expensive model still waits.
        other = self.mutate(ws, snapshot, "model",
                            {**payload, "model": "anthropic/claude-opus-5.5"}, "guard-2")["result"]
        self.assertEqual(other["status"], "confirmation_required")
        cross = self.mutate(ws, snapshot, "model",
                            {**payload, "model": "anthropic/claude-opus-5.5", "confirm": token}, "guard-3")["result"]
        self.assertEqual(cross["status"], "confirmation_required")
        # The exact target with its own token switches; a guard changes no revision.
        confirmed = self.mutate(ws, snapshot, "model", {**payload, "confirm": token}, "guard-4")["result"]
        self.assertEqual((confirmed["model"], confirmed["provider"]), (payload["model"], payload["provider"]))
        self.assertEqual(confirmed["revision"], snapshot["revision"] + 1)
        self.assertEqual(self.fences(ws, stored)["info"]["model"], payload["model"])

    def test_a_reasoning_mutation_sets_the_level(self):
        ws, _sid, stored = self.open_chat()
        snapshot = self.fences(ws, stored)
        result = self.mutate(ws, snapshot, "reasoning", {"effort": "high"}, "reason-1")["result"]
        self.assertEqual(result["operation"], "reasoning")
        self.assertEqual(result["effort"], "high")
        self.assertEqual(result["model"], "anthropic/claude-sonnet-4.6")
        self.assertEqual(result["revision"], snapshot["revision"] + 1)
        cleared = self.mutate(ws, self.fences(ws, stored), "reasoning", {"effort": None}, "reason-2")["result"]
        self.assertIsNone(cleared["effort"])

    def test_a_model_mutation_during_a_turn_is_deferred_and_takes_over_the_next_turn(self):
        ws, sid, stored = self.open_chat()
        self.submit(ws, sid, "short hello")
        self.until_event(ws, "message.start")
        snapshot = self.fences(ws, stored)
        result = self.mutate(ws, snapshot, "model",
                             {"model": "openai/gpt-5", "provider": "openrouter"}, "defer-1")["result"]
        self.assertEqual(result["status"], "deferred")
        self.until_event(ws, "session.info", seconds=40, where=lambda p: p.get("running") is False)
        self.submit(ws, sid, "short hello")
        self.until_event(ws, "message.complete")
        _, calls = self.call("GET", f"/api/mock/calls?stored={stored}")
        submits = [call for call in calls["calls"] if call["method"] == "prompt.submit"]
        self.assertEqual([call["model"] for call in submits], ["anthropic/claude-sonnet-4.6", "openai/gpt-5"])

    def test_a_model_mutation_on_a_closed_runtime_is_not_found(self):
        ws, _sid, stored = self.open_chat()
        snapshot = self.fences(ws, stored)
        status, closed = self.call("POST", "/api/mock/close-sessions", {"session_id": stored})
        self.assertEqual((status, closed["closed"]), (200, 1))
        answer = self.mutate(ws, snapshot, "model",
                             {"model": "openai/gpt-5", "provider": "openrouter"}, "gone")
        self.assertEqual(self.refusal(answer)[:2], (4001, "not_found"))

    def test_a_lost_race_is_refused_with_the_fresh_fences(self):
        ws, _sid, stored = self.chat_with_a_turn()
        snapshot = self.fences(ws, stored)
        self.rpc(ws, "mock.mutate.conflict", {"count": 1})
        answer = self.mutate(ws, snapshot, "rewind", {"target_message_id": self.messages(stored)[0]["id"]}, "race")
        code, reason, _ = self.refusal(answer)
        self.assertEqual((code, reason), (4001, "revision_conflict"))
        data = answer["error"]["data"]
        retried = self.mutate(ws, snapshot, "rewind", {"target_message_id": self.messages(stored)[0]["id"]}, "race",
                              expected_revision=data["revision"], expected_generation=data["execution_generation"])
        self.assertGreaterEqual(retried["result"]["rewound_count"], 1)
        self.assertEqual(self.messages(stored), [])

    def test_a_stale_generation_and_extra_fields_are_refused(self):
        ws, _sid, stored = self.chat_with_a_turn()
        snapshot = self.fences(ws, stored)
        stale = self.mutate(ws, snapshot, "branch", {}, "stale", expected_generation=snapshot["execution_generation"] + 5)
        self.assertEqual(self.refusal(stale)[:2], (4001, "stale_generation"))
        extra = self.mutate(ws, snapshot, "branch", {}, "extra", count=1)
        self.assertEqual(self.refusal(extra)[:2], (4001, "invalid_params"))

    def test_only_policy_operations_must_name_the_generation(self):
        # gateway/session_mutations.py@v1.0.0:153-158: `expected_generation` is optional, except for _POLICY.
        ws, _sid, stored = self.chat_with_a_turn()
        snapshot = self.fences(ws, stored)
        params = {"session_id": snapshot["session_id"], "request_id": "no-generation",
                  "expected_revision": snapshot["revision"], "operation": "workspace", "payload": {"cwd": "~"}}
        self.assertEqual(self.refusal(self.rpc(ws, "session.mutate", params))[:2], (4001, "invalid_params"))
        branched = self.rpc(ws, "session.mutate", {**params, "operation": "branch", "payload": {}})
        self.assertIn("result", branched)

    def test_a_running_turn_refuses_with_session_busy(self):
        ws, sid, stored = self.open_chat()
        self.submit(ws, sid, "slow please", submission_id="slow-1")
        self.until_event(ws, "message.start")
        snapshot = self.fences(ws, stored)
        answer = self.mutate(ws, snapshot, "workspace", {"cwd": "~"}, "busy")
        self.assertEqual(self.refusal(answer)[:2], (4001, "session_busy"))
        self.rpc(ws, "session.interrupt", {"session_id": sid})

    def test_detach_takes_exactly_its_subscription(self):
        ws, _sid, stored = self.chat_with_a_turn()
        snapshot = self.fences(ws, stored)
        loose = self.rpc(ws, "session.detach", {"session_id": snapshot["session_id"], "subscription_id": "sub_other"})
        self.assertFalse(loose["result"]["detached"])
        extra = self.rpc(ws, "session.detach", {"session_id": snapshot["session_id"],
                                                "subscription_id": snapshot["subscription_id"], "force": True})
        self.assertEqual(self.refusal(extra)[:2], (4001, "invalid_params"))
        answer = self.rpc(ws, "session.detach", {"session_id": snapshot["session_id"],
                                                 "subscription_id": snapshot["subscription_id"]})
        self.assertTrue(answer["result"]["detached"])

    def test_the_old_one_call_methods_are_unknown(self):
        ws, sid, _stored = self.open_chat()
        for method in ("session.branch", "session.undo", "session.close", "session.workspace.move"):
            answer = self.rpc(ws, method, {"session_id": sid})
            self.assertEqual(answer["error"]["code"], -32601, method)

class CompactedRows(unittest.TestCase):
    """The rows of a long chat after `compact_rows`, id by id (docs/development.md)."""

    def test_ids_as_hermes_shows_them_after_one_and_two_compactions(self):
        spec = importlib.util.spec_from_file_location("mock_backend", MOCK / "backend.py")
        backend = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(backend)
        rows = []

        def store(content):
            rows.append({"id": max((row["id"] for row in rows), default=0) + 1, "content": content})
            return rows[-1]

        def compact():
            backend.compact_rows(rows, lambda: store(backend.COMPACTION_SUMMARY))

        for index in range(120):
            store(f"message {index + 1}")
        compact()
        store("message 121")
        self.assertEqual([row["id"] for row in rows],
                         [121, 122, 123, *range(4, 101), *range(125, 145), 124, 145])
        compact()
        # The first summary keeps its id and its place; the row after it is one of the last 20 now.
        self.assertEqual([row["id"] for row in rows],
                         [146, 147, 148, *range(4, 101), 125, *range(150, 169), 124, 169, 149])
        said = [row["content"] for row in rows if row["content"] != backend.COMPACTION_SUMMARY]
        self.assertEqual(said, [f"message {index + 1}" for index in range(121)])


class LegacyCompress(MockCase):
    """A gateway without the session authority keeps the one-call `session.compress`."""

    def test_session_compress_still_compacts(self):
        ws, sid, stored = self.open_chat(title="Bot Chat")
        self.submit(ws, sid, "hello")
        self.until_event(ws, "message.complete")
        time.sleep(0.3)
        path = f"/api/sessions/{stored}/messages?profile=default"
        before = self.call("GET", path)[1]["messages"]
        answer = self.rpc(ws, "session.compress", {"session_id": sid})
        self.assertEqual(answer["result"]["status"], "compressed")
        after = self.call("GET", path)[1]["messages"]
        self.assertEqual([row["content"] for row in after[:-1]], [row["content"] for row in before])
        self.assertGreater(min(row["id"] for row in after), max(row["id"] for row in before))
        self.assertTrue(answer["result"]["summary"]["headline"].startswith("Compressed: "))
        unknown = self.rpc(ws, "session.mutate", {"session_id": sid})
        self.assertEqual(unknown["error"]["code"], -32601)

if __name__ == "__main__":
    unittest.main()
