"""Multi-task Live Activity state selection, sanitization and v1/v2 compatibility.

Shared by ``core.py`` (real Hermes hooks across profiles/processes via ``Store``) and unit tests.
Pure stdlib only: no network, no Hermes import required at module load time.
"""
from __future__ import annotations

import re
import time
from typing import Any

from . import notices

PROTOCOL_V1 = 1
PROTOCOL_V2 = 2
MAX_OTHER_SUMMARIES = 2
MAX_LIVE_TASKS = 20
LIVE_TASK_TTL = 2 * 3600  # 2 hours without an update -> pruned as stale

# Sanitized tool action labels: (current step, compact Island short_action).
# Never include raw shell arguments, file paths, tokens or tool output.
_TOOL_LABELS: dict[str, tuple[str, str]] = {
    "terminal": ("Running a command", "Running"),
    "read_terminal": ("Checking a command", "Running"),
    "close_terminal": ("Stopping a command", "Running"),
    "process_manage": ("Managing a process", "Running"),
    "execute_code": ("Running code", "Running"),
    "web_search": ("Searching the web", "Searching"),
    "x_search": ("Searching X", "Searching"),
    "web_extract": ("Reading a page", "Reading"),
    "browser_navigate": ("Browsing", "Browsing"),
    "read_file": ("Reading files", "Reading"),
    "write_file": ("Editing files", "Editing"),
    "patch": ("Editing files", "Editing"),
    "search_files": ("Searching files", "Searching"),
    "session_search": ("Searching past chats", "Searching"),
    "delegate_task": ("Handing off work", "Delegating"),
    "clarify": ("Asking you", "Asking"),
    "todo": ("Planning", "Planning"),
    "todo_list": ("Planning", "Planning"),
    "update_plan": ("Planning", "Planning"),
    "memory": ("Remembering", "Memory"),
    "skill_view": ("Loading a skill", "Loading"),
    "skills_list": ("Loading skills", "Loading"),
    "skill_manage": ("Updating a skill", "Editing"),
    "image_generate": ("Making an image", "Imaging"),
    "video_generate": ("Making a video", "Video"),
    "vision_analyze": ("Looking at an image", "Viewing"),
    "video_analyze": ("Looking at a video", "Viewing"),
    "browser_vision": ("Looking at a page", "Viewing"),
    "text_to_speech": ("Generating speech", "Audio"),
    "cronjob_manage": ("Scheduling a task", "Scheduling"),
    "computer_use": ("Using the computer", "Working"),
    "send_message": ("Sending a message", "Messaging"),
    "message_agent": ("Messaging a Bot", "Messaging"),
}

_SECRET_PATTERNS = (
    (re.compile(r"(?i)\b(bearer\s+|token=|api[_-]?key=|password=|secret=)\S+"), r"\1[redacted]"),
    (re.compile(r"\b(sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{10,}|xox[baprs]-[A-Za-z0-9-]{8,}|AKIA[0-9A-Z]{12,})\b"),
     "[redacted]"),
    (re.compile(r"https?://[^\s/@]+:[^\s/@]+@[^\s]+"), "[redacted]"),
    (re.compile(r"(?:^|(?<=\s))(?:~?/(?:[^\s/]+/)+[^\s]*|[A-Za-z]:\\(?:[^\s\\]+\\)+[^\s]*)"), "[path]"),
)

_SAFE_TOOL_CHARS = re.compile(r"[^A-Za-z0-9 ]+")


def normalize_profile(profile: Any) -> str:
    """Normalizes a profile name: '' for default/home/empty, else stripped profile name (<= 48 chars)."""
    text = str(profile or "").strip()
    if not text or text.lower() == "default":
        return ""
    return text[:48]


def task_key(profile: Any, session_id: Any) -> str:
    """Collision-free key combining profile and session id (length-prefixed profile)."""
    prof = normalize_profile(profile)
    sess = str(session_id or "").strip()[:120]
    return f"{len(prof)}:{prof}:{sess}"


def request_key(tkey: str, request_id: Any) -> str:
    """Collision-free key scoping a waiting request to its (profile, session) task."""
    rid = str(request_id or "").strip()[:120]
    return f"{tkey}::{rid}"


def sanitize_summary(text: Any, limit: int = 64) -> str:
    """Short, single-line summary with secrets, tokens and file paths scrubbed."""
    raw = str(text or "").strip()
    if not raw:
        return ""
    redacted = notices.redact(raw)
    # If Hermes's redactor isn't available in a standalone environment, notices.redact returns "".
    # Still apply our local scrubber only to already-safe strings? Fail closed for arbitrary tool
    # output; callers pass safe templates or redacted text. If notices.redact returned "", fail closed.
    cleaned = redacted
    if not cleaned:
        return ""
    for pattern, replacement in _SECRET_PATTERNS:
        cleaned = pattern.sub(replacement, cleaned)
    return notices.clip(cleaned, limit)


def tool_step(tool_name: str) -> tuple[str, str]:
    """Returns (sanitized step, compact short_action) for a tool name. Never reads args."""
    name = str(tool_name or "").strip().lower()
    if name in _TOOL_LABELS:
        return _TOOL_LABELS[name]
    if name.startswith("browser_"):
        return ("Browsing", "Browsing")
    if name.startswith("mcp_"):
        pretty = _SAFE_TOOL_CHARS.sub(" ", name[4:].replace("_", " ")).strip()
        pretty = re.sub(r"\s+", " ", pretty)[:36]
        return (f"Using {pretty}" if pretty else "Working", "Working")
    pretty = _SAFE_TOOL_CHARS.sub(" ", name.replace("_", " ")).strip()
    pretty = re.sub(r"\s+", " ", pretty)[:36]
    return (f"Using {pretty}" if pretty else "Working", "Working")


def plan_progress(tool_name: str, args: dict) -> dict[str, int] | None:
    """Real checklist progress from ``todo`` / ``todo_list`` / ``update_plan``; None when no plan."""
    if tool_name not in ("todo", "todo_list", "update_plan"):
        return None
    items = args.get("todos") or args.get("items") or args.get("plan") or []
    if not isinstance(items, list) or not items:
        return None
    done = sum(1 for item in items if isinstance(item, dict)
               and str(item.get("status", "")).lower() in ("completed", "done"))
    return {"done": done, "total": len(items)}


def clean_dict(data: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in data.items() if v is not None}


def build_v1_state(state: dict[str, Any], gateway_name: str) -> dict[str, Any]:
    """Projects a state dict down to strict v1 fields for legacy clients."""
    allowed = ("phase", "step", "started_at", "title", "progress", "command", "question",
               "request_id", "expires_at", "result", "ok", "ended_at", "answer")
    out = {k: state[k] for k in allowed if k in state and state[k] is not None}
    out["phase"] = out.get("phase") or "working"
    out["gateway"] = gateway_name
    return out


def _pick_fallback_focus(tasks: dict[str, dict]) -> str | None:
    if not tasks:
        return None
    return min(tasks.items(), key=lambda item: (float(item[1].get("started_at") or 0), item[0]))[0]


def _build_others(tasks: dict[str, dict], excluding_key: str, waiting_keys: set[str]) -> tuple[int, list[dict]]:
    remaining = [(k, t) for k, t in tasks.items() if k != excluding_key]
    remaining.sort(key=lambda item: (0 if item[0] in waiting_keys else 1,
                                     float(item[1].get("started_at") or 0), item[0]))
    summaries = []
    for key, task in remaining[:MAX_OTHER_SUMMARIES]:
        entry: dict[str, Any] = {
            "session_id": str(task.get("session_id") or "")[:120],
            "title": notices.clip(str(task.get("title") or "Chat"), 32) or "Chat",
            "short_action": notices.clip(str(task.get("short_action") or "Working"), 16) or "Working",
        }
        prof = normalize_profile(task.get("profile"))
        if prof:
            entry["profile"] = prof
        if task.get("bot"):
            entry["bot"] = notices.clip(str(task["bot"]), 32)
        if key in waiting_keys:
            entry["needs_you"] = True
        summaries.append(entry)
    return len(remaining), summaries


def build_device_snapshot(
    *,
    activity: dict[str, Any],
    tasks: dict[str, dict],
    requests: dict[str, dict],
    gateway_name: str,
    now: float | None = None,
    terminal: dict[str, Any] | None = None,
) -> tuple[dict[str, Any] | None, str, tuple[str, str] | None]:
    """Computes the v2 sealed Live Activity state for one device.

    Returns ``(state_or_none, event, updated_focus_tuple_or_none)`` where:
    - ``event`` is ``"update"`` or ``"end"``.
    - ``updated_focus_tuple`` is ``(focus_profile, focus_session)`` if focus had to fall back
      because the previously focused task ended while another task kept running.
    """
    now = time.time() if now is None else now
    focus_profile = normalize_profile(activity.get("focus_profile"))
    focus_session = str(activity.get("focus_session") or activity.get("session") or "")
    focus_key = task_key(focus_profile, focus_session) if focus_session else None
    updated_focus: tuple[str, str] | None = None

    # Active unexpired requests, FIFO by opened_at then request_id.
    active_requests = [
        req for req in requests.values()
        if isinstance(req, dict)
        and req.get("request_id")
        and (not req.get("expires_at") or float(req["expires_at"]) > now)
    ]
    active_requests.sort(key=lambda r: (float(r.get("opened_at") or 0), str(r.get("request_id") or "")))
    waiting_keys = {str(r.get("task_key") or "") for r in active_requests}

    # Resolve focus without drifting while the focused task is still running.
    effective_focus_key: str | None = None
    if focus_key and focus_key in tasks:
        effective_focus_key = focus_key
    elif tasks:
        effective_focus_key = _pick_fallback_focus(tasks)
        if effective_focus_key:
            fb = tasks[effective_focus_key]
            updated_focus = (normalize_profile(fb.get("profile")), str(fb.get("session_id") or ""))

    effective_focus_task = tasks.get(effective_focus_key) if effective_focus_key else None
    eff_focus_session = str(effective_focus_task.get("session_id") or "") if effective_focus_task else None
    eff_focus_profile = normalize_profile(effective_focus_task.get("profile")) if effective_focus_task else ""

    revision = int(activity.get("revision") or 0) + 1

    # 1. Urgent request priority override (without overwriting focus).
    if active_requests:
        urgent = active_requests[0]
        u_key = str(urgent.get("task_key") or "")
        u_task = tasks.get(u_key) or {}
        u_session = str(urgent.get("session_id") or u_task.get("session_id") or "")
        u_profile = normalize_profile(urgent.get("profile") or u_task.get("profile"))
        other_count, others = _build_others(tasks, u_key, waiting_keys)
        is_override = bool(effective_focus_key and effective_focus_key != u_key)
        open_only = bool(urgent.get("open_only"))
        kind = str(urgent.get("kind") or "approval")
        state = clean_dict({
            "v": PROTOCOL_V2,
            "phase": "needsYou",
            "session_id": u_session or None,
            "profile": u_profile or None,
            "bot": urgent.get("bot") or u_task.get("bot") or None,
            "title": notices.clip(str(urgent.get("title") or u_task.get("title") or ""), 80) or None,
            "step": u_task.get("step"),
            "started_at": u_task.get("started_at") or urgent.get("opened_at"),
            "progress": u_task.get("progress"),
            "command": urgent.get("command"),
            "question": urgent.get("question"),
            "request_id": None if open_only else str(urgent["request_id"]),
            "request_kind": kind,
            "expires_at": urgent.get("expires_at"),
            "open_only": True if open_only else None,
            "smart_denied": True if urgent.get("smart_denied") else None,
            "surface": urgent.get("surface") or None,
            "answerable": urgent.get("answerable"),
            "answer": urgent.get("answer"),
            "route_uncertain": False if u_session else True,
            "focus_session_id": eff_focus_session or u_session or None,
            "focus_profile": (eff_focus_profile or None) if effective_focus_task else (u_profile or None),
            "is_override": is_override,
            "short_action": "Confirm" if kind == "approval" else "Reply",
            "last_step": u_task.get("last_step"),
            "last_step_at": u_task.get("last_step_at"),
            "other_count": other_count,
            "others": others or None,
            "pending_count": len(active_requests),
            "gateway": gateway_name,
            "revision": revision,
            "updated_at": round(now, 3),
        })
        return state, "update", updated_focus

    # 2. Focused (or fallback) running task.
    if effective_focus_task and effective_focus_key:
        other_count, others = _build_others(tasks, effective_focus_key, set())
        state = clean_dict({
            "v": PROTOCOL_V2,
            "phase": "working",
            "session_id": eff_focus_session or None,
            "profile": eff_focus_profile or None,
            "bot": effective_focus_task.get("bot") or None,
            "title": notices.clip(str(effective_focus_task.get("title") or ""), 80) or None,
            "step": notices.clip(str(effective_focus_task.get("step") or "Working"), 80),
            "short_action": notices.clip(str(effective_focus_task.get("short_action") or "Working"), 16),
            "started_at": effective_focus_task.get("started_at"),
            "progress": effective_focus_task.get("progress"),
            "last_step": effective_focus_task.get("last_step"),
            "last_step_at": effective_focus_task.get("last_step_at"),
            "focus_session_id": eff_focus_session or None,
            "focus_profile": eff_focus_profile or None,
            "is_override": False,
            "other_count": other_count,
            "others": others or None,
            "pending_count": 0,
            "gateway": gateway_name,
            "revision": revision,
            "updated_at": round(now, 3),
        })
        return state, "update", updated_focus

    # 3. Last active task ended -> emit terminal done/failed state.
    if terminal:
        t_prof = normalize_profile(terminal.get("profile"))
        t_sess = str(terminal.get("session_id") or "")
        state = clean_dict({
            "v": PROTOCOL_V2,
            "phase": "done",
            "session_id": t_sess or None,
            "profile": t_prof or None,
            "bot": terminal.get("bot") or None,
            "title": notices.clip(str(terminal.get("title") or ""), 80) or None,
            "started_at": terminal.get("started_at"),
            "ended_at": terminal.get("ended_at") or round(now, 3),
            "ok": bool(terminal.get("ok")),
            "result": terminal.get("result"),
            "progress": terminal.get("progress"),
            "last_step": terminal.get("last_step"),
            "last_step_at": terminal.get("last_step_at"),
            "focus_session_id": t_sess or None,
            "focus_profile": t_prof or None,
            "is_override": False,
            "other_count": 0,
            "pending_count": 0,
            "gateway": gateway_name,
            "revision": revision,
            "updated_at": round(now, 3),
        })
        return state, "end", None

    return None, "update", None
