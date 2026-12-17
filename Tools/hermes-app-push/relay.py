"""Talking to the push relay.

The relay holds the APNs key and forwards to Apple. It sees routing, the sealed envelope and
optional signed progress without user text. This gateway authenticates with a per-installation secret the
relay issues on first contact (``POST /v1/installations``), then sends each push with
``POST /v1/push``. Sending happens on one background thread: hooks only enqueue, so a slow or
unreachable relay never delays an approval prompt or a turn.

Push request (JSON)::

    {"token": <APNs device or activity token, hex>, "environment": "development" | "production",
     "topic": <bundle id, + ".push-type.liveactivity" for Live Activities>,
     "push_type": "alert" | "background" | "liveactivity", "priority": 10 | 5,
     "collapse_id": <≤ 64 bytes, optional>, "expiration": <unix seconds, optional>,
     "payload": {"aps": {...}, "hermes": <envelope>}}

Response: ``{"status": <APNs HTTP status>, "reason": <APNs reason, optional>, "apns_id": ...}``.
"""
from __future__ import annotations

import logging
import queue
import threading
import time
from dataclasses import dataclass, field
from typing import Callable

logger = logging.getLogger("hermes_app_push")

DEFAULT_RELAY = "https://push.hermesapp.dev"
CLIENT = "hermes-app-push/1.0"
MAX_ATTEMPTS = 3
# APNs reasons that mean the token will never work again: forget the device.
DEAD_TOKEN_REASONS = {"BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic", "ExpiredToken"}


@dataclass
class Delivery:
    device_id: str
    request: dict
    attempts: int = 0
    on_done: Callable[[dict], None] | None = field(default=None, repr=False)


class RelayError(Exception):
    def __init__(self, message: str, retryable: bool = True):
        super().__init__(message)
        self.retryable = retryable


def _status(result: dict) -> int:
    try:
        return int(result.get("status") or 0)
    except (TypeError, ValueError):
        return 0


def _dead_token(result: dict) -> bool:
    return _status(result) == 410 or result.get("reason") in DEAD_TOKEN_REASONS


def _transient(status: int) -> bool:
    return status == 0 or status == 429 or status >= 500


def _legacy_activity(request: dict, response) -> dict | None:
    """Only this exact pre-APNs validation failure permits a sealed-only retry."""
    if response.status_code != 400 or request.get("push_type") != "liveactivity":
        return None
    aps = request["payload"]["aps"]
    content = aps["content-state"]
    if "basic" not in content or "alert" in aps or content.get("phase") not in ("working", "done"):
        return None
    try:
        if response.json() != {"error": "content-state must be {phase, sealed}"}:
            return None
    except ValueError:
        return None
    legacy = {"phase": content["phase"], "sealed": content["sealed"]}
    return {**request, "payload": {"aps": {**aps, "content-state": legacy}}}


class Relay:
    def __init__(self, store, url_provider: Callable[[], str], gateway_name: Callable[[], str]):
        self.store = store
        self._url = url_provider
        self._name = gateway_name
        self._queue: "queue.Queue[Delivery]" = queue.Queue(maxsize=500)
        self._thread: threading.Thread | None = None
        self._lock = threading.Lock()
        self.last_error: str | None = None
        self.last_ok_at: float | None = None

    # -- installation -------------------------------------------------------------------------------

    @property
    def url(self) -> str:
        return (self._url() or DEFAULT_RELAY).rstrip("/")

    def installation_id(self) -> str | None:
        return self.store.read().get("installation", {}).get("id")

    def ensure_installation(self, client=None) -> str:
        """The relay's id for this gateway, registering once (the secret is stored owner-only)."""
        state = self.store.read().get("installation", {})
        if state.get("id") and self.store.relay_secret() and state.get("relay_url") == self.url:
            return state["id"]
        import httpx
        owns = client is None
        client = client or httpx.Client(timeout=10.0)
        try:
            response = client.post(f"{self.url}/v1/installations", json={"client": CLIENT, "name": self._name()[:64]})
        finally:
            if owns:
                client.close()
        if response.status_code >= 300:
            raise RelayError(f"relay refused registration: HTTP {response.status_code}")
        body = response.json()
        installation_id, secret = str(body.get("installation_id") or ""), str(body.get("secret") or "")
        if not installation_id or not secret:
            raise RelayError("relay registration answer is missing the installation id or secret")
        self.store.save_relay_credentials(installation_id, secret, self.url)
        return installation_id

    # -- sending ------------------------------------------------------------------------------------

    def post(self, request: dict, client=None) -> dict:
        """Send one push now (blocking). Re-registers once if the relay no longer knows us.

        The relay answers HTTP 200 with APNs's own status in the body. A dead token is returned so
        the caller forgets the device; any other non-200 APNs status raises instead of looking like
        success.
        """
        import httpx
        owns = client is None
        client = client or httpx.Client(timeout=10.0)
        try:
            # A 401 and an old schema rejection both precede forwarding to APNs.
            for attempt in range(3):
                installation = self.ensure_installation(client)
                secret = self.store.relay_secret() or ""
                response = client.post(f"{self.url}/v1/push", json=request,
                                       headers={"Authorization": f"Bearer {secret}",
                                                "X-Hermes-Installation": installation, "User-Agent": CLIENT})
                if response.status_code == 401 and attempt == 0:
                    self.store.forget_relay_credentials()
                    continue
                if response.status_code == 401:
                    raise RelayError("relay refused this installation", retryable=False)
                legacy = _legacy_activity(request, response)
                if legacy is not None:
                    request = legacy
                    continue
                if response.status_code == 429:
                    raise RelayError("relay rate limit")
                if response.status_code >= 500:
                    raise RelayError(f"relay HTTP {response.status_code}")
                if response.status_code >= 300:
                    raise RelayError(f"relay refused the push: HTTP {response.status_code}", retryable=False)
                try:
                    body = response.json()
                except ValueError:
                    raise RelayError("relay answered with invalid JSON", retryable=False)
                if not isinstance(body, dict):
                    raise RelayError("relay answered with a malformed body", retryable=False)
                body.setdefault("status", response.status_code)
                status = _status(body)
                if status == 200 or _dead_token(body):
                    return body
                reason = str(body.get("reason") or "")
                detail = f"APNs HTTP {status}" + (f" {reason}" if reason else "")
                raise RelayError(detail, retryable=_transient(status))
            raise RelayError("relay refused this installation", retryable=False)
        finally:
            if owns:
                client.close()

    def send(self, request: dict, client=None, delivery: Delivery | None = None) -> dict:
        """Send one push with bounded retries for transient failures. Raises when it gives up."""
        attempts = delivery.attempts if delivery is not None else 0
        # A timeout or proxy error can follow successful delivery. Only post() may repeat a
        # Live Activity update, when forwarding definitely didn't happen.
        limit = 1 if request.get("push_type") == "liveactivity" else MAX_ATTEMPTS
        while True:
            try:
                result = self.post(request, client)
            except Exception as exc:
                attempts += 1
                if delivery is not None:
                    delivery.attempts = attempts
                self.last_error = str(exc)
                if not getattr(exc, "retryable", True) or attempts >= limit:
                    raise
                time.sleep(min(2 ** attempts, 8))
                continue
            status = _status(result)
            if status == 200:
                self.last_ok_at, self.last_error = time.time(), None
                return result
            reason = str(result.get("reason") or "")
            detail = f"APNs HTTP {status}" + (f" {reason}" if reason else "")
            if _dead_token(result):
                self.last_error = detail
                return result
            attempts += 1
            if delivery is not None:
                delivery.attempts = attempts
            self.last_error = detail
            if not _transient(status) or attempts >= limit:
                raise RelayError(detail, retryable=_transient(status))
            time.sleep(min(2 ** attempts, 8))

    def enqueue(self, delivery: Delivery) -> None:
        try:
            self._queue.put_nowait(delivery)
        except queue.Full:
            logger.warning("app push: queue full, dropping a notification")
            return
        self._start()

    def _start(self) -> None:
        with self._lock:
            if self._thread is None or not self._thread.is_alive():
                self._thread = threading.Thread(target=self._run, name="hermes-app-push", daemon=True)
                self._thread.start()

    def _run(self) -> None:
        import httpx
        with httpx.Client(timeout=10.0) as client:
            while True:
                try:
                    delivery = self._queue.get(timeout=60)
                except queue.Empty:
                    return  # idle: the next enqueue starts a fresh worker
                try:
                    self._deliver(delivery, client)
                finally:
                    self._queue.task_done()

    def _deliver(self, delivery: Delivery, client) -> None:
        try:
            result = self.send(delivery.request, client, delivery=delivery)
        except Exception as exc:  # network, relay down, APNs transient or refused
            logger.warning("app push: gave up on a notification: %s", exc)
            return
        if delivery.on_done is not None:
            try:
                delivery.on_done(result)
            except Exception:
                logger.debug("app push: delivery callback failed", exc_info=True)

    def drain(self, timeout: float = 5.0) -> bool:
        """Wait for queued pushes (tests; short-lived processes such as cron workers). True when empty."""
        deadline = time.time() + timeout
        while self._queue.unfinished_tasks and time.time() < deadline:
            time.sleep(0.05)
        return not self._queue.unfinished_tasks
