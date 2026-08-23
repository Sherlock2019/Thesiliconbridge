#!/usr/bin/env bash
#
# deploy.sh — serve index.html with nginx on port 80, permanently.
#
# Unlike start.sh (a foreground/background python server, good for a quick
# look), this survives reboots and SSH disconnects.
#
#   sudo ./deploy.sh            install nginx, publish the page, enable on boot
#   sudo ./deploy.sh -u         update the published page after a git pull
#   sudo ./deploy.sh -r         remove the site and restore the nginx default
#
# Afterwards the page is live at http://<public-ip>/
# Remember to allow TCP 80 inbound in the EC2 security group.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBROOT="/var/www/siliconbridge"
SITE_NAME="siliconbridge"
MODE="install"

while getopts ":urh" opt; do
  case "$opt" in
    u) MODE="update" ;;
    r) MODE="remove" ;;
    h) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: sudo $0 [-u] [-r]" >&2; exit 2 ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then exec sudo -- "$0" "$@"; fi
  echo "error: this needs root. Run: sudo $0" >&2
  exit 1
fi

[[ -f "$ROOT/index.html" ]] || { echo "error: index.html not found in $ROOT" >&2; exit 1; }

# --- package manager differences (Ubuntu/Debian vs Amazon Linux/RHEL) -------
if command -v apt-get >/dev/null 2>&1; then
  PKG_INSTALL=(apt-get install -y nginx)
  PKG_REFRESH=(apt-get update -qq)
  AVAIL_DIR="/etc/nginx/sites-available"
  ENABLED_DIR="/etc/nginx/sites-enabled"
elif command -v dnf >/dev/null 2>&1; then
  PKG_INSTALL=(dnf install -y nginx)
  PKG_REFRESH=(true)
  AVAIL_DIR="/etc/nginx/conf.d"
  ENABLED_DIR=""
elif command -v yum >/dev/null 2>&1; then
  PKG_INSTALL=(yum install -y nginx)
  PKG_REFRESH=(true)
  AVAIL_DIR="/etc/nginx/conf.d"
  ENABLED_DIR=""
else
  echo "error: no supported package manager (apt-get, dnf, yum)." >&2
  exit 1
fi

if [[ "$MODE" == "remove" ]]; then
  # Swap the config out and reload FIRST, then delete the files. Deleting the
  # web root while nginx still points at it makes it serve 500s until reload.
  if [[ -n "$ENABLED_DIR" ]]; then
    rm -f "$ENABLED_DIR/$SITE_NAME" "$AVAIL_DIR/$SITE_NAME"
    [[ -f "$AVAIL_DIR/default" ]] && ln -sf "$AVAIL_DIR/default" "$ENABLED_DIR/default"
  else
    rm -f "$AVAIL_DIR/$SITE_NAME.conf"
  fi
  if nginx -t 2>/dev/null; then
    systemctl reload nginx
    # reload is asynchronous: let the old workers retire before the root goes
    sleep 1
  fi
  rm -rf "$WEBROOT"
  echo "removed. nginx default site restored."
  exit 0
fi

if [[ "$MODE" == "update" ]]; then
  [[ -d "$WEBROOT" ]] || { echo "error: not deployed yet — run: sudo $0" >&2; exit 1; }
  install -m 0644 "$ROOT/index.html" "$WEBROOT/index.html"
  systemctl reload nginx
  echo "updated: $WEBROOT/index.html"
  exit 0
fi

# --- install ---------------------------------------------------------------
if ! command -v nginx >/dev/null 2>&1; then
  echo "installing nginx..."
  "${PKG_REFRESH[@]}"
  "${PKG_INSTALL[@]}"
fi

install -d -m 0755 "$WEBROOT"
install -m 0644 "$ROOT/index.html" "$WEBROOT/index.html"

CONF_BODY="server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    root $WEBROOT;
    index index.html;

    # single-page app: every path resolves to the one file
    location / {
        try_files \$uri \$uri/ /index.html;
    }

    # text/html is always gzipped by nginx; listing it warns about a duplicate
    gzip on;
    gzip_types text/css application/javascript image/svg+xml;
    gzip_min_length 1024;
}"

if [[ -n "$ENABLED_DIR" ]]; then
  echo "$CONF_BODY" > "$AVAIL_DIR/$SITE_NAME"
  # our server block is default_server; the packaged default would clash
  rm -f "$ENABLED_DIR/default"
  ln -sf "$AVAIL_DIR/$SITE_NAME" "$ENABLED_DIR/$SITE_NAME"
else
  echo "$CONF_BODY" > "$AVAIL_DIR/$SITE_NAME.conf"
  # Amazon Linux ships a default server block inside nginx.conf
  if grep -q "listen  *80 " /etc/nginx/nginx.conf 2>/dev/null; then
    echo "note: /etc/nginx/nginx.conf also defines a :80 server block;" >&2
    echo "      if nginx -t complains about a duplicate default_server," >&2
    echo "      comment that block out." >&2
  fi
fi

if ! nginx -t 2>/tmp/nginx-test.log; then
  echo "error: nginx config test failed:" >&2
  cat /tmp/nginx-test.log >&2
  exit 1
fi

systemctl enable nginx >/dev/null 2>&1 || true
# Reload rather than restart when nginx is already up: a restart drops
# in-flight connections, a reload does not.
if systemctl is-active --quiet nginx; then
  systemctl reload nginx
else
  systemctl start nginx
fi
sleep 1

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

CODE=$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null || echo 000)

echo
echo "deployed: $WEBROOT/index.html"
echo "  url    : http://$(public_ip)/"
echo "  local  : HTTP $CODE"
echo "  boot   : nginx enabled, survives reboot"
echo "  update : sudo $0 -u   (after a git pull)"
echo "  remove : sudo $0 -r"
echo
echo "  allow TCP 80 inbound in the EC2 security group."
