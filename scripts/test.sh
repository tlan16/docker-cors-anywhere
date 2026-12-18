#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-cors-anywhere:test}"
SKIP_BUILD="${SKIP_BUILD:-0}"

RUN_ID="$$"
NET="cors-test-net-${RUN_ID}"
UPSTREAM="cors-test-upstream-${RUN_ID}"
APP="cors-test-app-${RUN_ID}"
APP_CUSTOM="cors-test-app-custom-${RUN_ID}"
TMP_DIR="$(mktemp -d)"

cleanup() {
  docker rm -f "$APP" "$APP_CUSTOM" "$UPSTREAM" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

host_port() {
  docker port "$1" "$2/tcp" | head -n1 | awk -F: '{print $NF}'
}

wait_ready() {
  local container="$1" port="$2"
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${port}/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  docker logs "$container" >&2 || true
  fail "container ${container} did not become ready on port ${port}"
}

wait_healthy() {
  local container="$1" health
  for _ in $(seq 1 30); do
    health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container")"
    if [[ "$health" == "healthy" ]]; then
      return 0
    fi
    if [[ "$health" == "unhealthy" || "$health" == "none" ]]; then
      fail "container ${container} health status: ${health}"
    fi
    sleep 0.5
  done
  fail "container ${container} did not become healthy (status: ${health})"
}

assert_status() {
  local actual="$1" expected="$2" label="$3"
  [[ "$actual" == "$expected" ]] || fail "${label}: expected HTTP ${expected}, got ${actual}"
}

assert_header() {
  local file="$1" pattern="$2" label="$3"
  grep -iEq "$pattern" "$file" || {
    echo "--- headers ---" >&2
    cat "$file" >&2
    fail "${label}: header missing pattern '${pattern}'"
  }
}

assert_body() {
  local file="$1" pattern="$2" label="$3"
  grep -Eq "$pattern" "$file" || {
    echo "--- body ---" >&2
    cat "$file" >&2
    fail "${label}: body missing pattern '${pattern}'"
  }
}

if [[ "$SKIP_BUILD" != "1" ]]; then
  echo "==> Building ${IMAGE}"
  docker build -t "$IMAGE" .
fi

echo "==> Starting network and mock upstream"
docker network create "$NET" >/dev/null
docker run -d --name "$UPSTREAM" --network "$NET" --network-alias upstream oven/bun:1.3.13-alpine \
  bun -e '
    const http = require("http");
    http.createServer((req, res) => {
      let body = "";
      req.on("data", c => body += c);
      req.on("end", () => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ method: req.method, url: req.url, headers: req.headers, body }));
      });
    }).listen(9000, "0.0.0.0");
  ' >/dev/null

echo "==> Starting ${IMAGE} (default config)"
docker run -d --name "$APP" --network "$NET" -p 0:8080 "$IMAGE" >/dev/null
PORT_DEFAULT="$(host_port "$APP" 8080)"
wait_ready "$APP" "$PORT_DEFAULT"

# 1. Root help / healthcheck endpoint
code="$(curl -sS -D "${TMP_DIR}/h1" -o "${TMP_DIR}/b1" -w "%{http_code}" "http://127.0.0.1:${PORT_DEFAULT}/")"
assert_status "$code" 200 "GET /"

# 2. Built-in /iscorsneeded endpoint
code="$(curl -sS -D "${TMP_DIR}/h2" -o "${TMP_DIR}/b2" -w "%{http_code}" "http://127.0.0.1:${PORT_DEFAULT}/iscorsneeded")"
assert_status "$code" 200 "GET /iscorsneeded"
assert_body "${TMP_DIR}/b2" '^no$' "GET /iscorsneeded"

# 3. Proxy GET without Origin or X-Requested-With (requireHeader: [])
code="$(curl -sS -D "${TMP_DIR}/h3" -o "${TMP_DIR}/b3" -w "%{http_code}" \
  "http://127.0.0.1:${PORT_DEFAULT}/http://upstream:9000/hello")"
assert_status "$code" 200 "GET proxy without Origin"
assert_header "${TMP_DIR}/h3" '^access-control-allow-origin:\s*\*' "GET proxy CORS header"
assert_header "${TMP_DIR}/h3" '^x-final-url:\s*http://upstream:9000/hello' "GET proxy x-final-url"
assert_body "${TMP_DIR}/b3" '"url":"/hello"' "GET proxy echoed url"

# 4. Proxy GET with Origin + Cookie + custom header (originWhitelist: [], removeHeaders: [])
code="$(curl -sS -D "${TMP_DIR}/h4" -o "${TMP_DIR}/b4" -w "%{http_code}" \
  -H "Origin: https://example.com" \
  -H "Cookie: session=abc" \
  -H "X-Custom: 123" \
  "http://127.0.0.1:${PORT_DEFAULT}/http://upstream:9000/headers")"
assert_status "$code" 200 "GET proxy with headers"
assert_header "${TMP_DIR}/h4" '^access-control-allow-origin:\s*\*' "GET proxy with Origin"
assert_body "${TMP_DIR}/b4" '"cookie":"session=abc"' "Cookie forwarded"
assert_body "${TMP_DIR}/b4" '"x-custom":"123"' "Custom header forwarded"

# 5. CORS preflight OPTIONS
code="$(curl -sS -X OPTIONS -D "${TMP_DIR}/h5" -o "${TMP_DIR}/b5" -w "%{http_code}" \
  -H "Origin: https://example.com" \
  -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: X-Custom" \
  "http://127.0.0.1:${PORT_DEFAULT}/http://upstream:9000/hello")"
assert_status "$code" 200 "OPTIONS preflight"
assert_header "${TMP_DIR}/h5" '^access-control-allow-origin:\s*\*' "OPTIONS ACAO"
assert_header "${TMP_DIR}/h5" '^access-control-allow-methods:\s*POST' "OPTIONS ACAM"
assert_header "${TMP_DIR}/h5" '^access-control-allow-headers:\s*X-Custom' "OPTIONS ACAH"

# 6. Proxy POST with body
code="$(curl -sS -X POST -D "${TMP_DIR}/h6" -o "${TMP_DIR}/b6" -w "%{http_code}" \
  -H "Content-Type: text/plain" \
  --data "ping" \
  "http://127.0.0.1:${PORT_DEFAULT}/http://upstream:9000/submit")"
assert_status "$code" 200 "POST proxy"
assert_body "${TMP_DIR}/b6" '"method":"POST"' "POST method forwarded"
assert_body "${TMP_DIR}/b6" '"body":"ping"' "POST body forwarded"

# 7. Image healthcheck
wait_healthy "$APP"

# 8. Custom HOST and PORT env vars
echo "==> Starting ${IMAGE} (custom PORT=9090)"
docker run -d --name "$APP_CUSTOM" -e HOST=0.0.0.0 -e PORT=9090 -p 0:9090 "$IMAGE" >/dev/null
PORT_CUSTOM="$(host_port "$APP_CUSTOM" 9090)"
wait_ready "$APP_CUSTOM" "$PORT_CUSTOM"

code="$(curl -sS -o /dev/null -w "%{http_code}" "http://127.0.0.1:${PORT_CUSTOM}/")"
assert_status "$code" 200 "Custom PORT=9090 GET /"
wait_healthy "$APP_CUSTOM"

echo "PASS: all Docker compatibility checks succeeded"
