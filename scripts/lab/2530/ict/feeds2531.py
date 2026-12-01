#!/usr/bin/env python3
"""Loopback static-feed origin for the #2531 lab serve (runs ON THE STUDIO, stdlib only).

usage: feeds2531.py FEED_DIR PORT

Serves GET /v1/<name> from FEED_DIR only: a throwaway-key lab release, never production
feeds (a lab serve trusts only the lab key through MACPROVIDER_LAB_STATIC_FEED_*, so a
production feed would not verify, and nothing here reaches the production origin).
`catalog-artifacts(.sig)` maps to `autotune-artifacts(.json.sig)` as the coordinator does.
`native-mtp-revocations.<key_id>.json(.sig)` is served from FEED_DIR/revocations/<generation>.json
(native_mtp_revocation_slots.py output): the newest slot whose issued time is not in the future.
Binds 127.0.0.1 only. Every request prints one `FEED <name> <origin> <bytes>` line.
"""
import datetime
import http.server
import json
import os
import re
import sys

feeds, port = sys.argv[1], int(sys.argv[2])
REVOCATIONS = os.path.join(feeds, "revocations")


def slot_time(path):
    try:
        doc = json.load(open(path))
    except (OSError, ValueError):
        return None
    for key in ("issued_at", "not_before", "valid_from", "generated_at"):
        value = doc.get(key)
        if isinstance(value, str):
            try:
                return datetime.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
            except ValueError:
                pass
    return None


def revocation_slot(sig):
    now = datetime.datetime.now(datetime.timezone.utc)
    best = None
    for name in os.listdir(REVOCATIONS) if os.path.isdir(REVOCATIONS) else []:
        if not re.fullmatch(r"[0-9]+\.json", name):
            continue
        t = slot_time(os.path.join(REVOCATIONS, name))
        if t is not None and t <= now and (best is None or t > best[0]):
            best = (t, name)
    if best is None:
        return None
    return os.path.join(REVOCATIONS, best[1] + (".sig" if sig else ""))


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.split("?", 1)[0]
        if not name.startswith("/v1/") or "/" in name[4:] or name[4:] in ("", ".", ".."):
            return self.send_error(404)
        name = name[4:]
        path = None
        if name.startswith("native-mtp-revocations.") and (name.endswith(".json") or name.endswith(".json.sig")):
            path = revocation_slot(name.endswith(".sig"))
        else:
            name = {"catalog-artifacts": "autotune-artifacts", "catalog-artifacts.sig": "autotune-artifacts.sig"}.get(name, name)
            candidates = [name, name + ".json"]
            if name.endswith(".sig"):
                candidates.append(name[:-4] + ".json.sig")
            path = next((os.path.join(feeds, c) for c in candidates if os.path.isfile(os.path.join(feeds, c))), None)
        if path is None or not os.path.isfile(path):
            print(f"FEED {name} missing 0", flush=True)
            return self.send_error(404)
        body = open(path, "rb").read()
        print(f"FEED {name} lab {len(body)}", flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
