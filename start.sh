#!/usr/bin/env bash
#
# start.sh — serve the SiliconBridge demo on an AWS EC2 instance.
#
# The site is a single self-contained index.html with no build step and no
# runtime dependencies, so all we need is a static file server.
#
#   ./start.sh              serve on :8080 in the foreground
#   ./start.sh -p 80        serve on port 80 (needs root or CAP_NET_BIND_SERVICE)
#   ./start.sh -d           run in the background, log to server.log
#   ./start.sh -s           stop a backgrounded server
#   ./start.sh -h           help
#
# EC2 setup reminder: open the chosen port in the instance's security group
# (Inbound rules -> Custom TCP -> your port -> 0.0.0.0/0).

set -euo pipefail

PORT="${PORT:-8080}"
BIND="${BIND:-0.0.0.0}"
DAEMON=0
STOP=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIDFILE="$ROOT/.server.pid"
LOGFILE="$ROOT/server.log"

usage() { sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while getopts ":p:b:dsh" opt; do
  case "$opt" in
    p) PORT="$OPTARG" ;;
    b) BIND="$OPTARG" ;;
    d) DAEMON=1 ;;
    s) STOP=1 ;;
    h) usage ;;
    \?) echo "unknown option -$OPTARG" >&2; exit 2 ;;
    :)  echo "option -$OPTARG needs a value" >&2; exit 2 ;;
  esac
done

stop_server() {
  if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    kill "$(cat "$PIDFILE")" && rm -f "$PIDFILE"
    echo "stopped."
  else
    rm -f "$PIDFILE"
    echo "not running."
  fi
}

[[ "$STOP" -eq 1 ]] && { stop_server; exit 0; }

[[ -f "$ROOT/index.html" ]] || { echo "error: index.html not found in $ROOT" >&2; exit 1; }

if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "already running (pid $(cat "$PIDFILE")). Use -s to stop it first." >&2
  exit 1
fi

# Pick a server: python3 is present on Amazon Linux 2023 and Ubuntu images.
if command -v python3 >/dev/null 2>&1; then
  SERVE=(python3 -m http.server "$PORT" --bind "$BIND" --directory "$ROOT")
elif command -v python >/dev/null 2>&1; then
  SERVE=(python -m SimpleHTTPServer "$PORT")
elif command -v busybox >/dev/null 2>&1; then
  SERVE=(busybox httpd -f -p "$BIND:$PORT" -h "$ROOT")
else
  echo "error: need python3, python or busybox to serve files." >&2
  echo "  Amazon Linux: sudo dnf install -y python3" >&2
  echo "  Ubuntu:       sudo apt-get install -y python3" >&2
  exit 1
fi

# Public address, if we are actually on EC2 (IMDSv2, falls back quietly).
public_url() {
  local token ip
  token=$(curl -s -m 1 -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
  if [[ -n "$token" ]]; then
    ip=$(curl -s -m 1 -H "X-aws-ec2-metadata-token: $token" \
      "http://169.254.169.254/latest/meta-data/public-ipv4" 2>/dev/null || true)
  fi
  [[ -z "${ip:-}" ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  echo "${ip:-localhost}"
}

IP="$(public_url)"
echo "SiliconBridge demo"
echo "  serving : $ROOT/index.html"
echo "  local   : http://localhost:$PORT/"
echo "  network : http://$IP:$PORT/"
echo "  reminder: allow TCP $PORT in the EC2 security group"
echo

if [[ "$DAEMON" -eq 1 ]]; then
  nohup "${SERVE[@]}" >"$LOGFILE" 2>&1 &
  echo $! >"$PIDFILE"
  echo "running in background (pid $(cat "$PIDFILE")), logging to $LOGFILE"
  echo "stop with: $0 -s"
else
  echo "press Ctrl-C to stop"
  exec "${SERVE[@]}"
fi
