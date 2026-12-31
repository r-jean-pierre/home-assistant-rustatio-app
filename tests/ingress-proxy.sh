#!/usr/bin/env bash
set -Eeuo pipefail

CONF="rustatio/ingress-nginx.conf"
TEST_ROOT="$(mktemp -d)"
BACKEND_PID=""
NGINX_PID=""

cleanup() {
    if [[ -n "${NGINX_PID}" ]]; then
        kill -QUIT "${NGINX_PID}" 2>/dev/null || true
        wait "${NGINX_PID}" 2>/dev/null || true
    fi
    if [[ -n "${BACKEND_PID}" ]]; then
        kill "${BACKEND_PID}" 2>/dev/null || true
        wait "${BACKEND_PID}" 2>/dev/null || true
    fi
    rm -rf -- "${TEST_ROOT}"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

command -v nginx >/dev/null 2>&1 || fail "nginx is required for Ingress proxy tests"
command -v python3 >/dev/null 2>&1 || fail "python3 is required for Ingress proxy tests"
command -v node >/dev/null 2>&1 || fail "node is required for Ingress JS shim tests"

# Ensure the production config keeps Supervisor IP restriction and never rewrites ./assets/.
grep -Fq 'allow 172.30.32.2;' "${CONF}" || fail "missing Supervisor allowlist in ${CONF}"
grep -Fq 'deny all;' "${CONF}" || fail "missing deny all in ${CONF}"
if grep -Fq '/assets/' "${CONF}"; then
    fail "unexpected /assets/ rewrite in ${CONF}"
fi

# Pick two free local TCP ports for the mock backend and test Nginx instance.
read -r BACKEND_PORT NGINX_PORT < <(python3 -c '
import socket
s1, s2 = socket.socket(), socket.socket()
s1.bind(("127.0.0.1", 0))
s2.bind(("127.0.0.1", 0))
print(s1.getsockname()[1], s2.getsockname()[1])
s1.close(); s2.close()
')

mkdir -p "${TEST_ROOT}/temp"

# Rewrite only runtime bind/allow/temp paths so every map, header, and sub_filter
# directive from rustatio/ingress-nginx.conf is exercised verbatim.
sed \
    -e "s|pid /run/nginx.pid;|pid ${TEST_ROOT}/nginx.pid;|" \
    -e "s|error_log /dev/stderr warn;|error_log ${TEST_ROOT}/error.log warn;|" \
    -e "s|server 127.0.0.1:8080;|server 127.0.0.1:${BACKEND_PORT};|" \
    -e "s|listen 8099;|listen 127.0.0.1:${NGINX_PORT};|" \
    -e "s|allow 172.30.32.2;|allow 127.0.0.1;|" \
    -e "/http {/a\\
    client_body_temp_path ${TEST_ROOT}/temp/body;\\
    proxy_temp_path ${TEST_ROOT}/temp/proxy;\\
    fastcgi_temp_path ${TEST_ROOT}/temp/fastcgi;\\
    uwsgi_temp_path ${TEST_ROOT}/temp/uwsgi;\\
    scgi_temp_path ${TEST_ROOT}/temp/scgi;" \
    "${CONF}" > "${TEST_ROOT}/nginx.conf"

nginx -t -c "${TEST_ROOT}/nginx.conf" >/dev/null 2>&1 || fail "nginx -t failed on adapted ${CONF}"

cat > "${TEST_ROOT}/backend.py" <<'PY'
import http.server
import json
import sys

HTML = (
    '<!doctype html><html><head>'
    '<link rel="icon" href="/favicon.ico" />'
    '<link rel="apple-touch-icon" href="/apple-touch-icon.png" />'
    '<link rel="manifest" href="/site.webmanifest" />'
    '<script type="module" src="./assets/index-abc.js"></script>'
    '</head><body><div id="app"></div></body></html>'
)

MANIFEST = '{"icons":[{"src":"/android-chrome-192x192.png"}]}'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def do_GET(self):
        if self.path == "/":
            body = HTML.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/site.webmanifest":
            body = MANIFEST.encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/manifest+json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/api/headers":
            payload = json.dumps({k.lower(): v for k, v in self.headers.items()}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        elif self.path == "/api/stream":
            chunk = b"event: summaries\ndata: []\n\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(chunk)
            self.wfile.flush()
        else:
            self.send_response(404)
            self.end_headers()


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY

python3 "${TEST_ROOT}/backend.py" "${BACKEND_PORT}" &
BACKEND_PID=$!

nginx -g 'daemon off;' -c "${TEST_ROOT}/nginx.conf" &
NGINX_PID=$!

for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${NGINX_PORT}/api/headers" >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done

BASE="http://127.0.0.1:${NGINX_PORT}"

# 1. X-Forwarded-Prefix takes priority over X-Ingress-Path and strips trailing slash.
html_fwd="$(curl -fsS -H 'X-Forwarded-Prefix: /api/hassio_ingress/new_tok/' -H 'X-Ingress-Path: /api/hassio_ingress/old_tok' "${BASE}/")"
grep -Fq 'href="/api/hassio_ingress/new_tok/favicon.ico"' <<<"${html_fwd}" || fail "X-Forwarded-Prefix priority/normalization failed"
grep -Fq 'href="/api/hassio_ingress/new_tok/apple-touch-icon.png"' <<<"${html_fwd}" || fail "apple-touch-icon rewrite failed"
grep -Fq 'href="/api/hassio_ingress/new_tok/site.webmanifest"' <<<"${html_fwd}" || fail "site.webmanifest rewrite failed"
grep -Fq 'src="./assets/index-abc.js"' <<<"${html_fwd}" || fail "relative ./assets/ URL was altered"

# 2. Fallback to X-Ingress-Path when X-Forwarded-Prefix is absent (HA 2026.01-2026.11).
html_old="$(curl -fsS -H 'X-Ingress-Path: /api/hassio_ingress/legacy_tok' "${BASE}/")"
grep -Fq 'href="/api/hassio_ingress/legacy_tok/favicon.ico"' <<<"${html_old}" || fail "X-Ingress-Path fallback failed"

manifest_old="$(curl -fsS -H 'X-Ingress-Path: /api/hassio_ingress/legacy_tok' "${BASE}/site.webmanifest")"
grep -Fq '"/api/hassio_ingress/legacy_tok/android-chrome-192x192.png"' <<<"${manifest_old}" || fail "manifest android-chrome rewrite failed"

# 3. Invalid prefix (traversal, spaces, quotes) safely falls back to empty prefix.
for bad_prefix in '/api/hassio_ingress/../etc' '/bad"quote' 'http://evil.example/api'; do
    html_bad="$(curl -fsS -H "X-Forwarded-Prefix: ${bad_prefix}" "${BASE}/")"
    grep -Fq 'href="/favicon.ico"' <<<"${html_bad}" || fail "invalid prefix was not rejected: ${bad_prefix}"
done

# 4. Prefix headers are stripped before reaching the Rustatio backend (no double-prefixing).
backend_hdrs="$(curl -fsS -H 'X-Forwarded-Prefix: /api/hassio_ingress/new_tok' -H 'X-Ingress-Path: /api/hassio_ingress/old_tok' "${BASE}/api/headers")"
jq -e 'has("x-forwarded-prefix") | not' <<<"${backend_hdrs}" >/dev/null || fail "X-Forwarded-Prefix leaked to backend"
jq -e 'has("x-ingress-path") | not' <<<"${backend_hdrs}" >/dev/null || fail "X-Ingress-Path leaked to backend"

# 5. SSE endpoint returns text/event-stream with no-cache and chunked payload intact.
sse_out="$(curl -fsSi "${BASE}/api/stream")"
grep -Fqi 'content-type: text/event-stream' <<<"${sse_out}" || fail "missing SSE content-type"
grep -Fqi 'cache-control: no-cache' <<<"${sse_out}" || fail "missing SSE cache-control"
grep -Fq 'event: summaries' <<<"${sse_out}" || fail "missing SSE event payload"

# 6. Execute the exact injected JS shim returned by Nginx in Node to verify fetch/EventSource.
shim_js="$(python3 -c '
import re, sys
m = re.search(r"<head><script>(.*?)</script>", sys.stdin.read(), re.S)
assert m, "injected shim script not found"
print(m.group(1))
' <<<"${html_fwd}")"

SHIM_JS="${shim_js}" node - <<'NODE'
const assert = require('node:assert/strict');
const vm = require('node:vm');

function makeEnv(pathname) {
  const fetchCalls = [];
  const esCalls = [];
  class FakeEventSource {
    constructor(url, opts) {
      esCalls.push({ url: url instanceof URL ? url.href : url, opts });
    }
  }
  const origFetch = (input, opts) => {
    fetchCalls.push({ input, opts });
    return Promise.resolve({ ok: true });
  };
  const ctx = {
    URL,
    Request,
    location: { origin: 'https://ha.local', pathname },
    window: { fetch: origFetch, EventSource: FakeEventSource },
  };
  vm.runInNewContext(process.env.SHIM_JS, ctx);
  return { window: ctx.window, fetchCalls, esCalls };
}

// Ingress context
{
  const { window, fetchCalls, esCalls } = makeEnv('/api/hassio_ingress/tok_123/');

  // fetch(string) with query & fragment + options
  window.fetch('/api/instances/summary?full=1#top', { method: 'GET', headers: { 'X-A': '1' } });
  assert.equal(fetchCalls.at(-1).input, '/api/hassio_ingress/tok_123/api/instances/summary?full=1#top');
  assert.equal(fetchCalls.at(-1).opts.headers['X-A'], '1');

  // fetch(relative) untouched
  window.fetch('./api/instances/summary');
  assert.equal(fetchCalls.at(-1).input, './api/instances/summary');

  // fetch(external string) untouched
  window.fetch('https://external.example/api/ping');
  assert.equal(fetchCalls.at(-1).input, 'https://external.example/api/ping');

  // fetch(URL) same-origin /api/ rewritten, preserving query & fragment
  window.fetch(new URL('https://ha.local/api/watch/status?x=2#frag'), { method: 'GET' });
  assert.ok(fetchCalls.at(-1).input instanceof URL);
  assert.equal(fetchCalls.at(-1).input.href, 'https://ha.local/api/hassio_ingress/tok_123/api/watch/status?x=2#frag');

  // fetch(URL) external origin untouched
  window.fetch(new URL('https://external.example/api/watch/status'));
  assert.equal(fetchCalls.at(-1).input.href, 'https://external.example/api/watch/status');

  // fetch(Request) same-origin POST preserves method, headers, body, query
  const req = new Request('https://ha.local/api/grid/start?src=ui', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Custom': 'yes' },
    body: '{"ids":["a"]}',
  });
  window.fetch(req);
  const rewrittenReq = fetchCalls.at(-1).input;
  assert.ok(rewrittenReq instanceof Request);
  assert.equal(rewrittenReq.url, 'https://ha.local/api/hassio_ingress/tok_123/api/grid/start?src=ui');
  assert.equal(rewrittenReq.method, 'POST');
  assert.equal(rewrittenReq.headers.get('X-Custom'), 'yes');

  // fetch(Request) external origin untouched
  const extReq = new Request('https://external.example/api/grid/start', { method: 'POST' });
  window.fetch(extReq);
  assert.equal(fetchCalls.at(-1).input.url, 'https://external.example/api/grid/start');

  // EventSource(string), EventSource(URL), relative, external
  new window.EventSource('/api/stream?token=synthetic', { withCredentials: true });
  assert.equal(esCalls.at(-1).url, '/api/hassio_ingress/tok_123/api/stream?token=synthetic');
  assert.equal(esCalls.at(-1).opts.withCredentials, true);

  new window.EventSource(new URL('https://ha.local/api/stream?token=synthetic'));
  assert.equal(esCalls.at(-1).url, 'https://ha.local/api/hassio_ingress/tok_123/api/stream?token=synthetic');

  new window.EventSource('./api/stream');
  assert.equal(esCalls.at(-1).url, './api/stream');

  new window.EventSource('https://external.example/api/stream');
  assert.equal(esCalls.at(-1).url, 'https://external.example/api/stream');

  // Already-prefixed Ingress URLs must NEVER be double-prefixed.
  window.fetch('/api/hassio_ingress/tok_123/api/instances/summary?a=1');
  assert.equal(fetchCalls.at(-1).input, '/api/hassio_ingress/tok_123/api/instances/summary?a=1');

  window.fetch('/api/hassio_ingress/other_tok/api/instances/summary');
  assert.equal(fetchCalls.at(-1).input, '/api/hassio_ingress/other_tok/api/instances/summary');

  window.fetch(new URL('https://ha.local/api/hassio_ingress/tok_123/api/watch/status?x=2#f'));
  assert.equal(fetchCalls.at(-1).input.href, 'https://ha.local/api/hassio_ingress/tok_123/api/watch/status?x=2#f');

  window.fetch(new Request('https://ha.local/api/hassio_ingress/tok_123/api/grid/start', { method: 'POST' }));
  assert.equal(fetchCalls.at(-1).input.url, 'https://ha.local/api/hassio_ingress/tok_123/api/grid/start');

  new window.EventSource('/api/hassio_ingress/tok_123/api/stream?token=synthetic');
  assert.equal(esCalls.at(-1).url, '/api/hassio_ingress/tok_123/api/stream?token=synthetic');

  new window.EventSource(new URL('https://ha.local/api/hassio_ingress/tok_123/api/stream?token=synthetic'));
  assert.equal(esCalls.at(-1).url, 'https://ha.local/api/hassio_ingress/tok_123/api/stream?token=synthetic');
}

// Non-Ingress context (direct LAN access): shim is a complete no-op
{
  const { window, fetchCalls, esCalls } = makeEnv('/');
  window.fetch('/api/instances/summary');
  assert.equal(fetchCalls.at(-1).input, '/api/instances/summary');
  new window.EventSource('/api/stream');
  assert.equal(esCalls.at(-1).url, '/api/stream');
}
NODE

echo "Ingress Nginx proxy and JS shim tests passed."
