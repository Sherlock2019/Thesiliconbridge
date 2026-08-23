#!/usr/bin/env bash
#
# start.sh — expose index.html on this host's public IP.
#
#   ./start.sh              serve on port 8081, in the background
#   ./start.sh -f           run in the foreground instead (Ctrl-C to stop)
#   ./start.sh -p 9000      use a different port
#   ./start.sh -b           also start automatically on reboot (systemd)
#   ./start.sh -s           stop the server
#   ./start.sh -S           status
#
# Port 8081 is unprivileged, so no sudo is needed and it does not collide with
# an nginx/apache already on port 80.
#
# Remember to allow the port inbound in the EC2 security group.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIDFILE="$ROOT/.server.pid"
LOGFILE="$ROOT/server.log"
SERVICE="siliconbridge"
PORT=8081
FOREGROUND=0
BOOT=0

# ---------------------------------------------------------------- helpers ---

running_pid() {
  local pid
  [[ -f "$PIDFILE" ]] || return 1
  pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  [[ -n "$pid" && -d "/proc/$pid" ]] || return 1
  echo "$pid"
}

# Note: no `... | grep -q` pipelines below. Under `set -o pipefail`, grep -q
# exits on the first match and the upstream command dies with SIGPIPE, which
# makes the whole pipeline report failure. Capture output and test it instead.
port_busy() {
  local p="$1" out=""
  if command -v ss >/dev/null 2>&1; then
    out="$(ss -lntH "sport = :$p" 2>/dev/null || true)"
  elif command -v netstat >/dev/null 2>&1; then
    out="$(netstat -lnt 2>/dev/null | awk -v p=":$p" '$4 ~ p"$" {print}' || true)"
  fi
  [[ -n "$out" ]]
}

unit_installed() {
  [[ -f "/etc/systemd/system/$SERVICE.service" ]]
}

port_holder() {
  command -v ss >/dev/null 2>&1 || return 0
  ss -lptnH "sport = :$1" 2>/dev/null |
    grep -oE 'users:\(\("[^"]+"' | grep -oE '"[^"]+"' | tr -d '"' | sort -u | head -3 | paste -sd, -
}

public_ip() {
  local tok ip
  tok=$(curl -s --connect-timeout 1 -m 2 -X PUT \
        "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
  [[ -n "$tok" ]] && ip=$(curl -s --connect-timeout 1 -m 2 \
        -H "X-aws-ec2-metadata-token: $tok" \
        "http://169.254.169.254/latest/meta-data/public-ipv4" 2>/dev/null || true)
  [[ -z "${ip:-}" ]] && ip=$(curl -s --connect-timeout 2 -m 4 \
        https://checkip.amazonaws.com 2>/dev/null | tr -d '\r\n' || true)
  [[ -z "${ip:-}" ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  echo "${ip:-127.0.0.1}"
}

stop_server() {
  local pid stopped=0
  if pid="$(running_pid)"; then
    kill "$pid" 2>/dev/null || sudo kill "$pid" 2>/dev/null || true
    stopped=1
  fi
  rm -f "$PIDFILE" 2>/dev/null || true
  if command -v systemctl >/dev/null 2>&1 && unit_installed; then
    if [[ "$(systemctl is-active "$SERVICE" 2>/dev/null || true)" == "active" ]]; then
      sudo systemctl stop "$SERVICE" 2>/dev/null || true
      stopped=1
    fi
  fi
  [[ "$stopped" -eq 1 ]] && echo "stopped." || echo "not running."
}

install_boot_unit() {
  command -v systemctl >/dev/null 2>&1 || { echo "note: no systemd here, skipping -b." >&2; return 0; }
  echo "installing systemd unit '$SERVICE' (needs sudo)..."
  sudo tee "/etc/systemd/system/$SERVICE.service" >/dev/null <<EOF
[Unit]
Description=SiliconBridge demo site
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$(id -un)
WorkingDirectory=$ROOT
ExecStart=$(command -v python3) -m http.server $PORT --bind 0.0.0.0 --directory $ROOT
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable "$SERVICE" >/dev/null 2>&1 || true
  sudo systemctl restart "$SERVICE"
  sleep 1
}

# ------------------------------------------------------------------- args ---

while getopts ":p:fbsSh" opt; do
  case "$opt" in
    p) PORT="$OPTARG" ;;
    f) FOREGROUND=1 ;;
    b) BOOT=1 ;;
    s) stop_server; exit 0 ;;
    S) if pid="$(running_pid)"; then
         echo "running (pid $pid) — http://$(public_ip):$PORT/"
       elif command -v systemctl >/dev/null 2>&1 && unit_installed &&
            [[ "$(systemctl is-active "$SERVICE" 2>/dev/null || true)" == "active" ]]; then
         echo "running under systemd ('$SERVICE') — http://$(public_ip):$PORT/"
       else
         echo "not running."
       fi
       exit 0 ;;
    h) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: $0 [-p PORT] [-f] [-b] [-s] [-S]" >&2; exit 2 ;;
  esac
done

[[ -f "$ROOT/index.html" ]] || { echo "error: index.html not found in $ROOT" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || {
  echo "error: python3 not found. Install it: sudo apt-get install -y python3" >&2
  exit 1
}

if [[ "$PORT" -lt 1024 && "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "note: port $PORT needs root; re-running with sudo..."
  exec sudo -- "$0" "$@"
fi

# Already ours? Take it down first, so re-running the script is always safe
# rather than colliding with the copy it started last time.
if pid="$(running_pid)"; then
  echo "restarting the server already running as pid $pid..."
  kill "$pid" 2>/dev/null || true
  rm -f "$PIDFILE"
  sleep 1
elif command -v systemctl >/dev/null 2>&1 && unit_installed &&
     [[ "$(systemctl is-active "$SERVICE" 2>/dev/null || true)" == "active" ]]; then
  if [[ "$BOOT" -eq 1 ]]; then
    : # install_boot_unit restarts it anyway
  else
    echo "stopping the systemd-managed server first ('$SERVICE')..."
    sudo systemctl stop "$SERVICE" 2>/dev/null || true
    sleep 1
  fi
fi

if port_busy "$PORT"; then
  HOLDER="$(port_holder "$PORT" || true)"
  echo "error: port $PORT is already in use${HOLDER:+ by: $HOLDER}." >&2
  echo "  inspect it : sudo ss -lptn 'sport = :$PORT'" >&2
  echo "  other port : $0 -p 9000" >&2
  exit 1
fi

# ------------------------------------------------------------------ serve ---

IP="$(public_ip)"
URL="http://$IP:$PORT/"
[[ "$PORT" -eq 80 ]] && URL="http://$IP/"

if [[ "$BOOT" -eq 1 ]]; then
  install_boot_unit
  CODE=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null || echo 000)
  echo
  echo "SiliconBridge is live"
  echo "  $URL"
  echo "  local check : HTTP $CODE"
  echo "  boot        : enabled (systemd unit '$SERVICE')"
  echo "  stop        : $0 -s"
  echo
  echo "  allow TCP $PORT inbound in the EC2 security group."
  exit 0
fi

if [[ "$FOREGROUND" -eq 1 ]]; then
  echo "SiliconBridge — serving $ROOT/index.html"
  echo "  $URL"
  echo "  allow TCP $PORT inbound in the EC2 security group"
  echo "  Ctrl-C to stop"
  echo
  exec python3 -m http.server "$PORT" --bind 0.0.0.0 --directory "$ROOT"
fi

# Default: background, detached from the SSH session.
nohup python3 -m http.server "$PORT" --bind 0.0.0.0 --directory "$ROOT" \
  >"$LOGFILE" 2>&1 < /dev/null &
echo $! >"$PIDFILE"
sleep 1

if ! running_pid >/dev/null; then
  echo "error: server failed to start — last lines of $LOGFILE:" >&2
  tail -5 "$LOGFILE" >&2
  rm -f "$PIDFILE"
  exit 1
fi

CODE=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null || echo 000)

echo "SiliconBridge is live"
echo "  $URL"
echo "  local check : HTTP $CODE"
echo "  pid         : $(cat "$PIDFILE")   (survives logout)"
echo "  logs        : $LOGFILE"
echo "  stop        : $0 -s     status: $0 -S"
echo "  on reboot   : $0 -b     (installs a systemd unit)"
echo
echo "  allow TCP $PORT inbound in the EC2 security group."
