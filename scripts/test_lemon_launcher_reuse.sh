#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lemon-launcher-reuse.XXXXXX")"
SERVER_PID=""

cleanup() {
  if [[ "$SERVER_PID" =~ ^[0-9]+$ ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi

  if [[ "$TEST_DIR" == "${TMPDIR:-/tmp}"/lemon-launcher-reuse.* ]]; then
    rm -rf -- "$TEST_DIR"
  fi
}

trap cleanup EXIT

CONTROL_PORT="$(
  python3 - <<'PY'
import socket

sock = socket.socket()
sock.bind(("127.0.0.1", 0))
port = sock.getsockname()[1]
sock.close()
print(port)
PY
)"

python3 - "$CONTROL_PORT" <<'PY' &
import http.server
import signal
import sys
import threading

control_port = int(sys.argv[1])

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/healthz":
            self.send_response(404)
            self.end_headers()
            return

        body = b'{"ok": true}\n'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, _format, *_args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", control_port), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()

signal.pause()
PY
SERVER_PID=$!

for _attempt in {1..50}; do
  if curl -fsS --max-time 1 "http://127.0.0.1:$CONTROL_PORT/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

launcher_output="$TEST_DIR/launcher-output"
web_output="$TEST_DIR/web-output"

# Both background and foreground starts must reuse the healthy runtime before
# compiling or registering an Erlang node name.
for command in daemon start; do
  LEMON_CONTROL_PLANE_PORT="$CONTROL_PORT" \
    "$ROOT/bin/lemon" "$command" --no-distribution >"$launcher_output" 2>&1

  grep -Fq "a healthy Lemon runtime is already running on port $CONTROL_PORT; reusing it" \
    "$launcher_output"

  if grep -Fq "Control plane: ws://" "$launcher_output"; then
    echo "launcher '$command' attempted to start a duplicate runtime" >&2
    exit 1
  fi
done

LEMON_CONTROL_PLANE_PORT="$CONTROL_PORT" \
  "$ROOT/bin/lemon" web --no-open >"$web_output" 2>&1

grep -Fq "Lemon Web: http://127.0.0.1:$CONTROL_PORT/" "$web_output"
echo "Source launcher existing-runtime reuse verified"
