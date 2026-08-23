#!/usr/bin/env bash
#
# start.sh — expose index.html on this host's public IP.
#
#   sudo ./start.sh           serve on port 80  -> http://<public-ip>/
#   sudo ./start.sh -d        same, in the background
#   ./start.sh -p 8080        serve on another port (no root needed)
#   ./start.sh -s             stop a backgrounded server
#
# Remember to allow the port inbound in the EC2 security group.

set -euo pipefail

ORIG_ARGS=("$@")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIDFILE="$ROOT/.server.pid"
LOGFILE="$ROOT/server.log"
PORT=80
DAEMON=0

# A server started on port 80 runs as root, so stopping it may need sudo too.
stop_server() {
  local pid
  [[ -f "$PIDFILE" ]] || { echo "not running."; return 0; }
  pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  if [[ -z "$pid" || ! -d "/proc/$pid" ]]; then
    rm -f "$PIDFILE" 2>/dev/null || sudo rm -f "$PIDFILE" 2>/dev/null || true
    echo "not running."
    return 0
  fi
  if ! kill "$pid" 2>/dev/null; then
    if command -v sudo >/dev/null 2>&1 && sudo kill "$pid" 2>/dev/null; then
      : # stopped with elevated privileges
    else
      echo "could not stop pid $pid — try: sudo kill $pid" >&2
      return 1
    fi
  fi
  rm -f "$PIDFILE" 2>/dev/null || sudo rm -f "$PIDFILE" 2>/dev/null || true
  echo "stopped."
}

while getopts ":p:dsh" opt; do
  case "$opt" in
    p) PORT="$OPTARG" ;;
    d) DAEMON=1 ;;
    s) stop_server; exit 0 ;;
    h) sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: $0 [-p PORT] [-d] [-s]" >&2; exit 2 ;;
  esac
done

[[ -f "$ROOT/index.html" ]] || { echo "error: index.html not found in $ROOT" >&2; exit 1; }

# Ports below 1024 need root. Re-run ourselves under sudo rather than making
# the caller retype the command. After the exec we are root, so this cannot loop.
if [[ "$PORT" -lt 1024 && "${EUID:-$(id -u)}" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    echo "port $PORT needs root — re-running with sudo..."
    exec sudo -- "$0" "${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}"
  fi
  echo "error: port $PORT needs root and sudo is not available." >&2
  echo "       run as root, or pick an unprivileged port: $0 -p 8080" >&2
  exit 1
fi

if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "already running (pid $(cat "$PIDFILE")); stop it with: $0 -s" >&2
  exit 1
fi

# This host's public IP: EC2 metadata (v2, then v1), then a public lookup,
# then whatever the primary interface has. Every probe is time-capped so the
# script never stalls on a network that will not answer.
public_ip() {
  local tok ip
  tok=$(curl -s --connect-timeout 1 -m 2 -X PUT \
        "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
  [[ -n "$tok" ]] && ip=$(curl -s --connect-timeout 1 -m 2 \
        -H "X-aws-ec2-metadata-token: $tok" \
        "http://169.254.169.254/latest/meta-data/public-ipv4" 2>/dev/null || true)
  [[ -z "${ip:-}" ]] && ip=$(curl -s --connect-timeout 1 -m 2 \
        "http://169.254.169.254/latest/meta-data/public-ipv4" 2>/dev/null || true)
  [[ -z "${ip:-}" ]] && ip=$(curl -s --connect-timeout 2 -m 4 https://checkip.amazonaws.com 2>/dev/null | tr -d '\r\n' || true)
  [[ -z "${ip:-}" ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  echo "${ip:-127.0.0.1}"
}

command -v python3 >/dev/null 2>&1 || {
  echo "error: python3 not found. Install it: sudo apt-get install -y python3" >&2
  exit 1
}

IP="$(public_ip)"
URL="http://$IP"
[[ "$PORT" -ne 80 ]] && URL="$URL:$PORT"

echo "SiliconBridge — serving $ROOT/index.html"
echo "  $URL"
echo "  (allow TCP $PORT inbound in the EC2 security group)"
echo

if [[ "$DAEMON" -eq 1 ]]; then
  nohup python3 -m http.server "$PORT" --bind 0.0.0.0 --directory "$ROOT" \
    >"$LOGFILE" 2>&1 &
  echo $! >"$PIDFILE"
  sleep 1
  if kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    echo "running in background (pid $(cat "$PIDFILE")); stop with: $0 -s"
  else
    echo "failed to start — see $LOGFILE:" >&2
    tail -3 "$LOGFILE" >&2
    rm -f "$PIDFILE"
    exit 1
  fi
else
  echo "Ctrl-C to stop"
  exec python3 -m http.server "$PORT" --bind 0.0.0.0 --directory "$ROOT"
fi
