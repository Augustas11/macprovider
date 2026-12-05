#!/usr/bin/env bash
# check_nginx_stats_test.sh — SPEC-017 v0.1.8 Step 4.B nginx
# config + behavior smoke.
#
# Validates the new `nginx-stats.malibu.tech.conf` and the
# amended `nginx-coordinator.malibu.tech.conf` against a stock
# nginx via docker. Covers:
#
#   1. `nginx -t` PASS on the composed config (stats-shared snippet
#      + security-headers snippet + both vhosts in one server).
#   2. AC-8: 60 anonymous `/v1/stats/overview` requests succeed;
#      the 61st returns 429 with the §5.9 JSON envelope +
#      Retry-After header.
#   3. AC-3 (nginx-tier): a `Bearer garbage` request reaches the
#      upstream (proxy_cache_bypass on $http_authorization
#      ensures cache is bypassed; nginx forwards to coordinator).
#   4. Keyed-bypass companion: 100 valid-keyed
#      `/v1/stats/leaderboard` requests from one IP do NOT trip
#      the public limiter; Authorization-bearing traffic is still
#      capped per IP by the `stats_keyed` zone (600/min), and
#      `Bearer junk` on an Auth: None endpoint stays in the public
#      per-IP bucket.
#   5. Per-endpoint isolation: 50 `/overview` + 50 `/leaderboard`
#      from one IP all succeed; per-endpoint zones honored.
#   6. proxy_no_cache write-suppression: after a keyed request,
#      the anonymous follow-up sees no leaked partner-projection
#      content.
#   7. AC-15 nginx access-log redaction: keyed request leaves no
#      raw token / 43-char body / token_hash literal in the
#      access log.
#
# Behavior tests use `docker run -d` (no testcontainers-go) +
# Python's stdlib http.server as the upstream coordinator mock.
# Skips cleanly when docker is unavailable; CI runs this test in
# the `coordinator-nginx-integration` job.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DIST_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if ! command -v docker >/dev/null 2>&1; then
  echo "SKIP: docker not available locally; CI runs this test"
  exit 0
fi
if ! docker info >/dev/null 2>&1; then
  echo "SKIP: docker daemon not reachable; CI runs this test"
  exit 0
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 not available (needed for upstream mock); CI runs this test"
  exit 0
fi
if ! command -v curl >/dev/null 2>&1; then
  echo "SKIP: curl not available; CI runs this test"
  exit 0
fi

NGINX_IMAGE="nginx:1.27-alpine"
TMP="$(mktemp -d)"
NGINX_CID=""
UPSTREAM_PID=""

cleanup() {
  if [ -n "$NGINX_CID" ]; then docker rm -f "$NGINX_CID" >/dev/null 2>&1 || true; fi
  if [ -n "$UPSTREAM_PID" ]; then kill "$UPSTREAM_PID" >/dev/null 2>&1 || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=1; }
ok()   { echo "ok: $*"; }

mkdir -p "$TMP/conf.d" "$TMP/sites-enabled" "$TMP/cache" "$TMP/log"
# nginx runs as UID 101 inside the container, but the mounted
# host directories are owned by the script's UID. On Linux Docker
# (GitHub Actions runners), the UIDs don't map across the bind
# mount so nginx cannot write to $TMP/cache or $TMP/log — the
# proxy_cache write-suppression test then sees a permanently
# empty cache directory and false-fails. Docker Desktop on Mac
# squashes UIDs across the mount so this is a no-op locally.
chmod 0777 "$TMP/cache" "$TMP/log"
cp "$DIST_DIR/nginx-snippets/stats-shared.conf"           "$TMP/conf.d/stats-shared.conf"
cp "$DIST_DIR/nginx-snippets/stats-security-headers.conf" "$TMP/conf.d/stats-security-headers.conf"
cp "$DIST_DIR/nginx-snippets/cors-429.conf"               "$TMP/conf.d/cors-429.conf"
cp "$DIST_DIR/nginx-snippets/stats-proxy-public.conf"     "$TMP/conf.d/stats-proxy-public.conf"
cp "$DIST_DIR/nginx-snippets/stats-proxy-partner.conf"    "$TMP/conf.d/stats-proxy-partner.conf"

# Build a test-only stats vhost: strip TLS, rewrite proxy_pass to
# the host-side upstream mock. Issue #244: dist confs now ship with
# UNCOMMENTED ssl_certificate / ssl_certificate_key directives, so the
# sed must explicitly drop them here (the test container has no certs
# and listens on plain HTTP via the listen-port rewrites below).
UPSTREAM_PORT=18444
sed \
  -e 's|listen 443 ssl http2;|listen 18080;|' \
  -e 's|listen \[::\]:443 ssl http2;||' \
  -e 's|listen 80;|listen 18081;|' \
  -e 's|listen \[::\]:80;||' \
  -e 's|ssl_certificate .*||' \
  -e 's|ssl_certificate_key .*||' \
  -e 's|ssl_protocols .*||' \
  -e 's|ssl_prefer_server_ciphers .*||' \
  -e "s|http://127.0.0.1:8444|http://host.docker.internal:${UPSTREAM_PORT}|g" \
  "$DIST_DIR/nginx-stats.malibu.tech.conf" > "$TMP/sites-enabled/stats"

cat > "$TMP/nginx.conf" <<'EOF'
worker_processes 1;
events { worker_connections 64; }
http {
    include /etc/nginx/conf.d/stats-shared.conf;
    include /etc/nginx/sites-enabled/*;
}
EOF

# Step 1 — nginx -t.
#
# `--add-host=host.docker.internal:host-gateway` is required on
# Linux Docker (GitHub Actions runners): nginx checks DNS at
# config-test time and `host.docker.internal` does not resolve
# by default on Linux. Docker Desktop on Mac/Windows auto-
# resolves this hostname, so the flag is a no-op there. Without
# the flag, `nginx -t` fails with
# `[emerg] host not found in upstream "host.docker.internal"`.
docker run --rm \
  --add-host=host.docker.internal:host-gateway \
  -v "$TMP/nginx.conf:/etc/nginx/nginx.conf:ro" \
  -v "$TMP/conf.d:/etc/nginx/conf.d:ro" \
  -v "$TMP/sites-enabled:/etc/nginx/sites-enabled:ro" \
  "$NGINX_IMAGE" nginx -t > "$TMP/nginx-t.out" 2>&1

if ! grep -q "syntax is ok"     "$TMP/nginx-t.out"; then fail "nginx -t syntax not ok: $(cat "$TMP/nginx-t.out")"; fi
if ! grep -q "test is successful" "$TMP/nginx-t.out"; then fail "nginx -t not successful: $(cat "$TMP/nginx-t.out")"; fi
[ "$FAIL" -ne 0 ] && exit "$FAIL"
ok "nginx -t passes against composed config"

# Step 2 — start upstream mock (Python http.server with custom
# handler) that returns 200 for `Bearer mpk_*` and 401 for any
# other Authorization value. Anonymous → 200.
cat > "$TMP/upstream.py" <<'PYEOF'
# Upstream mock with distinguishable keyed vs anonymous bodies so
# the cache write-suppression assertion can prove that a keyed
# response was not served to a subsequent anonymous request.
import http.server, socketserver, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        if auth and not auth.startswith("Bearer mpk_"):
            # AC-3: malformed Bearer → 401 §5.9 envelope.
            self.send_response(401)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"error":{"code":"unauthorized","message":"unauthorized"}}')
            return
        if auth.startswith("Bearer mpk_"):
            # Partner projection — deliberately distinct body so
            # an anonymous follow-up that gets this body would
            # prove cache poisoning.
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "private, max-age=30, s-maxage=30")
            self.end_headers()
            self.wfile.write(b'{"projection":"partner","exact":42}')
            return
        # Anonymous public projection.
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "public, max-age=30, s-maxage=30")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(b'{"projection":"public"}')
    def log_message(self, fmt, *args): pass
PORT = int(sys.argv[1])
with socketserver.TCPServer(("0.0.0.0", PORT), H) as s:
    s.serve_forever()
PYEOF
python3 "$TMP/upstream.py" "$UPSTREAM_PORT" > "$TMP/upstream.log" 2>&1 &
UPSTREAM_PID=$!
sleep 1
if ! curl -sf "http://127.0.0.1:${UPSTREAM_PORT}/v1/stats/health" >/dev/null; then
  echo "SKIP: upstream mock failed to start"
  exit 0
fi
ok "upstream mock running on 127.0.0.1:${UPSTREAM_PORT}"

# Step 3 — start nginx pointing at host.docker.internal:UPSTREAM_PORT.
NGINX_CID=$(docker run -d \
  --add-host=host.docker.internal:host-gateway \
  -p 0:18080 \
  -v "$TMP/nginx.conf:/etc/nginx/nginx.conf:ro" \
  -v "$TMP/conf.d:/etc/nginx/conf.d:ro" \
  -v "$TMP/sites-enabled:/etc/nginx/sites-enabled:ro" \
  -v "$TMP/log:/var/log/nginx" \
  "$NGINX_IMAGE")
# Cache directory uses a CONTAINER-LOCAL anonymous volume
# instead of a bind mount. On Linux Docker, nginx (UID 101)
# cannot write to a bind-mounted host directory owned by a
# different UID even with mode 0777, because nginx fails an
# fstatat() check before write. Container-local volume sidesteps
# the UID mismatch entirely; the cache counter below uses
# `docker exec ... find` to count files inside the container.

# Discover the host-mapped port. Docker Desktop with IPv6
# enabled emits TWO lines for each published port (one IPv4
# `0.0.0.0:PORT`, one IPv6 `[::]:PORT`); `head -1` keeps only
# the IPv4 line so HOST_PORT is a single token instead of a
# multiline value that breaks the BASE URL on local runs.
#
# Wrapped in a function because `docker restart` between
# sub-tests REASSIGNS the host port (Docker Desktop does not
# preserve random-port bindings across restart). Sub-tests that
# follow a restart MUST call `refresh_base` so $BASE tracks the
# new port. Without this the post-restart sub-tests target a
# stale port → curl returns empty → every assertion fails.
refresh_base() {
  HOST_PORT=$(docker port "$NGINX_CID" 18080 | head -1 | sed 's/^.*://')
  if [ -z "$HOST_PORT" ]; then fail "could not discover nginx host port"; exit 1; fi
  BASE="http://127.0.0.1:${HOST_PORT}"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if curl -sf "${BASE}/v1/stats/health" >/dev/null 2>&1; then return 0; fi
    sleep 0.5
  done
}
sleep 2
refresh_base
ok "nginx live at ${BASE}"

# Step 4 — AC-8: 60 anonymous /overview succeed; 61st → 429 + envelope.
PASS=0
for i in $(seq 1 60); do
  c=$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/v1/stats/overview")
  if [ "$c" = "200" ]; then PASS=$((PASS+1)); fi
done
if [ "$PASS" -ne 60 ]; then fail "AC-8: 60 anonymous /overview passes = $PASS, want 60"; fi
RESP=$(curl -s -i "${BASE}/v1/stats/overview")
if ! grep -q '^HTTP/1.1 429' <<<"$RESP"; then fail "AC-8: 61st request did not return 429: $(head -1 <<<"$RESP")"; fi
if ! grep -qi '^Retry-After: 60' <<<"$RESP"; then fail "AC-8: 61st response missing Retry-After: 60"; fi
if ! grep -qi '^Access-Control-Allow-Origin: \*' <<<"$RESP"; then fail "AC-8: 61st response missing public ACAO:*"; fi
if grep -qi '^Access-Control-Allow-Credentials:' <<<"$RESP"; then fail "AC-8: 61st public 429 must not emit Allow-Credentials"; fi
if ! grep -qi '^X-Stats-Rate-Limit: exceeded' <<<"$RESP"; then fail "AC-8: 61st response missing X-Stats-Rate-Limit"; fi
if ! grep -q '"code":"rate_limited"' <<<"$RESP"; then fail "AC-8: 61st response missing rate_limited envelope"; fi
[ "$FAIL" -eq 0 ] && ok "AC-8: 60 anonymous /overview pass, 61st returns 429 + public CORS + Retry-After + §5.9 envelope"

# Step 4a — SPEC-017 §5.6 v0.2.3: an unverified Authorization header must
# not bypass the per-IP public limiter on an Auth: None endpoint, and the
# edge 429 must not be cacheable.
RESP_J=$(curl -s -i -H "Authorization: Bearer junk" "${BASE}/v1/stats/overview")
if ! grep -q '^HTTP/1.1 429' <<<"$RESP_J"; then fail "junk-auth bypass: Bearer junk on exhausted /overview did not return 429: $(head -1 <<<"$RESP_J")"; fi
if ! grep -qi '^Cache-Control: no-store' <<<"$RESP_J"; then fail "junk-auth bypass: edge 429 missing Cache-Control: no-store"; fi
[ "$FAIL" -eq 0 ] && ok "junk-auth bypass: Bearer junk on /overview stays in the per-IP public bucket (429, no-store)"

# Step 4b — /overview 200 must carry exactly one ACAO (upstream + edge dedup).
docker restart "$NGINX_CID" >/dev/null
refresh_base
sleep 2
OVERVIEW_HDRS=$(curl -s -i "${BASE}/v1/stats/overview")
if ! grep -q '^HTTP/1.1 200' <<<"$OVERVIEW_HDRS"; then fail "CORS dedup: /overview did not return 200: $(head -1 <<<"$OVERVIEW_HDRS")"; fi
ACAO_COUNT=$(grep -ci '^Access-Control-Allow-Origin:' <<<"$OVERVIEW_HDRS")
if [ "$ACAO_COUNT" -ne 1 ]; then fail "CORS dedup: /overview must carry exactly one ACAO; got $ACAO_COUNT"; fi
if grep -qi '^X-Stats-Rate-Limit:' <<<"$OVERVIEW_HDRS"; then fail "CORS dedup: /overview 200 must not carry X-Stats-Rate-Limit"; fi
[ "$FAIL" -eq 0 ] && ok "CORS dedup: /overview 200 carries exactly one Access-Control-Allow-Origin"

# Step 5 — Keyed-bypass: 100 valid-keyed /leaderboard from one IP
# must NOT trip the public limiter. Use a fixed `mpk_*` token that
# the upstream mock accepts.
TOKEN="mpk_$(printf 'A%.0s' $(seq 1 43))"
PASS=0
for i in $(seq 1 100); do
  c=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "${BASE}/v1/stats/leaderboard")
  if [ "$c" = "200" ]; then PASS=$((PASS+1)); fi
done
if [ "$PASS" -ne 100 ]; then fail "keyed-bypass: 100 keyed /leaderboard passes = $PASS, want 100 (Authorization-aware keying broken)"; fi
[ "$FAIL" -eq 0 ] && ok "keyed-bypass: 100 valid-keyed /leaderboard pass without edge 429"

# Step 5a — SPEC-017 §5.6 v0.2.3: Authorization-bearing traffic on
# partner-capable endpoints skips the public zone but is still limited
# per client IP in the separate `stats_keyed` zone (600 req/min, burst
# 599). The zone refills 10 tokens/s, so a sequential loop cannot reach
# its edge; fire 800 keyed requests concurrently and require that most
# pass and the overflow is refused at the edge with 429.
seq 1 800 | xargs -P 32 -I{} curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $TOKEN" "${BASE}/v1/stats/leaderboard?k={}" > "$TMP/keyed-codes.txt"
KEYED_OK=$(grep -c '^200$' "$TMP/keyed-codes.txt")
KEYED_429=$(grep -c '^429$' "$TMP/keyed-codes.txt")
if [ "$KEYED_OK" -lt 400 ]; then fail "keyed zone: only $KEYED_OK/800 concurrent keyed /leaderboard passed, want >= 400"; fi
if [ "$KEYED_429" -lt 1 ]; then fail "keyed zone: 800 concurrent keyed /leaderboard produced no 429 (Authorization bypasses all edge limiting)"; fi
[ "$FAIL" -eq 0 ] && ok "keyed zone: Authorization-bearing /leaderboard capped per IP ($KEYED_OK pass, $KEYED_429 x 429 of 800)"

# Step 6 — Per-endpoint isolation: 50 /overview + 50 /leaderboard
# from a different anonymous IP-equivalent (same connection — nginx
# limit_req keys on $binary_remote_addr so all our requests share
# one bucket per endpoint). We've already exhausted /overview above,
# so we restart nginx to get a fresh limiter state.
docker restart "$NGINX_CID" >/dev/null
refresh_base
sleep 2
PASS_O=0
for i in $(seq 1 50); do
  c=$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/v1/stats/overview")
  if [ "$c" = "200" ]; then PASS_O=$((PASS_O+1)); fi
done
PASS_L=0
for i in $(seq 1 50); do
  c=$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/v1/stats/leaderboard")
  if [ "$c" = "200" ]; then PASS_L=$((PASS_L+1)); fi
done
if [ "$PASS_O" -ne 50 ] || [ "$PASS_L" -ne 50 ]; then
  fail "per-endpoint isolation: /overview=$PASS_O /leaderboard=$PASS_L, want 50/50"
fi
[ "$FAIL" -eq 0 ] && ok "per-endpoint isolation: 50 /overview + 50 /leaderboard share no quota"

# Step 6a — SPEC-017 v0.2.0 current-health public views use their own
# limiter buckets; their nginx-generated 429s are `no-store` like every
# origin error (SPEC-017 §5.9 v0.2.3).
docker restart "$NGINX_CID" >/dev/null
refresh_base
sleep 2
PASS_R=0
for i in $(seq 1 60); do
  c=$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/v1/stats/routability")
  if [ "$c" = "200" ]; then PASS_R=$((PASS_R+1)); fi
done
if [ "$PASS_R" -ne 60 ]; then fail "current-health 429: 60 anonymous /routability passes = $PASS_R, want 60"; fi
RESP_R=$(curl -s -i "${BASE}/v1/stats/routability")
if ! grep -q '^HTTP/1.1 429' <<<"$RESP_R"; then fail "current-health 429: 61st request did not return 429: $(head -1 <<<"$RESP_R")"; fi
if ! grep -qi '^Cache-Control: no-store' <<<"$RESP_R"; then
  fail "current-health 429: want Cache-Control: no-store, got: $(grep -i '^Cache-Control:' <<<"$RESP_R" || true)"
fi
if ! grep -qi '^Vary: Accept-Encoding, Origin' <<<"$RESP_R"; then
  fail "current-health 429: missing public Vary row: $(grep -i '^Vary:' <<<"$RESP_R" || true)"
fi
if ! grep -q '"code":"rate_limited"' <<<"$RESP_R"; then fail "current-health 429: missing rate_limited envelope"; fi
[ "$FAIL" -eq 0 ] && ok "current-health 429: /routability returns no-store + §5.9 envelope"

# Step 6b — AC-3 (nginx-tier): `Bearer garbage` reaches upstream,
# which returns 401. nginx must NOT short-circuit at the edge and
# must NOT serve a cached public 200 (proxy_cache_bypass on
# Authorization ensures it).
RESP3=$(curl -s -i -H "Authorization: Bearer garbage" "${BASE}/v1/stats/leaderboard")
if ! grep -q '^HTTP/1.1 401' <<<"$RESP3"; then fail "AC-3: Bearer garbage did not return 401 through nginx: $(head -1 <<<"$RESP3")"; fi
if ! grep -q '"code":"unauthorized"' <<<"$RESP3"; then fail "AC-3: response missing unauthorized envelope"; fi
[ "$FAIL" -eq 0 ] && ok "AC-3 (nginx-tier): Bearer garbage → 401 envelope through nginx"

# Step 6c — proxy_no_cache write-suppression (SECURITY r5 C1).
# Two assertions, both required by BUILD Step 4.B:
#   (a) the anonymous follow-up to a keyed request MUST NOT
#       receive the partner-projection body (no shared-cache
#       leak across projections);
#   (b) the keyed request MUST NOT write an entry to the
#       on-disk `proxy_cache_path` directory. This is the
#       stronger invariant — `proxy_cache_bypass` alone only
#       blocks cache READS; `proxy_no_cache` adds the
#       write-suppression that prevents a future request to
#       any other cache-using endpoint from getting served
#       partner bytes off disk.
docker restart "$NGINX_CID" >/dev/null
refresh_base
sleep 2
# Clear any cache files left over from the prior /overview +
# /leaderboard sub-tests so the BEFORE/AFTER delta below is a
# clean count of THIS sub-test's writes. The cache lives in a
# container-local anonymous volume, so clear via docker exec.
docker exec "$NGINX_CID" sh -c 'rm -rf /var/cache/nginx/stats/*' 2>/dev/null || true

# Count cache entries BEFORE via docker exec (container-local
# volume — see the docker run block above).
count_cache() {
  docker exec "$NGINX_CID" sh -c 'find /var/cache/nginx/stats -type f 2>/dev/null | wc -l' | tr -d ' \r\n'
}
CACHE_BEFORE=$(count_cache)
# Anonymous warm-up so the public projection IS allowed to land
# in the cache (proves the cache itself works — distinguishes
# "no entry" from "cache disabled entirely").
WARM_STATUS=$(curl -s -o "$TMP/warm-body.txt" -w '%{http_code}' "${BASE}/v1/stats/leaderboard")
sleep 1
CACHE_AFTER_PUBLIC=$(count_cache)
if [ "$CACHE_AFTER_PUBLIC" -le "$CACHE_BEFORE" ]; then
  echo "DEBUG: warm-up status=${WARM_STATUS}; body=$(head -c200 "$TMP/warm-body.txt" 2>/dev/null)" >&2
  echo "DEBUG: nginx error log (last 30 lines):" >&2
  docker exec "$NGINX_CID" tail -30 /var/log/nginx/error.log 2>&1 >&2 || true
  echo "DEBUG: cache dir inside container:" >&2
  docker exec "$NGINX_CID" sh -c 'ls -la /var/cache/nginx/stats/ 2>&1; id' >&2 || true
  fail "cache test: public projection did NOT land in cache (cache may be misconfigured): before=$CACHE_BEFORE after=$CACHE_AFTER_PUBLIC"
fi

# Keyed request.
KEYED_BODY=$(curl -s -H "Authorization: Bearer $TOKEN" "${BASE}/v1/stats/leaderboard")
if ! grep -q '"projection":"partner"' <<<"$KEYED_BODY"; then
  fail "cache test: keyed response did not return partner projection: $KEYED_BODY"
fi
sleep 1
CACHE_AFTER_KEYED=$(count_cache)
if [ "$CACHE_AFTER_KEYED" -ne "$CACHE_AFTER_PUBLIC" ]; then
  fail "cache test: keyed request added cache entries (SECURITY r5 C1 violation): before=$CACHE_AFTER_PUBLIC after=$CACHE_AFTER_KEYED"
fi

# Anonymous follow-up — different IP equivalent (same TCP conn
# but proxy_cache_key is the URL, not the client IP). The body
# must be the public projection, NEVER the partner one.
ANON_BODY=$(curl -s "${BASE}/v1/stats/leaderboard")
if grep -q '"projection":"partner"' <<<"$ANON_BODY"; then
  fail "cache test: anonymous follow-up returned PARTNER projection — proxy_no_cache write-suppression broken: $ANON_BODY"
fi
if ! grep -q '"projection":"public"' <<<"$ANON_BODY"; then
  fail "cache test: anonymous follow-up missing public projection: $ANON_BODY"
fi
[ "$FAIL" -eq 0 ] && ok "proxy_no_cache write-suppression: keyed request added 0 cache entries; anonymous follow-up served public projection only"

# Step 7 — AC-15 access-log redaction. Run a keyed request, then
# scan the host-mounted log file.
docker restart "$NGINX_CID" >/dev/null
refresh_base
sleep 2
BODY=$(printf 'C%.0s' $(seq 1 43))
TOKEN2="mpk_${BODY}"
curl -sf -o /dev/null -H "Authorization: Bearer $TOKEN2" "${BASE}/v1/stats/leaderboard"
sleep 1
LOG_FILE="$TMP/log/stats.malibu.tech-access.log"
if [ ! -f "$LOG_FILE" ]; then
  fail "AC-15: access log not found at $LOG_FILE"
else
  if grep -q "$TOKEN2" "$LOG_FILE"; then fail "AC-15: access log contains raw token"; fi
  if grep -q "$BODY"   "$LOG_FILE"; then fail "AC-15: access log contains token body"; fi
  if grep -q "token_hash" "$LOG_FILE"; then fail "AC-15: access log contains 'token_hash' literal"; fi
fi
[ "$FAIL" -eq 0 ] && ok "AC-15: keyed request log contains no raw token / body / token_hash"

if [ "$FAIL" -ne 0 ]; then exit 1; fi
echo "PASS: SPEC-017 Step 4.B nginx behavior smoke (nginx -t + AC-8 + keyed-bypass + per-endpoint + AC-15)"
