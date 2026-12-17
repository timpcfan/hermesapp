"""Opt-in, read-only Live Activity progress. Only the activity RPC returns the verification key."""
from __future__ import annotations

import base64
import os
import re

from cryptography.exceptions import UnsupportedAlgorithm
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

_NONCE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
_MODES = ("balanced", "full")

# Only structured tool names reach this table. Never infer an action from arguments or prose.
_TOOL_KINDS = {
    "web_search": "search", "x_search": "search", "search_files": "search", "session_search": "search",
    "read_file": "read", "inspect_code": "inspectCode", "web_extract": "fetchPage",
    "write_file": "editFile", "patch": "editFile", "run_tests": "runTests", "build_app": "buildApp",
    "todo": "planTasks", "todo_list": "planTasks", "update_plan": "planTasks",
}
_GENERAL = {"inspectCode": "read", "fetchPage": "read", "editFile": "write", "runTests": "test",
            "buildApp": "build", "planTasks": "work"}
_WORKING = {"think", "work", "search", "read", "write", "test", "build", *_GENERAL}


def tool_kind(name: str) -> str:
    return _TOOL_KINDS.get(name, "work") if isinstance(name, str) else "work"


def valid_nonce(value: object) -> bool:
    return isinstance(value, str) and _NONCE.fullmatch(value) is not None


def _private(seed: str) -> Ed25519PrivateKey:
    return Ed25519PrivateKey.from_private_bytes(base64.b64decode(seed, validate=True))


def configure(activity: dict, args: dict) -> dict:
    """Called under the store lock. A strict interval disables signing without changing a pin."""
    previous = activity.get("progress")
    if isinstance(previous, dict):
        previous["mode"] = "strict"
    else:
        previous = {}
    nonce, mode = args.get("progress_nonce"), args.get("progress_mode")
    identifier = args.get("activity_id")
    # Store writes state.json with mode 0600. Windows can't enforce that mode with chmod.
    if (os.name != "posix" or type(args.get("protocol")) is not int or args["protocol"] != 2
            or not isinstance(identifier, str) or not identifier.strip() or identifier != activity["activity_id"]
            or not valid_nonce(nonce) or mode not in _MODES
            or args.get("action", "register") not in ("register", "focus")):
        return {}
    try:
        if previous.get("nonce") == nonce:
            seed = previous["seed"]
            key = _private(seed)
        else:
            # A tokenless focus may only reuse a key the same activity already established.
            if not args.get("token") or args["token"].lower() != activity["token"]:
                return {}
            key = Ed25519PrivateKey.generate()
            raw = key.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw,
                                    serialization.NoEncryption())
            seed = base64.b64encode(raw).decode()
        public = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    except (KeyError, TypeError, ValueError, UnsupportedAlgorithm):
        return {}
    activity["progress"] = {"nonce": nonce, "seed": seed, "mode": mode}
    return {"progress_nonce": nonce, "progress_key": base64.b64encode(public).decode()}


def signed_basic(activity: dict, state: dict, at: int, sealed: dict) -> dict | None:
    """Bind an allowlisted projection to the exact final envelope, never to the untrimmed snapshot."""
    signing = activity.get("progress")
    if not isinstance(signing, dict) or not valid_nonce(signing.get("nonce")):
        return None
    mode, phase = signing.get("mode"), state.get("phase")
    if (mode not in _MODES or activity.get("protocol") != 2 or state.get("v") != 2
            or phase not in ("working", "done") or state.get("is_override") or state.get("pending_count")
            or any(k in state for k in ("request", "request_id", "request_kind", "answer", "command", "question",
                                        "expires_at", "smart_denied", "open_only", "answerable", "surface",
                                        "route_uncertain"))):
        return None

    revision, others = state.get("revision"), state.get("other_count", 0)
    start = state.get("started_at", 0)
    if (not 0 < at <= 4102444800 or type(revision) is not int or not 1 <= revision <= 2147483647
            or type(others) is not int or not 0 <= others <= 999
            or type(start) not in (int, float) or not 0 <= start < at + 1):
        return None
    plan = state.get("progress") if isinstance(state.get("progress"), dict) else {}
    completed, total = plan.get("done"), plan.get("total")
    if type(completed) is not int or type(total) is not int or not 0 <= completed <= total <= 9999:
        completed = total = 0
    if phase == "done":
        known = state.get("ok") is True and completed == total > 0
        kind = "donePlan" if mode == "full" and known else "done"
    else:
        kind = activity.get("progress_kind", "work")
        if not isinstance(kind, str) or kind not in _WORKING:
            kind = "work"
        if mode == "balanced":
            kind = _GENERAL.get(kind, kind)

    start = int(start)
    parts = ("pilot-basic-v1", signing["nonce"], phase, mode, kind, str(at), str(start), str(revision),
             str(completed), str(total), str(others), str(sealed["v"]), sealed["epk"], sealed["box"])
    try:
        signature = _private(signing["seed"]).sign("\n".join(parts).encode())
    except (KeyError, TypeError, ValueError, UnsupportedAlgorithm):
        return None
    return {"v": 1, "mode": mode, "kind": kind, "at": at, "start": start, "rev": revision,
            "completed": completed, "total": total, "others": others, "sig": base64.b64encode(signature).decode()}
