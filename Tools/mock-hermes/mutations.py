"""The session authority's own calls over the socket: `session.mutate`, `session.detach` and the fences
`session.resume` carries (docs/development.md).

Installed with `--session-authority` (Hermes 0.23.4's authority) and `--session-relay` (Hermes 1.0.0, where
every chat runs on it). There the old one-call methods are gone
(`session.branch`, `session.undo`, `session.close`, `session.workspace.move` answer -32601), and a change
to a stored chat is one `session.mutate` that names its operation and carries the chat's fences
(gateway/session_controls.py@v1.0.0:1007-1028, gateway/session_mutations.py:150-160):

- the fields are `session_id`, `request_id`, `expected_revision`, `operation` and `payload`, plus an
  optional `expected_generation` that the policy operations (`model`, `reasoning`, `workspace`,
  `editor_mcp`, `edit_policy`) must carry (the socket strips `profile` first), else `invalid_params`;
- a stale revision or generation is refused `revision_conflict` / `stale_generation` (4001) with the fresh
  `revision` and `execution_generation` in `error.data`, so a client retries once without a re-read;
- `model` (`payload {model, provider?, reasoning?, confirm?}`) switches the model (and level), with an
  expensive target (`opus` / `expensive`) held until the target-bound `confirm` token comes back;
  `reasoning` (`payload {effort}`, null for Auto) sets the level. Either answers `status: "deferred"`
  while a turn runs and takes over as the next one starts;
- a running turn refuses other operations with `session_busy`;
- the same `request_id` answers the first result again, so a retry is applied at most once.

`session.resume` adds `subscription_id`, `revision` and `stored_session_id` and leaves out `inflight` and
`turn_started_at` (session_controls.py:822-835): a re-attached running turn has no start time there.
`session.detach` takes exactly `session_id` and `subscription_id` (plus an optional `end_reason`) and
answers `{session_id, subscription_id, detached}` (session_controls.py:845-870).

`mock.mutate.conflict` with `{"count": n}` makes the next n mutations lose a race, to show the retry.
"""

import time
import uuid

B = G = C = P = None

FIELDS = {"session_id", "request_id", "expected_revision", "operation", "payload"}
# Operations that change how the next turn runs, so they must name the generation they saw.
POLICY = {"model", "reasoning", "workspace", "editor_mcp", "edit_policy"}
MODEL_OPERATIONS = {"model", "reasoning"}
RETIRED = ("session.branch", "session.undo", "session.close", "session.workspace.move")
STATE = {"revision": {}, "results": {}, "conflicts": 0, "subscriptions": {}, "guards": {}, "log": []}
MISSING = object()


def install(backend_globals, gateway_module, chats_module, projects_module):
    global B, G, C, P
    B, G, C, P = backend_globals, gateway_module, chats_module, projects_module
    methods = B["METHODS"]
    for name in RETIRED:
        methods.pop(name, None)
        B["AUTHORITY_UNKNOWN"].add(name)
    methods["session.mutate"] = session_mutate
    methods["session.detach"] = session_detach
    methods["mock.mutate.conflict"] = mock_conflict
    methods["mock.mutate.log"] = lambda params: {"calls": list(STATE["log"])}
    original_resume = methods["session.resume"]

    def resume(params):
        result = original_resume(params)
        sid = result.get("session_id") or ""
        stored = result.get("session_key") or result.get("resumed") or sid
        subscription = STATE["subscriptions"].get(sid) or f"sub_{uuid.uuid4().hex[:12]}"
        STATE["subscriptions"][sid] = subscription
        result.pop("inflight", None)
        result.pop("turn_started_at", None)
        runtime = B["RUNTIME"].get(sid) or {}
        result.update({"stored_session_id": stored, "subscription_id": subscription,
                       "revision": STATE["revision"].get(stored, 0),
                       "execution_generation": runtime.get("generation", 0)})
        return result

    methods["session.resume"] = resume


def refuse(reason, **data):
    return B["RPCError"](4001, reason, {"reason": reason, **data})


def resolve(session_id):
    """The runtime and stored id a `session_id` names: the authority takes either."""
    runtime = B["RUNTIME"].get(session_id)
    if runtime is not None and not runtime.get("dead"):
        return session_id, runtime, runtime["stored"]
    for sid, candidate in B["RUNTIME"].items():
        if candidate["stored"] == session_id and not candidate.get("dead"):
            return sid, candidate, session_id
    if session_id in G.SESSIONS or session_id in B["STORED"]:
        return None, None, session_id
    raise refuse("not_found")


def rows_of(stored):
    """The chat's stored rows, a gateway chat's or a Bot's."""
    if stored in G.MESSAGES:
        return G.MESSAGES[stored]
    session = B["STORED"].get(stored)
    return session["messages"] if session else []


def session_mutate(params):
    STATE["log"].append({key: params.get(key) for key in ("operation", "expected_revision", "expected_generation",
                                                          "request_id")})
    if set(params) - {"profile", "expected_generation"} != FIELDS or not isinstance(params.get("payload"), dict):
        raise refuse("invalid_params")
    if params["operation"] in POLICY and params.get("expected_generation") is None:
        raise refuse("invalid_params")
    sid, runtime, stored = resolve(params.get("session_id") or "")
    key = (stored, params["request_id"])
    if key in STATE["results"]:
        return STATE["results"][key]
    revision = STATE["revision"].get(stored, 0)
    generation = (runtime or {}).get("generation", 0)
    if STATE["conflicts"] > 0:
        STATE["conflicts"] -= 1
        STATE["revision"][stored] = revision = revision + 1
        raise refuse("revision_conflict", revision=revision, execution_generation=generation)
    if params["expected_revision"] != revision:
        raise refuse("revision_conflict", revision=revision, execution_generation=generation)
    if params.get("expected_generation") is not None and params["expected_generation"] != generation:
        raise refuse("stale_generation", revision=revision, execution_generation=generation)
    operation, payload = params["operation"], params["payload"]
    if runtime is not None and runtime.get("running") and operation not in MODEL_OPERATIONS:
        raise refuse("session_busy")
    changed = True
    if operation == "branch":
        result = branch(stored, payload)
    elif operation == "rewind":
        result = rewind(stored, payload)
        if runtime is not None:
            runtime["generation"] = generation + 1
    elif operation == "workspace":
        result = workspace(stored, payload, generation)
    elif operation == "model":
        result, changed = model_mutation(sid, runtime, stored, payload)
    elif operation == "reasoning":
        result, changed = reasoning_mutation(runtime, stored, payload)
    else:
        raise refuse("invalid_params", field="operation")
    if changed:
        revision += 1
        STATE["revision"][stored] = revision
    if operation in MODEL_OPERATIONS:
        result = {"session_id": params["session_id"], "revision": revision,
                  "execution_generation": (runtime or {}).get("generation", generation),
                  "operation": operation, **result}
    STATE["results"][key] = result
    return result


def needs_confirmation(model, provider):
    return any(word in f"{model} {provider}".lower() for word in ("opus", "expensive"))


def update_stored_model(stored, model, provider):
    if C.store_of(stored) == "backend":
        with B["LOCK"]:
            row = B["STORED"].get(stored)
            if row is None:
                return None
            row["model"] = model
            if provider:
                row["_provider"] = provider
    else:
        with G.LOCK:
            row = G.SESSIONS.get(stored)
            if row is None:
                return None
            row["model"] = model
            if provider:
                row["_provider"] = provider
    return C.session_model(stored)


def model_mutation(sid, runtime, stored, payload):
    """`operation: "model"` (`gateway/session_mutation_model.py`): switch the model and level, a
    selection guard holding an expensive target until its own `confirm` token comes back, and a
    running turn deferring the pick to the next turn."""
    if set(payload) - {"model", "provider", "reasoning", "confirm"}:
        raise refuse("invalid_params", field="payload")
    model, provider = payload.get("model"), payload.get("provider")
    reasoning, confirm = payload.get("reasoning", MISSING), payload.get("confirm")
    if not isinstance(model, str) or not model.strip():
        raise refuse("invalid_params", field="model")
    if provider is not None and not isinstance(provider, str):
        raise refuse("invalid_params", field="provider")
    if reasoning is not MISSING and reasoning is not None and not isinstance(reasoning, str):
        raise refuse("invalid_params", field="reasoning")
    if confirm is not None and not isinstance(confirm, str):
        raise refuse("invalid_params", field="confirm")
    model = model.strip()
    provider = (provider or "").strip() or None
    current = C.session_model(stored)
    provider = provider or current["provider"]
    target = (stored, model, provider, reasoning)
    if needs_confirmation(model, provider):
        token = confirm if isinstance(confirm, str) else None
        if not token or STATE["guards"].get(token) != target:
            issued = f"confirm-{uuid.uuid4().hex[:12]}"
            STATE["guards"][issued] = target
            message = f"{model} costs about 5x more per token than your current model."
            return ({"status": "confirmation_required", "confirm_required": True, "confirm": issued,
                     "confirm_message": message, "warning": message, "applied": False,
                     "model": model, "provider": provider}, False)
    if (current["model"] == model and current["provider"] == provider
            and (reasoning is MISSING or (runtime or {}).get("reasoning") == reasoning)):
        return ({"status": "noop", "model": current["model"], "provider": current["provider"]}, False)
    result = {"model": model, "provider": provider}
    if reasoning is not MISSING:
        result["reasoning"] = reasoning
    if runtime is not None and runtime.get("running"):
        runtime["pending_model"] = f"{model} --provider {provider}"
        if reasoning is not MISSING:
            runtime["pending_reasoning"] = reasoning
        return ({"status": "deferred", **result}, True)
    if runtime is not None:
        C.switch_model(sid, f"{model} --provider {provider}")
        if reasoning is not MISSING:
            runtime["reasoning"] = reasoning
        info = C.session_model(stored)
    else:
        info = update_stored_model(stored, model, provider) or result
    applied = {"model": info["model"], "provider": info["provider"]}
    if reasoning is not MISSING:
        applied["reasoning"] = reasoning
    return (applied, True)


def reasoning_mutation(runtime, stored, payload):
    """`operation: "reasoning"`: set the level (null for Auto), deferred while a turn runs."""
    if set(payload) - {"effort"} or "effort" not in payload:
        raise refuse("invalid_params", field="effort")
    effort = payload["effort"]
    if effort is not None and (not isinstance(effort, str) or not effort):
        raise refuse("invalid_params", field="effort")
    current = C.session_model(stored)
    if runtime is not None and runtime.get("running"):
        runtime["pending_reasoning"] = effort
        return ({"status": "deferred", "model": current["model"], "provider": current["provider"],
                 "effort": effort}, True)
    if runtime is not None:
        runtime["reasoning"] = effort
    return ({"model": current["model"], "provider": current["provider"], "effort": effort}, True)


def branch(stored, payload):
    through = payload.get("through_message_id")
    rows = [dict(row) for row in rows_of(stored) if row.get("display_kind") != "hidden"]
    if through is not None:
        if not any(row.get("id") == through for row in rows):
            raise refuse("invalid_params", field="through_message_id")
        rows = [row for row in rows if (row.get("id") or 0) <= through]
    if not rows:
        raise refuse("invalid_params", field="through_message_id", detail="nothing to branch")
    title = (G.SESSIONS.get(stored) or B["STORED"].get(stored) or {}).get("title") or "branch"
    child = f"{time.strftime('%Y%m%d_%H%M%S')}_{uuid.uuid4().hex[:6]}"
    now = time.time()
    with G.LOCK:
        G.session_row(child, payload.get("title") or f"{title} #2", "hermes_app", now, now, "")
    for row in rows:
        G.add_message(child, row["role"], row.get("content") or "")
    return {"branched_session_id": child, "copied_messages": len(rows)}


def rewind(stored, payload):
    target = payload.get("target_message_id")
    with G.LOCK:
        rows = rows_of(stored)
        index = next((i for i, row in enumerate(rows) if row.get("id") == target and row["role"] == "user"), None)
        if index is None:
            raise refuse("invalid_params", field="target_message_id",
                         detail="target user message is no longer in session history")
        taken = rows[index]
        count = len(rows) - index
        del rows[index:]
        session = G.SESSIONS.get(stored)
        if session:
            session["message_count"] = len(rows)
    return {"rewound_count": count, "target_message": {"id": taken["id"], "role": "user",
                                                        "content": taken.get("content")},
            "new_head_id": rows[-1]["id"] if rows and "id" in rows[-1] else None, "replacement_message_id": None}


def workspace(stored, payload, generation):
    try:
        moved = P.session_workspace_move({"session_key": stored, "cwd": payload.get("cwd") or ""})
    except B["RPCError"] as error:
        raise refuse("invalid_params", field="cwd", detail=str(error)) from None
    return {"cwd": moved["cwd"], "branch": moved.get("branch") or None,
            "git_repo_root": moved.get("git_repo_root") or None, "execution_generation": generation}


def session_detach(params):
    if set(params) - {"profile", "end_reason"} != {"session_id", "subscription_id"}:
        raise refuse("invalid_params")
    sid, subscription = params["session_id"], params["subscription_id"]
    if not isinstance(sid, str) or not sid or not isinstance(subscription, str) or not subscription:
        raise refuse("invalid_params")
    detached = STATE["subscriptions"].get(sid) == subscription
    if detached:
        STATE["subscriptions"].pop(sid, None)
    return {"session_id": sid, "subscription_id": subscription, "detached": detached}


def mock_conflict(params):
    STATE["conflicts"] = int(params.get("count", 1))
    return {"ok": True, "conflicts": STATE["conflicts"]}
