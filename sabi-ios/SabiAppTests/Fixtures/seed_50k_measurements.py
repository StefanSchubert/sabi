#!/usr/bin/env python3
"""T090 / Scenario 13 — seed the 50,000-measurement design ceiling.

Seeds measurement rows for the shared E2E account (sabi@bluewhale.de)
through the legacy REST API only — the server persists them via JPA
(EclipseLink), this script never touches the database directly.

Usage:
    python3 seed_50k_measurements.py [--target 50000] [--workers 8]

Idempotent: counts the existing measurements of the perf tank and only
creates the missing rows. Re-running after a partial seed completes it.

The perf tank is identified by the description "Perf Ceiling" so the
cleanup script (and the T090 perf test) can find it again.
"""

import argparse
import json
import random
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

BASE = "http://localhost:8080/sabi"
EMAIL = "sabi@bluewhale.de"
PASSWORD = "clibanarius"
TANK_NAME = "Perf Ceiling"
DAYS_BACK = 180          # spread measurements over the last ~6 months
VALUE_RANGE = (1.0, 30.0)


def req(method, path, token=None, body=None, timeout=30):
    url = BASE + path
    data = json.dumps(body).encode() if body is not None else None
    r = urllib.request.Request(url, data=data, method=method)
    if token:
        r.add_header("Authorization", token)
    if body is not None:
        r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


def login():
    code, hdrs, _ = req("POST", "/api/auth/login",
                        body={"username": EMAIL, "password": PASSWORD})
    if code != 202:
        sys.exit(f"login failed: HTTP {code}")
    token = hdrs.get("Authorization") or hdrs.get("authorization")
    if not token:
        sys.exit("login succeeded but no Authorization header")
    # The login response header carries a trailing \r — strip it or every
    # subsequent request fails with 401.
    return token.strip()


def ensure_tank(token):
    code, _, data = req("GET", "/api/tank/list", token=token)
    tanks = json.loads(data) if code == 202 else []
    for t in tanks:
        if t.get("description") == TANK_NAME:
            return t["id"]
    # NOTE: the create endpoint is /create — a plain POST /api/tank does not
    # exist (the backend's error dispatch surfaces 4xx as 401 to clients).
    # Enum values use their @JsonValue strings (SizeUnit.LITER = "l", ...).
    code, _, data = req("POST", "/api/tank/create", token=token, body={
        "description": TANK_NAME,
        "size": 100,
        "sizeUnit": "l",
        "waterType": "seawater",
        "ecosystemType": "mixed_coral_fish",
    })
    if code not in (201, 202):
        sys.exit(f"tank create failed: HTTP {code}: {data[:300]!r}")
    return json.loads(data)["id"]


def measurement_count(token, tank_id):
    code, _, data = req("GET", f"/api/measurement/tank/{tank_id}",
                        token=token, timeout=120)
    if code != 202:
        sys.exit(f"measurement list failed: HTTP {code}")
    return len(json.loads(data))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", type=int, default=50_000)
    ap.add_argument("--workers", type=int, default=8)
    args = ap.parse_args()

    random.seed(0x5AB12026)  # deterministic payload for reproducible runs

    token = login()
    print("login: ok")

    tank_id = ensure_tank(token)
    print(f"perf tank id: {tank_id}")

    have = measurement_count(token, tank_id)
    print(f"existing measurements: {have}")
    if have >= args.target:
        print("already at the ceiling — nothing to do")
        return

    code, _, data = req("GET", "/api/units/list/en", token=token)
    units = json.loads(data) if code == 202 else []
    unit_ids = [u["id"] for u in units if u.get("id")]
    if not unit_ids:
        sys.exit("no units available — cannot seed measurements")
    print(f"units available: {len(unit_ids)}")

    missing = args.target - have
    print(f"seeding {missing} measurements with {args.workers} workers ...")

    failures = []   # indices whose insert failed (payloads are deterministic per index)
    done = 0
    start = time.monotonic()

    def payload(i):
        # measuredOn: ISO-8601 LocalDateTime within the last DAYS_BACK days.
        # Deterministic per index → a retry re-sends the identical payload.
        rng = random.Random(0x5AB12026 + i)
        day = rng.randint(0, DAYS_BACK)
        hour = rng.randint(0, 23)
        minute = rng.randint(0, 59)
        measured_on = f"2026-{11 - day // 30:02d}-{max(1, 28 - day % 28):02d}T{hour:02d}:{minute:02d}:00"
        return {
            "measuredOn": measured_on,
            "measuredValue": round(rng.uniform(*VALUE_RANGE), 2),
            "unitId": unit_ids[i % len(unit_ids)],
            "aquariumId": tank_id,
        }

    def post_one(i):
        code, _, data = req("POST", "/api/measurement", token=token, body=payload(i))
        return i, code

    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = [pool.submit(post_one, i) for i in range(missing)]
        for f in as_completed(futures):
            idx, code = f.result()
            done += 1
            if code not in (201, 202):
                failures.append(idx)
            if done % 1000 == 0 or done == missing:
                rate = done / max(1e-6, time.monotonic() - start)
                print(f"  {done}/{missing} ({rate:.0f}/s, {len(failures)} failures)")

    # retry passes for transient failures (deterministic payload → idempotent);
    # bounded so a persistently rejected payload fails loudly instead of looping
    attempts = 0
    while failures and attempts < 3:
        attempts += 1
        print(f"retrying {len(failures)} failed inserts ...")
        retry = failures
        failures = []
        with ThreadPoolExecutor(max_workers=args.workers) as pool:
            futures = [pool.submit(post_one, i) for i in retry]
            for f in as_completed(futures):
                idx, code = f.result()
                if code not in (201, 202):
                    failures.append(idx)

    have = measurement_count(token, tank_id)
    elapsed = time.monotonic() - start
    print(f"DONE: {have}/{args.target} measurements in {elapsed:.0f}s")
    if have < args.target:
        print(f"WARNING: {args.target - have} short — re-run the script "
              f"(it is idempotent)")
        sys.exit(1)


if __name__ == "__main__":
    main()
