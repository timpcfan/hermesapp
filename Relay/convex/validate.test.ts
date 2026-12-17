import { describe, expect, test } from "vitest";
import { isEnvelope, validatePush } from "./validate";

const envelope = { v: 1, epk: btoa("e".repeat(32)), box: btoa("b".repeat(40)) };
const token = "ab".repeat(32);
const alert = {
  token, environment: "development", topic: "co.caffeinatedcode.hermes.dev", push_type: "alert", priority: 10,
  collapse_id: "req-1", expiration: 1_800_000_000,
  payload: {
    aps: { alert: { title: "Hermes needs your OK", body: "Open Hermes to see it." }, "mutable-content": 1,
           category: "APPROVAL", "interruption-level": "time-sensitive", "relevance-score": 1, sound: "default" },
    hermes: envelope,
  },
};

describe("validatePush", () => {
  test("accepts a sealed alert, a withdraw and a Live Activity update", () => {
    expect(validatePush(alert).ok).toBe(true);
    expect(validatePush({ token, environment: "production", topic: "co.caffeinatedcode.hermes", push_type: "background",
      priority: 5, payload: { aps: { "content-available": 1 }, hermes: envelope } }).ok).toBe(true);
    expect(validatePush({ token, environment: "production", topic: "co.caffeinatedcode.hermes.push-type.liveactivity",
      push_type: "liveactivity", priority: 10, payload: { aps: { timestamp: 1, event: "update",
        "content-state": { phase: "needsYou", sealed: envelope }, alert: { title: "Hermes needs your OK",
        body: "Open Hermes to answer." }, sound: "default" } } }).ok).toBe(true);
  });

  test("accepts the Memory ask and the Board's card notices", () => {
    const kinds: [string, string, string][] = [
      ["Hermes wants to remember something", "MEMORY", "active"],
      ["A card needs you", "CARD", "time-sensitive"],
      ["A card is ready for review", "BOARD", "active"],
      ["A card stopped", "BOARD", "active"],
      ["A card is done", "BOARD", "passive"],
    ];
    for (const [title, category, level] of kinds) {
      const push = structuredClone(alert) as any;
      push.payload.aps.alert.title = title;
      push.payload.aps.category = category;
      push.payload.aps["interruption-level"] = level;
      expect(validatePush(push).ok).toBe(true);
    }
    const task = structuredClone(alert) as any;
    task.payload.aps.alert.title = "A task is blocked";
    expect(validatePush(task).ok).toBe(false);
  });

  test("refuses readable content", () => {
    const leak = structuredClone(alert);
    leak.payload.aps.alert.title = "Run rm -rf ./build on Home Server?";
    expect(validatePush(leak)).toEqual({ ok: false, error: "aps.alert.title must be a kind-only title" });
    const subtitle = structuredClone(alert) as any;
    subtitle.payload.aps.alert.subtitle = "Disk cleanup";
    expect(validatePush(subtitle).ok).toBe(false);
    const plain = structuredClone(alert) as any;
    plain.payload.hermes = { v: 1, epk: "x", box: "y", text: "hello" };
    expect(validatePush(plain).ok).toBe(false);
    const extra = structuredClone(alert) as any;
    extra.payload.note = "secret";
    expect(validatePush(extra).ok).toBe(false);
    const live = { token, environment: "production", topic: "co.caffeinatedcode.hermes.push-type.liveactivity",
      push_type: "liveactivity", payload: { aps: { timestamp: 1, event: "update",
        "content-state": { phase: "working", step: "Running rm -rf", sealed: envelope } } } };
    expect(validatePush(live).ok).toBe(false);
  });

  test("refuses other apps, bad tokens, oversized payloads", () => {
    expect(validatePush({ ...alert, topic: "com.example.app" }).ok).toBe(false);
    expect(validatePush({ ...alert, topic: "co.caffeinatedcode.hermes.push-type.liveactivity" }).ok).toBe(false);
    expect(validatePush({ ...alert, token: "zz" }).ok).toBe(false);
    expect(validatePush({ ...alert, collapse_id: "x".repeat(65) }).ok).toBe(false);
    const big = structuredClone(alert) as any;
    big.payload.hermes.box = btoa("b".repeat(4000));
    expect(validatePush(big)).toMatchObject({ ok: false });
    expect(validatePush({ ...alert, push_type: "background", priority: 10 }).ok).toBe(false);
    expect(validatePush({ ...alert, environment: "staging" }).ok).toBe(false);
  });

  test("accepts a badge-only alert and nothing more", () => {
    const badge = { token, environment: "production", topic: "co.caffeinatedcode.hermes", push_type: "alert",
      priority: 5, collapse_id: "badge", expiration: 1_800_000_000, payload: { aps: { badge: 3 } } };
    expect(validatePush(badge).ok).toBe(true);
    expect(validatePush({ ...badge, payload: { aps: { badge: 0 } } }).ok).toBe(true);
    expect(validatePush({ ...badge, payload: { aps: { badge: 9999 } } }).ok).toBe(true);
    // Shown at once, carrying an alert or a sealed notice: only the count rides without an envelope.
    expect(validatePush({ ...badge, priority: 10 })).toEqual({ ok: false, error: "a badge-only alert uses priority 5" });
    expect(validatePush({ ...badge, priority: undefined }).ok).toBe(false);
    const withAlert = structuredClone(alert) as any;
    withAlert.payload.aps.badge = 3;
    expect(validatePush(withAlert).ok).toBe(false);
    withAlert.priority = 5;
    expect(validatePush(withAlert).ok).toBe(false);
    expect(validatePush({ ...badge, payload: { aps: { badge: 3, alert: { title: "Hermes replied",
      body: "Open Hermes to see it." } } } }).ok).toBe(false);
    expect(validatePush({ ...badge, payload: { aps: { badge: 3 }, hermes: envelope } }).ok).toBe(false);
    expect(validatePush({ ...badge, payload: { aps: { badge: 3, sound: "default" } } }).ok).toBe(false);
    expect(validatePush({ ...badge, payload: { aps: { badge: 3, "content-available": 1 } } }).ok).toBe(false);
    expect(validatePush({ ...badge, payload: { aps: { badge: 3 }, note: "secret" } }).ok).toBe(false);
    for (const bad of [-1, 2.5, "3", 10_000, null, Number.NaN, true]) {
      expect(validatePush({ ...badge, payload: { aps: { badge: bad } } })).toMatchObject({ ok: false });
    }
    // Background pushes and Live Activities never carry a badge.
    expect(validatePush({ ...badge, push_type: "background", payload: { aps: { badge: 3 } } }).ok).toBe(false);
    expect(validatePush({ ...badge, push_type: "background",
      payload: { aps: { "content-available": 1, badge: 3 }, hermes: envelope } }).ok).toBe(false);
    expect(validatePush({ token, environment: "production", topic: "co.caffeinatedcode.hermes.push-type.liveactivity",
      push_type: "liveactivity", priority: 5, payload: { aps: { timestamp: 1, event: "update", badge: 3,
        "content-state": { phase: "working", sealed: envelope } } } }).ok).toBe(false);
  });

  test("envelopes", () => {
    expect(isEnvelope(envelope)).toBe(true);
    expect(isEnvelope({ ...envelope, v: 2 })).toBe(false);
    expect(isEnvelope({ v: 1, epk: btoa("short"), box: envelope.box })).toBe(false);
  });
});

describe("Live Activity basic progress", () => {
  // The relay checks encoding only. This is a fake signature containing both '+' and '/'.
  const sig = btoa("\xfb\xff".repeat(32));
  const basic = { v: 1, mode: "balanced", kind: "work", at: 1_800_000_000, start: 0, rev: 1,
    completed: 0, total: 0, others: 0, sig };
  const working = { phase: "working", sealed: envelope, basic };
  const done = { phase: "done", sealed: envelope, basic: { ...basic, kind: "done" } };
  const end = { event: "end", "dismissal-date": basic.at + 240 };
  const live = (state: unknown, aps: Record<string, unknown> = {}) => ({
    token, environment: "production", topic: "co.caffeinatedcode.hermes.push-type.liveactivity",
    push_type: "liveactivity", payload: { aps: { timestamp: basic.at, event: "update",
      "content-state": state, "stale-date": basic.at + 900, "relevance-score": 50, ...aps } },
  });

  test("forwards both modes unchanged, including full-only actions", () => {
    const common = ["work", "search", "read", "write", "build", "test", "think"];
    const rich = ["inspectCode", "runTests", "fetchPage", "editFile", "planTasks", "buildApp"];
    for (const mode of ["balanced", "full"]) {
      for (const kind of [...common, ...rich]) {
        const push = live({ ...working, basic: { ...basic, mode, kind } });
        const checked = validatePush(push);
        expect(checked.ok, mode + " " + kind).toBe(mode === "full" || common.includes(kind));
        if (checked.ok) expect(checked.push.payload).toEqual(push.payload);
      }
      expect(validatePush(live({ ...done, basic: { ...done.basic, mode } }, end)).ok).toBe(true);
    }
  });

  test("accepts inclusive limits and reserves donePlan for a completed full plan", () => {
    const at = 4_102_444_800;
    const plan = { ...basic, mode: "full", kind: "donePlan", at, start: at, rev: 2_147_483_647,
      completed: 9999, total: 9999, others: 999 };
    const finish = (changes: Record<string, unknown>) =>
      validatePush(live({ ...done, basic: { ...plan, ...changes } }, { ...end, timestamp: at })).ok;
    expect(finish({})).toBe(true);
    expect(finish({ mode: "balanced" })).toBe(false);
    expect(finish({ completed: 9998 })).toBe(false);
    expect(finish({ completed: 0, total: 0 })).toBe(false);
    expect(validatePush(live({ ...working, basic: { ...basic, at: 1 } }, { timestamp: 1 })).ok).toBe(true);
  });

  test("requires the correct event and phase, without a request alert or sound", () => {
    for (const push of [
      live(working, end), live(done), live({ ...working, phase: "needsYou" }),
      live({ ...working, phase: ["working"] }), live({ ...working, phase: "done" }, end),
      live({ ...done, phase: "working" }), live({ ...working, basic: { ...basic, mode: "full", kind: "donePlan",
        completed: 1, total: 1 } }), live({ ...done, basic: { ...basic, mode: "full", kind: "runTests" } }, end),
      live(working, { alert: alert.payload.aps.alert }), live(working, { sound: "default" }),
      live(working, { timestamp: basic.at + 1 }), live(working, { timestamp: String(basic.at) }),
      live(working, { "stale-date": "text" }), live(working, { "relevance-score": ["text"] }),
      live(done, { ...end, "dismissal-date": { text: "hello" } }),
    ]) expect(validatePush(push).ok).toBe(false);
  });

  test("requires exactly the progress fields and a sealed envelope at the right level", () => {
    for (const key of Object.keys(basic)) {
      const missing: Record<string, unknown> = { ...basic };
      delete missing[key];
      expect(validatePush(live({ ...working, basic: missing })).ok, key).toBe(false);
    }
    for (const value of [null, false, "work", [basic], { ...basic, summary: "hello" },
      { ...basic, progress_nonce: "x" }, { ...basic, progress_key: "x" }]) {
      expect(validatePush(live({ ...working, basic: value })).ok).toBe(false);
    }
    for (const state of [{ phase: "working", basic }, { ...working, sealed: { ...envelope, box: "bad" } },
      { ...working, local: {} }, { ...working, token }, { ...working, request: {} }, { ...working, override: true }]) {
      expect(validatePush(live(state)).ok).toBe(false);
    }
    expect(validatePush(live(working, { basic })).ok).toBe(false);
    expect(validatePush({ ...alert, payload: { ...alert.payload, basic } }).ok).toBe(false);
  });

  test("rejects coercions, unknown enums and out-of-range numbers", () => {
    const invalid: Record<string, unknown[]> = {
      v: [0, 2], mode: ["strict", "FULL", "balanced "], kind: ["", "Work", "read\n", "run tests", "toString"],
      at: [0, -1, 4_102_444_801], start: [-1, -0, basic.at + 1], rev: [0, -1, 2_147_483_648],
      completed: [-1, 1], total: [-1, 10_000], others: [-1, 1000],
    };
    for (const [key, bad] of Object.entries(invalid)) {
      const valid = basic[key as keyof typeof basic];
      const wrongTypes = typeof valid === "number" ? [String(valid), 1.5, NaN, Infinity] : [1];
      for (const value of [...bad, ...wrongTypes, [valid], true, null, {}]) {
        const state = { ...working, basic: { ...basic, [key]: value } };
        const aps = key === "at" ? { timestamp: value } : {};
        expect(validatePush(live(state, aps)).ok, key + " " + String(value)).toBe(false);
      }
    }
  });

  test("only accepts canonical padded standard base64 for 64 signature bytes", () => {
    for (const value of [null, [sig], "", btoa("s".repeat(63)), btoa("s".repeat(65)), sig.slice(0, -2),
      sig.replace("+", "-"), sig.replace("/", "_"), sig + "\n", " " + sig.slice(1),
      "A".repeat(85) + "B=="]) {
      expect(validatePush(live({ ...working, basic: { ...basic, sig: value } })).ok).toBe(false);
    }
  });

  test("keeps sealed-only updates and ends, counting basic toward the 4096 byte limit", () => {
    const sealed = { ...envelope, box: btoa("b".repeat(2754)) };
    expect(validatePush(live({ phase: "working", sealed })).ok).toBe(true);
    expect(validatePush(live({ phase: "done", sealed }, end)).ok).toBe(true);
    const atLimit = live({ ...working, sealed, basic: { ...basic, rev: 99 } });
    const overLimit = live({ ...working, sealed, basic: { ...basic, rev: 100 } });
    expect(new TextEncoder().encode(JSON.stringify(atLimit.payload)).length).toBe(4096);
    expect(validatePush(atLimit).ok).toBe(true);
    expect(validatePush(overLimit)).toEqual({ ok: false, error: "payload is 4097 bytes; APNs takes 4096" });
  });
});
