"""Local-fixture regression tests for v2 multi-task Live Activities in hermes-app-push.

Runs completely isolated in pytest's ``tmp_path`` (never touches ``~/.hermes`` or the network)
and validates the encrypted APNs payload against the relay contract (``Relay/convex/validate.ts``).
"""
from __future__ import annotations

import base64
import importlib.util
import json
import os
import re
import sys
import time
import types
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

PLUGIN_DIR = Path(__file__).resolve().parents[1]


def _load_plugin_package(monkeypatch, tmp_path: Path):
    """Loads Tools/hermes-app-push as an isolated package pointing at tmp_path."""
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))

    # Provide a local redactor stub (matches Hermes's agent.redact interface, no external repo needed).
    agent_mod = types.ModuleType("agent")
    redact_mod = types.ModuleType("agent.redact")
    redact_mod.redact_sensitive_text = lambda text, force=False: re.sub(
        r"(?i)(bearer\s+|token=|password=|api[_-]?key=)\S+", r"\1[REDACTED]", str(text)
    )
    agent_mod.redact = redact_mod
    monkeypatch.setitem(sys.modules, "agent", agent_mod)
    monkeypatch.setitem(sys.modules, "agent.redact", redact_mod)

    # Local stub for active profile & gateway approvals queue.
    state = {"profile": "", "approvals": {}, "titles": {}}

    profiles_mod = types.ModuleType("hermes_cli.profiles")
    profiles_mod.get_active_profile_name = lambda: state["profile"] or "default"
    hermes_cli_mod = types.ModuleType("hermes_cli")
    hermes_cli_mod.profiles = profiles_mod
    monkeypatch.setitem(sys.modules, "hermes_cli", hermes_cli_mod)
    monkeypatch.setitem(sys.modules, "hermes_cli.profiles", profiles_mod)

    approval_mod = types.ModuleType("tools.approval")
    approval_mod.list_gateway_approvals = lambda sk: list(state["approvals"].get(sk, []))
    tools_mod = types.ModuleType("tools")
    tools_mod.approval = approval_mod
    monkeypatch.setitem(sys.modules, "tools", tools_mod)
    monkeypatch.setitem(sys.modules, "tools.approval", approval_mod)

    # Mark tui_gateway loaded so socket answer routes are generated.
    monkeypatch.setitem(sys.modules, "tui_gateway", types.ModuleType("tui_gateway"))

    pkg_name = f"hermes_app_push_test_{abs(hash(str(tmp_path))) % 100000}"
    pkg = types.ModuleType(pkg_name)
    pkg.__path__ = [str(PLUGIN_DIR)]
    monkeypatch.setitem(sys.modules, pkg_name, pkg)

    loaded = {}
    for mod_name in ("crypto", "hostinfo", "progress", "notices", "live_activity", "store", "relay", "core"):
        full = f"{pkg_name}.{mod_name}"
        spec = importlib.util.spec_from_file_location(full, PLUGIN_DIR / f"{mod_name}.py")
        mod = importlib.util.module_from_spec(spec)
        monkeypatch.setitem(sys.modules, full, mod)
        spec.loader.exec_module(mod)
        setattr(pkg, mod_name, mod)
        loaded[mod_name] = mod

    loaded["core"]._session_title = lambda sid: state["titles"].get(sid, f"Chat {sid}")
    return loaded, state


class FakeRelayCapture:
    def __init__(self):
        self.deliveries: list[tuple[str, dict]] = []
        self.url = "https://relay.local.test"
        self.last_error = None

    def ensure_installation(self):
        return "inst_local"

    def installation_id(self):
        return "inst_local"

    def enqueue(self, delivery):
        self.deliveries.append((delivery.device_id, delivery.request))

    def live_for(self, device_id: str) -> list[dict]:
        return [req for dev, req in self.deliveries if dev == device_id and req["push_type"] == "liveactivity"]


def _register_device(push, name: str, *, live_activity: bool = True):
    key = X25519PrivateKey.generate()
    pub = base64.b64encode(key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)).decode()
    token = os.urandom(32).hex()
    res = push.register({
        "device_id": f"dev-{name}",
        "token": token,
        "topic": "co.caffeinatedcode.hermes.dev",
        "environment": "development",
        "public_key": pub,
        "platform": "ios",
        "name": name,
        "preferences": {"live_activity": live_activity},
    })
    assert res["ok"] is True
    return key, token


def _assert_relay_liveactivity_contract(req: dict):
    """Mirrors Relay/convex/validate.ts checks for push_type == 'liveactivity'."""
    assert req["push_type"] == "liveactivity"
    assert req["topic"].endswith(".push-type.liveactivity")
    payload = req["payload"]
    assert list(payload.keys()) == ["aps"]
    aps = payload["aps"]
    allowed_aps = {"timestamp", "event", "content-state", "stale-date", "relevance-score", "alert", "sound", "dismissal-date"}
    assert set(aps.keys()).issubset(allowed_aps)
    assert aps["event"] in ("update", "end")
    cs = aps["content-state"]
    assert set(cs.keys()) == {"phase", "sealed"}
    assert cs["phase"] in ("working", "needsYou", "done")
    sealed = cs["sealed"]
    assert set(sealed.keys()) == {"v", "epk", "box"} and sealed["v"] == 1
    size = len(json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode())
    assert size <= 4096, f"encrypted payload {size} exceeds APNs 4096 byte limit"


def _open_activity(crypto, key, req: dict) -> dict:
    _assert_relay_liveactivity_contract(req)
    return crypto.open_envelope(key, req["payload"]["aps"]["content-state"]["sealed"])


@pytest.fixture
def env(monkeypatch, tmp_path):
    mods, state = _load_plugin_package(monkeypatch, tmp_path)
    store = mods["store"].Store(directory=tmp_path / "plugin-data" / "hermes-app-push")
    push = mods["core"].Push(store=store, config=lambda k, d=None: "Studio Mac" if k == "gateway_name" else d)
    relay = FakeRelayCapture()
    push.relay = relay
    return mods, state, push, relay


def test_live_task_evidence_from_hooks(env):
    mods, state, push, relay = env
    key, _ = _register_device(push, "evidence")
    state["titles"]["s"] = "New Chat"
    push.activity({"device_id": "dev-evidence", "token": os.urandom(36).hex(), "protocol": 2,
                   "session_id": "s", "focus_session_id": "s", "activity_id": "activity"})
    def latest():
        return _open_activity(mods["crypto"], key, relay.live_for("dev-evidence")[-1])
    push.on_pre_llm_call(session_id="s", turn_id="round", user_message="整理相册\n第二行不应显示")
    assert latest()["title"] == "整理相册"
    push.on_post_llm_call(turn_id="round", assistant_response="已整理 42 张照片。\n详细内容")
    push.on_session_end(session_id="s", turn_id="round", completed=True)
    assert latest()["title"] == "整理相册" and latest()["result"] == "已整理 42 张照片。"


def test_parallel_membership_bypasses_tool_throttle(env):
    mods, state, push, relay = env
    key, _ = _register_device(push, "fast")
    push.activity({"device_id": "dev-fast", "token": os.urandom(36).hex(), "protocol": 2,
                   "session_id": "a", "focus_session_id": "a", "activity_id": "parallel"})
    def latest():
        return _open_activity(mods["crypto"], key, relay.live_for("dev-fast")[-1])
    for index, session in enumerate(("a", "b", "c")):
        push.on_pre_llm_call(session_id=session, turn_id="turn-" + session)
        assert latest()["session_id"] == "a"
        assert latest()["other_count"] == index
    push.on_session_end(session_id="a", turn_id="turn-a", completed=True)
    assert latest()["phase"] == "working" and latest()["other_count"] == 1
    push.on_session_end(session_id="c", turn_id="turn-c", completed=True)
    assert latest()["session_id"] == "b" and latest()["other_count"] == 0
    push.on_session_end(session_id="b", turn_id="turn-b", completed=True)
    assert latest()["phase"] == "done"


def test_legacy_v1_client_never_receives_other_sessions_or_overrides(env):
    mods, state, push, relay = env
    crypto = mods["crypto"]
    key_v1, _ = _register_device(push, "old-iphone")
    la_tok = os.urandom(36).hex()

    # Old client omits `protocol`.
    push.activity({"device_id": "dev-old-iphone", "token": la_tok, "session_id": "sess_a", "activity_id": "act-old"})
    push.on_pre_llm_call(session_id="sess_a", turn_id="t_a")
    assert len(relay.live_for("dev-old-iphone")) == 1
    opened_a = _open_activity(crypto, key_v1, relay.live_for("dev-old-iphone")[-1])
    assert opened_a["phase"] == "working" and "others" not in opened_a and "v" not in opened_a

    # Session B starts and asks for approval -> old client MUST NOT receive anything for B!
    push.on_pre_llm_call(session_id="sess_b", turn_id="t_b")
    state["approvals"]["sess_b"] = [{"request_id": "req_b", "command": "git status"}]
    push.on_pre_approval_request(session_key="sess_b", command="git status", description="check", surface="gateway")
    assert len(relay.live_for("dev-old-iphone")) == 1

    # Session A finishes -> old client receives end and its token is cleared.
    push.on_session_end(session_id="sess_a", turn_id="t_a", completed=True)
    pushes = relay.live_for("dev-old-iphone")
    assert len(pushes) == 2
    assert pushes[-1]["payload"]["aps"]["event"] == "end"
    assert "dev-old-iphone" not in push.store.activities()


def test_v2_multi_task_focus_stability_isolation_and_acceptance_override(env):
    mods, state, push, relay = env
    crypto = mods["crypto"]
    state["titles"].update({"sess_a": "Deploy A", "sess_b": "Analyze B", "sess_c": "Draft C"})

    key1, _ = _register_device(push, "iphone-1")
    key2, _ = _register_device(push, "iphone-2")
    tok1, tok2 = os.urandom(36).hex(), os.urandom(36).hex()

    push.activity({"device_id": "dev-iphone-1", "token": tok1, "session_id": "sess_b",
                   "focus_session_id": "sess_b", "focus_profile": "", "activity_id": "act-1", "protocol": 2})
    push.activity({"device_id": "dev-iphone-2", "token": tok2, "session_id": "sess_a",
                   "focus_session_id": "sess_a", "focus_profile": "", "activity_id": "act-2", "protocol": 2})

    # Start B, then A, then C -> iphone-1 stays focused on B, iphone-2 stays focused on A!
    push.on_pre_llm_call(session_id="sess_b", turn_id="t_b")
    push.on_pre_llm_call(session_id="sess_a", turn_id="t_a")
    push.on_pre_llm_call(session_id="sess_c", turn_id="t_c")

    # Force a focus refresh for iphone-1 to inspect multi-task snapshot.
    push.activity({"device_id": "dev-iphone-1", "action": "focus", "focus_session_id": "sess_b",
                   "activity_id": "act-1", "protocol": 2})
    s1 = _open_activity(crypto, key1, relay.live_for("dev-iphone-1")[-1])
    assert s1["v"] == 2 and s1["phase"] == "working"
    assert s1["session_id"] == "sess_b" and s1["focus_session_id"] == "sess_b"
    assert s1["other_count"] == 2 and len(s1["others"]) == 2
    assert "progress" not in s1 and "last_step" not in s1

    # Acceptance case: focused B; A raises approval -> A temporarily overrides on top of iphone-1!
    state["approvals"]["sess_a"] = [{"request_id": "req_a", "command": "swift test"}]
    push.on_pre_approval_request(session_key="sess_a", command="swift test", description="run tests", surface="gateway")
    req_push = relay.live_for("dev-iphone-1")[-1]
    assert req_push["payload"]["aps"]["event"] == "update"
    assert "alert" in req_push["payload"]["aps"]
    s_override = _open_activity(crypto, key1, req_push)
    assert s_override["phase"] == "needsYou"
    assert s_override["session_id"] == "sess_a"
    assert s_override["request_id"] == "req_a"
    assert s_override["is_override"] is True
    assert s_override["focus_session_id"] == "sess_b"
    assert req_push["payload"]["aps"]["stale-date"] <= int(s_override["expires_at"])

    # Resolve A's approval -> iphone-1 restores B (and never clears token!).
    state["approvals"]["sess_a"] = []
    push.on_post_approval_response(session_key="sess_a", session_id="sess_a")
    s_restored = _open_activity(crypto, key1, relay.live_for("dev-iphone-1")[-1])
    assert s_restored["phase"] == "working"
    assert s_restored["session_id"] == "sess_b"
    assert s_restored["is_override"] is False
    assert "dev-iphone-1" in push.store.activities()

    # Now B ends while A and C are still running -> iphone-1 falls back (event='update', token kept!).
    push.on_session_end(session_id="sess_b", turn_id="t_b", completed=True)
    fb_push = relay.live_for("dev-iphone-1")[-1]
    assert fb_push["payload"]["aps"]["event"] == "update"
    s_fb = _open_activity(crypto, key1, fb_push)
    assert s_fb["phase"] == "working" and s_fb["session_id"] in ("sess_a", "sess_c")
    assert "dev-iphone-1" in push.store.activities()

    # End A (C still runs -> still update), then end C (LAST task -> event='end', token cleared!).
    push.on_session_end(session_id="sess_a", turn_id="t_a", completed=True)
    assert relay.live_for("dev-iphone-1")[-1]["payload"]["aps"]["event"] == "update"
    assert "dev-iphone-1" in push.store.activities()

    push.on_session_end(session_id="sess_c", turn_id="t_c", completed=False, failed=True)
    end_push = relay.live_for("dev-iphone-1")[-1]
    assert end_push["payload"]["aps"]["event"] == "end"
    assert "dismissal-date" in end_push["payload"]["aps"]
    s_end = _open_activity(crypto, key1, end_push)
    assert s_end["phase"] == "done" and s_end["ok"] is False
    assert "dev-iphone-1" not in push.store.activities()


def test_cross_profile_overlapping_session_ids_and_activity_id_forget_guard(env):
    mods, state, push, relay = env
    crypto = mods["crypto"]
    key, _ = _register_device(push, "multi-profile")
    tok = os.urandom(36).hex()

    push.activity({"device_id": "dev-multi-profile", "token": tok, "session_id": "shared_1",
                   "focus_session_id": "shared_1", "focus_profile": "", "activity_id": "act-new", "protocol": 2})

    # Stale forget for an older activity_id must NOT erase act-new's token!
    push.activity({"device_id": "dev-multi-profile", "activity_id": "act-stale"})
    assert push.store.activities()["dev-multi-profile"]["activity_id"] == "act-new"

    # Start `shared_1` in default profile and `shared_1` in `ops` profile.
    state["profile"] = ""
    push.on_pre_llm_call(session_id="shared_1", turn_id="t_home")
    state["profile"] = "ops"
    push.on_pre_llm_call(session_id="shared_1", turn_id="t_ops")

    # End ops's shared_1 -> home's shared_1 must remain running!
    push.on_session_end(session_id="shared_1", turn_id="t_ops", completed=True)
    latest = relay.live_for("dev-multi-profile")[-1]
    assert latest["payload"]["aps"]["event"] == "update"
    opened = _open_activity(crypto, key, latest)
    assert opened["session_id"] == "shared_1" and not opened.get("profile")
    assert opened["other_count"] == 0


def test_sanitization_verified_last_step_flagged_and_payload_budget(env):
    mods, state, push, relay = env
    crypto = mods["crypto"]
    key, _ = _register_device(push, "sec")
    tok = os.urandom(36).hex()

    push.activity({"device_id": "dev-sec", "token": tok, "session_id": "s1",
                   "focus_session_id": "s1", "activity_id": "act-sec", "protocol": 2})
    push.on_pre_llm_call(session_id="s1", turn_id="t1")

    # Reset throttle clock so tool call emits immediately.
    push._activity_sent.clear()
    push.on_pre_tool_call(
        tool_name="terminal",
        args={"command": "curl -H 'Authorization: Bearer sk-supersecret12345' /Users/alice/.hermes/.env"},
        session_id="s1",
    )
    tool_state = _open_activity(crypto, key, relay.live_for("dev-sec")[-1])
    assert tool_state["step"] == "Running a command"
    assert tool_state["short_action"] == "Running"
    assert "sk-supersecret" not in json.dumps(tool_state)
    assert "/Users/alice" not in json.dumps(tool_state)
    # Must NOT fabricate last_step on a generic pre_tool_call.
    assert "last_step" not in tool_state

    # Real plan progress increment -> emits progress AND verified last_step.
    push._activity_sent.clear()
    push.on_pre_tool_call(
        tool_name="todo_list",
        args={"todos": [{"content": "Step A /Users/secret", "status": "completed"},
                        {"content": "Step B", "status": "in_progress"},
                        {"content": "Step C", "status": "pending"}]},
        session_id="s1",
    )
    plan_state = _open_activity(crypto, key, relay.live_for("dev-sec")[-1])
    assert plan_state["progress"] == {"done": 1, "total": 3}
    assert plan_state["last_step"] == "Completed step 1 of 3"
    assert isinstance(plan_state["last_step_at"], (int, float))
    assert "/Users/secret" not in json.dumps(plan_state)

    # Flagged & payment approvals carry open_only=True and omit request_id.
    state["approvals"]["s1"] = [{"request_id": "req_pay", "command": "Fill payment card 'Visa' on https://shop.example"}]
    push.on_pre_approval_request(session_key="s1", command="Fill payment card 'Visa' on https://shop.example",
                                 description="card fill", surface="vault-payment")
    pay_state = _open_activity(crypto, key, relay.live_for("dev-sec")[-1])
    assert pay_state["open_only"] is True and "request_id" not in pay_state

    # Oversized state still fits APNs 4096-byte limit after sealing.
    device = push.store.devices()["dev-sec"]
    activity = push.store.activities()["dev-sec"]
    huge_state = {
        "v": 2, "phase": "needsYou", "session_id": "s1",
        "title": "X" * 300,
        "command": "echo " + ("A" * 3500),
        "last_step": "Y" * 300,
        "others": [{"session_id": "s2", "title": "Z" * 200, "short_action": "Working"} for _ in range(2)],
    }
    fitted_req = mods["notices"].activity_request(device, activity, huge_state, alert=True)
    fitted_opened = _open_activity(crypto, key, fitted_req)
    assert fitted_opened["command"].endswith("…")


def test_expiry_pruning_throttling_and_preference_switch(env):
    mods, _state, push, relay = env
    crypto = mods["crypto"]
    key_on, _ = _register_device(push, "on", live_activity=True)
    _key_off, _ = _register_device(push, "off", live_activity=False)

    push.activity({"device_id": "dev-on", "token": os.urandom(36).hex(), "session_id": "s1",
                   "focus_session_id": "s1", "activity_id": "act-on", "protocol": 2})
    push.activity({"device_id": "dev-off", "token": os.urandom(36).hex(), "session_id": "s1",
                   "focus_session_id": "s1", "activity_id": "act-off", "protocol": 2})

    push.on_pre_llm_call(session_id="s1", turn_id="t1")
    # Device with live_activity=False gets nothing; dev-on gets 1 update.
    assert len(relay.live_for("dev-off")) == 0
    assert len(relay.live_for("dev-on")) == 1

    # Immediate second working tool update within 12s is throttled.
    push.on_pre_tool_call(tool_name="read_file", args={}, session_id="s1")
    assert len(relay.live_for("dev-on")) == 1

    # Inject an already-expired live request and a dead-PID task -> pruned on read().
    def inject(data):
        data["live_requests"]["req_expired"] = {
            "request_id": "req_expired", "task_key": "0::s1", "session_id": "s1",
            "kind": "approval", "command": "ls", "expires_at": time.time() - 10, "opened_at": time.time() - 60,
            "pid": os.getpid(),
        }
        data["live_tasks"]["0::dead"] = {
            "session_id": "dead", "profile": "", "title": "Dead", "started_at": time.time() - 10,
            "updated_at": time.time() - 10, "pid": 999999,
        }

    push.store.update(inject)
    snapshot = push.store.read()
    assert "req_expired" not in snapshot["live_requests"]
    assert "0::dead" not in snapshot["live_tasks"]

    # Force focus update to confirm s1 is clean with 0 pending and 0 others.
    push.activity({"device_id": "dev-on", "action": "focus", "focus_session_id": "s1",
                   "activity_id": "act-on", "protocol": 2})
    clean = _open_activity(crypto, key_on, relay.live_for("dev-on")[-1])
    assert clean["phase"] == "working" and clean["other_count"] == 0 and clean["pending_count"] == 0


def test_dispatch_activity_atomic_prevents_focus_token_overwrite_and_resurrection(env):
    """Concurrent focus switch, token rotation, or activity end must never be clobbered or resurrected."""
    mods, _state, push, relay = env
    crypto = mods["crypto"]
    key, _ = _register_device(push, "race")
    tok1 = os.urandom(36).hex()
    tok2 = os.urandom(36).hex()

    push.activity({"device_id": "dev-race", "token": tok1, "session_id": "sess_a",
                   "focus_session_id": "sess_a", "activity_id": "act-1", "protocol": 2})
    push.on_pre_llm_call(session_id="sess_a", turn_id="t_a")
    push.on_pre_llm_call(session_id="sess_b", turn_id="t_b")

    # Simulate a concurrent focus switch & token rotation happening right before _dispatch_activity
    # enters its store lock: the dispatch must read the latest locked focus/token and preserve both!
    orig_update = push.store.update
    injected = {"done": False}

    def racing_update(fn):
        if not injected["done"] and fn.__name__ == "prepare":
            injected["done"] = True
            # Concurrent writer switches focus to sess_b and rotates token to tok2.
            orig_update(lambda d: d["activities"]["dev-race"].update(
                {"focus_session": "sess_b", "session": "sess_b", "token": tok2}
            ))
        return orig_update(fn)

    push.store.update = racing_update
    push._activity_sent.clear()
    push._dispatch_activity(changed_session="sess_a", changed_profile="", force=True)
    push.store.update = orig_update

    stored = push.store.activities()["dev-race"]
    assert stored["focus_session"] == "sess_b"
    assert stored["token"] == tok2
    latest_req = relay.live_for("dev-race")[-1]
    assert latest_req["token"] == tok2
    opened = _open_activity(crypto, key, latest_req)
    assert opened["session_id"] == "sess_b" and opened["focus_session_id"] == "sess_b"

    # Simulate concurrent activity end right before _dispatch_activity runs: must NOT resurrect!
    injected_end = {"done": False}

    def racing_end_update(fn):
        if not injected_end["done"] and fn.__name__ == "prepare":
            injected_end["done"] = True
            orig_update(lambda d: d["activities"].pop("dev-race", None))
        return orig_update(fn)

    before_count = len(relay.live_for("dev-race"))
    push.store.update = racing_end_update
    push._dispatch_activity(changed_session="sess_a", changed_profile="", force=True)
    push.store.update = orig_update

    assert "dev-race" not in push.store.activities()
    assert len(relay.live_for("dev-race")) == before_count

    # Focus command on an already-ended activity must NOT resurrect it either.
    push.activity({"device_id": "dev-race", "action": "focus", "focus_session_id": "sess_a",
                   "activity_id": "act-1", "protocol": 2})
    assert "dev-race" not in push.store.activities()


def test_pre_tool_call_never_admits_untracked_subagents_or_resurrects_finished_tasks(env):
    """Subagent, messaging-platform, untracked, and post-end tool calls must never enter live_tasks."""
    mods, _state, push, relay = env
    crypto = mods["crypto"]
    key, _ = _register_device(push, "sub")
    tok = os.urandom(36).hex()

    push.activity({"device_id": "dev-sub", "token": tok, "session_id": "parent_s",
                   "focus_session_id": "parent_s", "activity_id": "act-sub", "protocol": 2})
    push.on_pre_llm_call(session_id="parent_s", turn_id="t_parent")

    # 1. Subagent turn (parent_session_id set) and Telegram turn (non-notify platform) start and call tools.
    push.on_pre_llm_call(session_id="sub_child", turn_id="t_sub", parent_session_id="parent_s")
    push.on_pre_tool_call(tool_name="read_file", args={}, session_id="sub_child")

    push.on_pre_llm_call(session_id="tg_chat", turn_id="t_tg", platform="telegram")
    push.on_pre_tool_call(tool_name="web_search", args={}, session_id="tg_chat")

    # 2. Completely untracked session calls a tool without pre_llm_call.
    push.on_pre_tool_call(tool_name="terminal", args={"command": "ls"}, session_id="ghost_sess")

    live_tasks = push.store.read()["live_tasks"]
    assert list(live_tasks.keys()) == [mods["live_activity"].task_key("", "parent_s")]

    # Ending the parent turn must actually END the Live Activity (no phantom subagent keeping it alive!).
    push.on_session_end(session_id="parent_s", turn_id="t_parent", completed=True)
    assert relay.live_for("dev-sub")[-1]["payload"]["aps"]["event"] == "end"
    assert push.store.read()["live_tasks"] == {}
    assert "dev-sub" not in push.store.activities()

    # 3. Late tool call after parent_s ended must NOT resurrect parent_s in live_tasks!
    push.on_pre_tool_call(tool_name="read_file", args={}, session_id="parent_s")
    assert push.store.read()["live_tasks"] == {}

    # 4. Cross-profile identical request_id in live_requests stays strictly isolated on resolution.
    t_home = mods["live_activity"].task_key("", "same_s")
    t_ops = mods["live_activity"].task_key("ops", "same_s")
    push.store.upsert_live_request(mods["live_activity"].request_key(t_home, "req_dup"), {
        "request_id": "req_dup", "task_key": t_home, "session_id": "same_s", "profile": "",
        "kind": "approval", "command": "pwd", "opened_at": time.time(),
    })
    push.store.upsert_live_request(mods["live_activity"].request_key(t_ops, "req_dup"), {
        "request_id": "req_dup", "task_key": t_ops, "session_id": "same_s", "profile": "ops",
        "kind": "approval", "command": "ls", "opened_at": time.time(),
    })
    push.store.remove_live_requests(["req_dup"], task_key=t_ops)
    remaining = push.store.read()["live_requests"]
    assert mods["live_activity"].request_key(t_ops, "req_dup") not in remaining
    assert mods["live_activity"].request_key(t_home, "req_dup") in remaining


# Signed basic progress uses the public key returned by the authenticated activity command.
NONCE = "01234567-89ab-4def-8123-456789abcdef"
REGISTRATION = {"device_id": "dev-progress", "activity_id": "live-one", "token": "ab" * 36,
                "session_id": "private-session", "protocol": 2, "action": "register",
                "progress_mode": "balanced", "progress_nonce": NONCE}


def _verified_basic(response, request):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

    assert set(response) == {"ok", "progress_nonce", "progress_key"}
    assert response["ok"] is True and response["progress_nonce"] == NONCE
    raw = base64.b64decode(response["progress_key"], validate=True)
    assert len(raw) == 32 and response["progress_key"] == base64.b64encode(raw).decode()
    aps = request["payload"]["aps"]
    content = aps["content-state"]
    assert set(content) == {"phase", "sealed", "basic"}
    b, sealed = content["basic"], content["sealed"]
    fields = ("mode", "kind", "at", "start", "rev", "completed", "total", "others")
    assert set(b) == {"v", *fields, "sig"} and b["v"] == 1
    assert b["at"] == aps["timestamp"] and 0 <= b["start"] <= b["at"] <= 4102444800
    assert all(type(b[k]) is int for k in ("v", *fields[2:]))
    assert 1 <= b["rev"] <= 2147483647 and 0 <= b["completed"] <= b["total"] <= 9999
    assert 0 <= b["others"] <= 999
    assert NONCE not in json.dumps(request) and response["progress_key"] not in json.dumps(request)
    assert len(json.dumps(request["payload"], separators=(",", ":")).encode()) <= 4096
    parts = ["pilot-basic-v1", NONCE, content["phase"], *(str(b[k]) for k in fields),
             str(sealed["v"]), sealed["epk"], sealed["box"]]
    sig = base64.b64decode(b["sig"], validate=True)
    assert len(sig) == 64 and b["sig"] == base64.b64encode(sig).decode()
    Ed25519PublicKey.from_public_bytes(raw).verify(sig, "\n".join(parts).encode())
    return b


def test_signed_basic_from_hooks(env):
    mods, state, push, relay = env
    device_key, _ = _register_device(push, "progress")
    session = REGISTRATION["session_id"]
    state["titles"][session] = "private-title"
    response = push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id=session, turn_id="turn")
    first = relay.live_for("dev-progress")[-1]
    basic = _verified_basic(response, first)
    assert basic["mode"] == "balanced" and basic["kind"] == "think" and basic["rev"] == 1
    assert basic["completed"] == basic["total"] == basic["others"] == 0
    opened = mods["crypto"].open_envelope(device_key, first["payload"]["aps"]["content-state"]["sealed"])
    assert opened["title"] == "private-title" and int(opened["started_at"]) == basic["start"]
    assert "basic" not in opened and "progress_nonce" not in opened

    push.on_pre_tool_call(session_id=session, tool_name="todo", args={"items": [{"status": "done"}, {}]})
    push._activity_sent.clear()
    push.on_pre_tool_call(session_id=session, tool_name="web_search", args={"query": "private-query"})
    second = relay.live_for("dev-progress")[-1]
    search = _verified_basic(response, second)
    assert search["kind"] == "search" and search["rev"] == 2
    assert (search["completed"], search["total"]) == (1, 2)
    assert "private-" not in json.dumps(second)
    push.on_post_llm_call(turn_id="turn", assistant_response="private-result")
    push.on_session_end(session_id=session, turn_id="turn", completed=True)
    final = relay.live_for("dev-progress")[-1]
    done = _verified_basic(response, final)
    assert done["kind"] == "done" and done["rev"] == 3 and done["start"] == basic["start"]
    assert final["payload"]["aps"]["event"] == "end" and not push.store.activities()
    assert "private-" not in json.dumps(final)


def _fake_sender(mods, push, monkeypatch, replies):
    import httpx
    relay = mods["relay"].Relay(push.store, lambda: "https://fake.invalid", lambda: "Fake")
    monkeypatch.setattr(relay, "ensure_installation", lambda client: "fake")
    monkeypatch.setattr(mods["relay"].time, "sleep", lambda _: None)
    attempts = []

    class Client:
        def post(self, url, json, headers):
            attempts.append(json)
            reply = replies[len(attempts) - 1]
            if isinstance(reply, Exception):
                raise reply
            return httpx.Response(reply[0], json=reply[1])

    return relay, Client(), attempts


def test_basic_legacy_relay_fallback(env, monkeypatch):
    mods, _, push, capture = env
    _register_device(push, "progress")
    push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    request = capture.live_for("dev-progress")[-1]
    relay, client, attempts = _fake_sender(mods, push, monkeypatch, [
        (400, {"error": "content-state must be {phase, sealed}"}), (200, {"status": 200})])
    assert relay.send(request, client)["status"] == 200
    assert len(attempts) == 2
    expected = json.loads(json.dumps(request))
    del expected["payload"]["aps"]["content-state"]["basic"]
    assert attempts == [request, expected]


def test_activity_timeout_is_ambiguous(env, monkeypatch):
    mods, _, push, capture = env
    _register_device(push, "progress")
    push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    request = capture.live_for("dev-progress")[-1]
    relay, client, attempts = _fake_sender(mods, push, monkeypatch, [TimeoutError(), (200, {"status": 200})])
    with pytest.raises(TimeoutError):
        relay.send(request, client)
    assert len(attempts) == 1


@pytest.mark.parametrize("changes", [
    {"progress_nonce": None}, {"progress_nonce": NONCE.upper()}, {"progress_nonce": NONCE + "\n"},
    {"progress_nonce": ["unexpected"]}, {"progress_mode": "strict"}, {"progress_mode": "Full"},
    {"progress_mode": ["full"]}, {"progress_mode": None}, {"activity_id": ""}, {"activity_id": " "},
    {"protocol": 1}, {"protocol": 2.0}, {"action": "unknown"},
])
def test_progress_requires_explicit_opt_in(env, changes):
    mods, _, push, relay = env
    key, _ = _register_device(push, "progress")
    assert push.activity({**REGISTRATION, **changes}) == {"ok": True}
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    _open_activity(mods["crypto"], key, relay.live_for("dev-progress")[-1])
    assert "progress" not in push.store.activities()["dev-progress"]


def test_progress_key_lifetime_and_focus(env, caplog):
    mods, _, push, relay = env
    key, _ = _register_device(push, "progress")
    focus = {**REGISTRATION, "action": "focus", "focus_session_id": "other", "progress_mode": "full"}
    del focus["token"]
    assert push.activity(focus) == {"ok": True}
    assert not push.store.activities()
    assert push.activity({**REGISTRATION, "progress_mode": "strict"}) == {"ok": True}
    assert push.activity(focus) == {"ok": True}  # An earlier strict registration didn't opt in.
    response = push.activity(REGISTRATION)
    seed = push.store.activities()["dev-progress"]["progress"]["seed"]
    assert push.store.path.stat().st_mode & 0o777 == 0o600
    assert push.store.dir.stat().st_mode & 0o777 == 0o700
    assert seed not in json.dumps([push.status({"device_id": "dev-progress"}), push.store.devices(), response])

    push.on_pre_llm_call(session_id="private-session", turn_id="one")
    push.on_pre_llm_call(session_id="other", turn_id="two")
    push.on_pre_tool_call(session_id="other", tool_name="patch", args={"path": "private-file"})
    assert push.activity(focus) == response
    changed = _verified_basic(response, relay.live_for("dev-progress")[-1])
    assert (changed["kind"], changed["others"], changed["mode"]) == ("editFile", 1, "full")

    # A different process rotates the token carrying a stale focus. A focus can carry the old token.
    peer = mods["core"].Push(store=mods["store"].Store(directory=push.store.dir))
    peer.relay = relay
    rotated = "bc" * 36
    assert peer.activity({**REGISTRATION, "token": rotated}) == response
    assert push.store.activities()["dev-progress"]["focus_session"] == "other"
    assert push.activity({**focus, "token": REGISTRATION["token"]}) == response
    latest = relay.live_for("dev-progress")[-1]
    assert latest["token"] == rotated and _verified_basic(response, latest)["rev"] > changed["rev"]
    opened = mods["crypto"].open_envelope(key, latest["payload"]["aps"]["content-state"]["sealed"])
    assert opened["session_id"] == "other" and "progress_kind" not in opened
    assert seed not in json.dumps([opened, relay.deliveries]) and seed not in caplog.text

    assert peer.activity({**focus, "progress_mode": "strict"}) == {"ok": True}
    _open_activity(mods["crypto"], key, relay.live_for("dev-progress")[-1])
    assert peer.activity(focus) == response
    replacement = {**REGISTRATION, "activity_id": "live-two", "progress_nonce": "f" + NONCE[1:]}
    new = peer.activity(replacement)
    assert new["progress_key"] != response["progress_key"] and new["progress_nonce"] == replacement["progress_nonce"]
    assert seed not in push.store.path.read_text()
    assert push.activity({**focus, "token": REGISTRATION["token"]}) == {"ok": True}
    assert peer.activity(replacement) == new
    push.unregister({"device_id": "dev-progress"})
    assert not push.store.activities()


def test_progress_only_for_visible_work_without_requests(env):
    mods, state, push, relay = env
    key, _ = _register_device(push, "progress")
    response = push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="one")
    push.on_pre_llm_call(session_id="other", turn_id="two")
    push.on_pre_tool_call(session_id="other", tool_name="patch")
    state["approvals"]["other"] = [{"request_id": "approval", "command": "echo private-value"}]
    push.on_pre_approval_request(session_key="other", command="echo private-value", surface="gateway")
    request = relay.live_for("dev-progress")[-1]
    opened = _open_activity(mods["crypto"], key, request)
    assert opened["phase"] == "needsYou" and opened["is_override"] and opened["request_id"] == "approval"
    assert "alert" in request["payload"]["aps"]
    state["approvals"]["other"] = []
    push.on_post_approval_response(session_key="other")
    restored = _verified_basic(response, relay.live_for("dev-progress")[-1])
    assert restored["kind"] == "think" and restored["others"] == 1

    push.preferences({"device_id": "dev-progress", "preferences": {"show_details": "never"}})
    push.on_session_end(session_id="other", turn_id="two", completed=True)
    _open_activity(mods["crypto"], key, relay.live_for("dev-progress")[-1])
    push.on_session_end(session_id="private-session", turn_id="one", completed=True)
    _open_activity(mods["crypto"], key, relay.live_for("dev-progress")[-1])


@pytest.mark.parametrize("tool,balanced,full", [
    ("inspect_code", "read", "inspectCode"), ("run_tests", "test", "runTests"),
    ("web_extract", "read", "fetchPage"), ("write_file", "write", "editFile"),
    ("update_plan", "work", "planTasks"), ("build_app", "build", "buildApp"),
    ("terminal", "work", "work"), ("mcp_private_run_tests", "work", "work"),
])
def test_progress_kind_only_from_tool_name(env, tool, balanced, full):
    _, state, push, relay = env
    state["titles"]["private-session"] = "run_tests build_app fetchPage"
    for name, mode in [("progress", "balanced"), ("full", "full")]:
        _register_device(push, name)
        push.activity({**REGISTRATION, "device_id": "dev-" + name, "activity_id": name, "progress_mode": mode})
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    push._activity_sent.clear()
    push.on_pre_tool_call(session_id="private-session", tool_name=tool, args={"command": "run_tests build_app"})
    for name, expected in [("progress", balanced), ("full", full)]:
        req = relay.live_for("dev-" + name)[-1]
        assert req["payload"]["aps"]["content-state"]["basic"]["kind"] == expected


@pytest.mark.parametrize("completed,expected", [(True, "donePlan"), (False, "done")])
def test_full_terminal_plan(env, completed, expected):
    _, _, push, relay = env
    _register_device(push, "progress")
    response = push.activity({**REGISTRATION, "progress_mode": "full"})
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    push.on_pre_tool_call(session_id="private-session", tool_name="todo", args={"items": [{"status": "completed"}]})
    push.on_session_end(session_id="private-session", turn_id="turn", completed=completed)
    b = _verified_basic(response, relay.live_for("dev-progress")[-1])
    assert b["completed"] == b["total"] == 1 and b["kind"] == expected


def test_basic_bounds_and_budget(env):
    mods, _, push, _ = env
    key, _ = _register_device(push, "progress")
    response = push.activity(REGISTRATION)
    device = push.store.devices()["dev-progress"]
    activity = push.store.activities()["dev-progress"]

    def make(**fields):
        snap = {"v": 2, "phase": "working", "revision": 1, **fields}
        return mods["notices"].activity_request(device, activity, snap)

    for fields in ({"is_override": True}, {"request_id": "pending"}, {"pending_count": 1},
                   {"answer": {}}, {"command": "private"}, {"request_kind": "question"},
                   {"revision": 0}, {"revision": True}, {"revision": 2147483648}, {"other_count": 1000},
                   {"started_at": time.time() + 10}, {"started_at": -1}):
        _open_activity(mods["crypto"], key, make(**fields))
    edge = _verified_basic(response, make(progress={"done": 9999, "total": 9999}, other_count=999, revision=2147483647))
    assert edge["start"] == 0 and edge["completed"] == edge["total"] == 9999
    for plan in ({"done": 1, "total": 0}, {"done": True, "total": 1}, {"done": 9999, "total": 10000}):
        b = _verified_basic(response, make(progress=plan))
        assert b["completed"] == b["total"] == 0

    # The sealed snapshot fits exactly as before. Omit basic instead of cutting its text.
    title = "文" * 910
    tight = make(title=title)
    assert _open_activity(mods["crypto"], key, tight)["title"] == title
    _verified_basic(response, make(title="文" * 4000))


@pytest.mark.parametrize("reply", [
    (400, {"error": "token must be hex"}), (400, {"error": "content-state must be {phase, sealed}", "status": 400}),
    (200, {"status": 400, "reason": "BadDeviceToken"}), (200, {"status": 410, "reason": "Unregistered"}),
    (200, {"status": 400, "reason": "BadTopic"}), (502, {"error": "couldn't reach APNs"}),
    (200, {"status": 200}),
])
def test_basic_never_downgrades_on_other_responses(env, monkeypatch, reply):
    mods, _, push, capture = env
    _register_device(push, "progress")
    push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    request = capture.live_for("dev-progress")[-1]
    relay, client, attempts = _fake_sender(mods, push, monkeypatch, [reply, (200, {"status": 200})])
    if reply[0] == 200 and reply[1].get("reason") != "BadTopic":
        assert relay.send(request, client) == reply[1]
    else:
        with pytest.raises(mods["relay"].RelayError):
            relay.send(request, client)
    assert attempts == [request]


def test_late_focus_cannot_rebind_ended_activity(env):
    _, _, push, _ = env
    _register_device(push, "progress")
    push.activity(REGISTRATION)
    push.activity({"device_id": "dev-progress", "action": "end", "activity_id": "live-one", "protocol": 2})
    assert push.activity({**REGISTRATION, "action": "focus"}) == {"ok": True}
    assert not push.store.activities()


def test_signed_update_overtaken_while_sealing(env, monkeypatch):
    mods, _, push, capture = env
    _register_device(push, "progress")
    reply = push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    original = mods["notices"].activity_request

    def race(*args, **kwargs):
        monkeypatch.setattr(mods["notices"], "activity_request", original)
        push.activity({**REGISTRATION, "action": "focus", "focus_session_id": "other"})
        return original(*args, **kwargs)

    monkeypatch.setattr(mods["notices"], "activity_request", race)
    push.on_pre_llm_call(session_id="other", turn_id="second")
    assert [_verified_basic(reply, r)["rev"] for r in capture.live_for("dev-progress")] == [1, 3]


@pytest.mark.parametrize("mode", ["strict", None, "unknown", "balanced"])
def test_device_policy_limits_late_focus_after_privacy_change(env, mode):
    mods, _, push, relay = env
    key, _ = _register_device(push, "progress")
    old = {**REGISTRATION, "progress_mode": "full"}
    push.activity(old)
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    push.preferences({"device_id": "dev-progress", "preferences": {"show_details": "always", "progress_mode": mode}})
    push.activity({**old, "action": "focus"})
    _open_activity(mods["crypto"], key, relay.live_for("dev-progress")[-1])


def test_public_progress_fixture(env):
    """Run with pytest -s to print a fresh public interop vector. No routing data or private keys."""
    mods, _, push, capture = env
    _register_device(push, "progress")
    name = mods["core"].__package__
    spec = importlib.util.spec_from_file_location(name, PLUGIN_DIR / "__init__.py")
    plugin = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(plugin)
    plugin._push = push
    reply = json.loads(plugin.handle_command("activity " + json.dumps(REGISTRATION)))
    plugin._hook("pre_llm_call")(session_id="private-session", turn_id="turn")
    request = capture.live_for("dev-progress")[-1]
    _verified_basic(reply, request)
    assert json.loads(plugin.handle_command("status {}"))["version"] == "1.6.0"
    print(json.dumps({"reply": reply, "payload": request["payload"]}, separators=(",", ":")))


def test_stale_nonce_focus_cannot_replace_newer_progress(env):
    _, _, push, capture = env
    _register_device(push, "progress")
    response = push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="one")
    push.on_pre_llm_call(session_id="other", turn_id="two")
    count = len(capture.live_for("dev-progress"))
    stale = {**REGISTRATION, "action": "focus", "focus_session_id": "other", "progress_nonce": "a" + NONCE[1:]}
    assert push.activity(stale) == {"ok": True}
    assert len(capture.live_for("dev-progress")) == count
    push._activity_sent.clear()
    push.on_pre_tool_call(session_id="private-session", tool_name="patch")
    assert _verified_basic(response, capture.live_for("dev-progress")[-1])["kind"] == "write"


def test_progress_degrades_to_sealed_if_signing_state_is_corrupt(env):
    mods, _, push, capture = env
    key, _ = _register_device(push, "progress")
    push.activity(REGISTRATION)
    push.store.update(lambda s: s["activities"]["dev-progress"]["progress"].pop("nonce"))
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    _open_activity(mods["crypto"], key, capture.live_for("dev-progress")[-1])


def test_basic_signature_rejects_substituted_ciphertext(env):
    from cryptography.exceptions import InvalidSignature

    _, _, push, capture = env
    _register_device(push, "progress")
    response = push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="one")
    push.on_pre_llm_call(session_id="other", turn_id="two")
    first, second = capture.live_for("dev-progress")
    altered = json.loads(json.dumps(first))
    altered["payload"]["aps"]["content-state"]["sealed"] = second["payload"]["aps"]["content-state"]["sealed"]
    with pytest.raises(InvalidSignature):
        _verified_basic(response, altered)


def test_basic_legacy_retry_stops_on_ambiguous_delivery(env, monkeypatch):
    mods, _, push, capture = env
    _register_device(push, "progress")
    push.activity(REGISTRATION)
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    request = capture.live_for("dev-progress")[-1]
    relay, client, attempts = _fake_sender(mods, push, monkeypatch, [
        (400, {"error": "content-state must be {phase, sealed}"}), TimeoutError(), (200, {"status": 200})])
    with pytest.raises(TimeoutError):
        relay.send(request, client)
    assert len(attempts) == 2
    _assert_relay_liveactivity_contract(attempts[-1])


def test_focus_can_opt_in_with_registered_token_and_preserve_device_isolation(env):
    _, _, push, capture = env
    _register_device(push, "progress")
    _register_device(push, "other")
    assert push.activity({**REGISTRATION, "progress_mode": "strict"}) == {"ok": True}
    first = push.activity({**REGISTRATION, "action": "focus"})
    second = push.activity({**REGISTRATION, "device_id": "dev-other", "token": "cf" * 36})
    assert first["progress_key"] != second["progress_key"]
    push.on_pre_llm_call(session_id="private-session", turn_id="turn")
    push._activity_sent.clear()
    push.on_pre_tool_call(session_id="private-session", tool_name="web_extract")
    for device, reply in [("dev-progress", first), ("dev-other", second)]:
        assert _verified_basic(reply, capture.live_for(device)[-1])["kind"] == "read"


def test_explicit_end_clears_signing_state_even_with_cached_token(env):
    _, _, push, _ = env
    _register_device(push, "progress")
    push.activity(REGISTRATION)
    assert push.activity({**REGISTRATION, "action": "end"}) == {"ok": True}
    assert not push.store.activities()
