"""Untrusted local clients can request pairing. Only the host-side helper can accept."""
import hashlib
import json
import re
import secrets
from time import time as now

if __package__:
    from . import signing, store
else:
    import signing
    import store

TTL = 600
FILE = "pending-pairings.json"


def pending(db):
    rows = db._load(db.dir / FILE) or {}
    return {k: v for k, v in rows.items() if 0 <= now() - v["at"] < TTL}


def identity(device, public):
    return hashlib.sha256((device + "|" + public).encode()).hexdigest()


def request(db, device, public, name):
    with db.locked():
        keys = db.keys()
        old = keys.get(device, {}).get("public_key")
        if old == public:
            return dict(ok=True, device_id=device, fingerprint=signing.fingerprint(public), devices=len(keys))
        rows = pending(db)
        token = next((k for k, v in rows.items() if v["device"] == device and v["public"] == public
                      and v["previous"] == old), None)
        if token is None and len(rows) >= 32:
            return dict(ok=False, error="Too many pending pairing requests")
        if token is None:
            token = secrets.token_hex(12) + identity(device, public)
            rows[token] = dict(device=device, public=public, name=name, previous=old, at=now())
        db._save(db.dir / FILE, rows)
        return dict(ok=False, reason="pairing_required", error="Confirm this device on the gateway host first")


def accept(db, token):
    with db.locked():
        rows = pending(db)
        item = rows.get(token)
        if not item:
            return False
        device, public = item["device"], item["public"]
        if identity(device, public) != token[24:] or not re.fullmatch(r"[A-Za-z0-9_.:-]{1,80}", device):
            return False
        signing.load_public_key(public)
        path = db.dir / "keys.json"
        data = json.loads(path.read_text()) if path.exists() else {"devices": {}}
        keys = data["devices"]
        if keys.get(device, {}).get("public_key") != item["previous"]:
            return False
        if device not in keys and len(keys) >= store.MAX_KEYS:
            return False
        keys[device] = dict(name=item["name"], public_key=public,
                            fingerprint=signing.fingerprint(public), registered_at=now())
        db._save(db.dir / FILE, {k: v for k, v in rows.items() if v["device"] != device})
        db._save(path, data)
        return True


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="Compare key fingerprint independently before trusting a device")
    parser.add_argument("--accept", metavar="REQUEST_ID")
    args = parser.parse_args()
    db = store.Store()
    if args.accept:
        if not accept(db, args.accept):
            parser.error("Expired, unknown, changed or full. No trust change.")
        print("Paired")
    else:
        for token, item in pending(db).items():
            print(json.dumps(dict(request_id=token, name=item["name"], device=item["device"],
                                  fingerprint=signing.fingerprint(item["public"]), rotation=bool(item["previous"]))))
