#!/bin/bash2
set -euo pipefail

SUB_URL="${1:-}"
SOCKS_PORT="${2:-1080}"
UPDATE_TIME="${3:-04:30:00}"

if [ -z "$SUB_URL" ]; then
  echo "Usage:"
  echo "  sudo bash install-hynet-pi.sh 'https://hynet.cloud/s/YOUR_LINK' [SOCKS_PORT] [UPDATE_TIME]"
  echo
  echo "Example:"
  echo "  sudo bash install-hynet-pi.sh 'https://hynet.cloud/s/xxxxx' 1080 04:30:00"
  exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root:"
  echo "  sudo bash install-hynet-pi.sh 'https://hynet.cloud/s/xxxxx'"
  exit 1
fi

echo "=== HYNET Raspberry Pi installer ==="
echo "Subscription: $SUB_URL"
echo "SOCKS port:   $SOCKS_PORT"
echo "Update time:  $UPDATE_TIME"
echo

apt update
apt install -y curl tar python3 ca-certificates systemd

mkdir -p /etc/sing-box
mkdir -p /var/backups/sing-box

if [ -f /etc/sing-box/config.json ]; then
  cp /etc/sing-box/config.json "/var/backups/sing-box/config.backup.$(date +%Y%m%d-%H%M%S).json"
fi

ARCH="$(uname -m)"

case "$ARCH" in
  aarch64|arm64)
    SING_ARCH="arm64"
    ;;
  armv7l|armv7)
    SING_ARCH="armv7"
    ;;
  x86_64|amd64)
    SING_ARCH="amd64"
    ;;
  *)
    echo "Unsupported architecture: $ARCH"
    exit 1
    ;;
esac

echo "Detected architecture: $ARCH -> linux-$SING_ARCH"

VERSION="$(curl -s https://api.github.com/repos/SagerNet/sing-box/releases/latest | grep tag_name | cut -d '"' -f4 | sed 's/^v//')"

if [ -z "$VERSION" ]; then
  echo "Cannot detect latest sing-box version"
  exit 1
fi

echo "Installing sing-box $VERSION"

cd /tmp
rm -rf "sing-box-${VERSION}-linux-${SING_ARCH}" sing-box.tar.gz

curl -L -o sing-box.tar.gz "https://github.com/SagerNet/sing-box/releases/download/v${VERSION}/sing-box-${VERSION}-linux-${SING_ARCH}.tar.gz"
tar -xzf sing-box.tar.gz
install -m 755 "sing-box-${VERSION}-linux-${SING_ARCH}/sing-box" /usr/local/bin/sing-box

/usr/local/bin/sing-box version

cat > /usr/local/bin/update-hynet-singbox.py <<PY
#!/usr/bin/env python3
import base64
import json
import subprocess
import sys
import urllib.parse
import urllib.request

SUB_URL = "${SUB_URL}"
CONFIG_PATH = "/etc/sing-box/config.json"

LISTEN_IP = "0.0.0.0"
LISTEN_PORT = ${SOCKS_PORT}

TEST_URL = "https://www.gstatic.com/generate_204"


def load_subscription(url):
    raw = urllib.request.urlopen(url, timeout=30).read().strip()
    decoded = base64.b64decode(raw + b"=" * (-len(raw) % 4)).decode("utf-8", errors="ignore")
    return [line.strip() for line in decoded.splitlines() if line.strip()]


def parse_vless(link, index):
    parsed = urllib.parse.urlparse(link)
    query = urllib.parse.parse_qs(parsed.query)

    if parsed.scheme != "vless":
        return None

    if query.get("security", [""])[0] != "reality":
        return None

    if query.get("type", [""])[0] != "tcp":
        return None

    if query.get("flow", [""])[0] != "xtls-rprx-vision":
        return None

    server = parsed.hostname
    port = parsed.port
    uuid = parsed.username

    if not server or not port or not uuid:
        return None

    public_key = query.get("pbk", [""])[0]
    short_id = query.get("sid", [""])[0]
    server_name = query.get("sni", [""])[0]
    fingerprint = query.get("fp", ["chrome"])[0] or "chrome"

    if not public_key or not server_name:
        return None

    tag = f"hynet-{index}-{server.replace('.', '-')}"

    return {
        "type": "vless",
        "tag": tag,
        "server": server,
        "server_port": port,
        "uuid": uuid,
        "flow": "xtls-rprx-vision",
        "tls": {
            "enabled": True,
            "server_name": server_name,
            "utls": {
                "enabled": True,
                "fingerprint": fingerprint
            },
            "reality": {
                "enabled": True,
                "public_key": public_key,
                "short_id": short_id
            }
        }
    }


def main():
    links = load_subscription(SUB_URL)

    outbounds = []
    for i, link in enumerate(links, start=1):
        outbound = parse_vless(link, i)
        if outbound:
            outbounds.append(outbound)

    if not outbounds:
        print("No VLESS Reality TCP servers found", file=sys.stderr)
        sys.exit(1)

    tags = [o["tag"] for o in outbounds]

    config = {
        "log": {
            "level": "info"
        },
        "inbounds": [
            {
                "type": "socks",
                "tag": "socks-in",
                "listen": LISTEN_IP,
                "listen_port": LISTEN_PORT
            }
        ],
        "outbounds": [
            {
                "type": "selector",
                "tag": "proxy",
                "outbounds": ["auto"] + tags,
                "default": "auto"
            },
            {
                "type": "urltest",
                "tag": "auto",
                "outbounds": tags,
                "url": TEST_URL,
                "interval": "10m",
                "tolerance": 50
            },
            *outbounds,
            {
                "type": "direct",
                "tag": "direct"
            }
        ],
        "route": {
            "final": "proxy"
        }
    }

    tmp_path = CONFIG_PATH + ".tmp"

    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(config, f, indent=2, ensure_ascii=False)

    subprocess.run(["/usr/local/bin/sing-box", "check", "-c", tmp_path], check=True)
    subprocess.run(["cp", tmp_path, CONFIG_PATH], check=True)

    print(f"OK: generated {len(outbounds)} VLESS Reality TCP servers")


if __name__ == "__main__":
    main()
PY

chmod +x /usr/local/bin/update-hynet-singbox.py

cat > /usr/local/bin/update-hynet-and-restart.sh <<'SH'
#!/bin/bash
set -euo pipefail

BACKUP="/var/backups/sing-box/config.backup.$(date +%Y%m%d-%H%M%S).json"

if [ -f /etc/sing-box/config.json ]; then
  cp /etc/sing-box/config.json "$BACKUP"
fi

/usr/local/bin/update-hynet-singbox.py
/usr/local/bin/sing-box check -c /etc/sing-box/config.json

if systemctl list-unit-files | grep -q '^sing-box.service'; then
  systemctl restart sing-box
fi

sleep 2

if systemctl is-enabled sing-box >/dev/null 2>&1; then
  systemctl is-active --quiet sing-box
fi

echo "OK: HYNET subscription updated"
SH

chmod +x /usr/local/bin/update-hynet-and-restart.sh

/usr/local/bin/update-hynet-singbox.py

cat > /etc/systemd/system/sing-box.service <<'SERVICE'
[Unit]
Description=sing-box service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
SERVICE

cat > /etc/systemd/system/hynet-update.service <<'SERVICE'
[Unit]
Description=Update HYNET sing-box config

[Service]
Type=oneshot
ExecStart=/usr/local/bin/update-hynet-and-restart.sh
SERVICE

cat > /etc/systemd/system/hynet-update.timer <<TIMER
[Unit]
Description=Run HYNET update daily

[Timer]
OnCalendar=*-*-* ${UPDATE_TIME}
Persistent=true

[Install]
WantedBy=timers.target
TIMER

systemctl daemon-reload
systemctl enable sing-box
systemctl restart sing-box
systemctl enable --now hynet-update.timer

systemctl stop redsocks >/dev/null 2>&1 || true
systemctl disable redsocks >/dev/null 2>&1 || true

if command -v nft >/dev/null 2>&1; then
  nft delete table ip nat >/dev/null 2>&1 || true
  nft list ruleset > /etc/nftables.conf 2>/dev/null || true
fi

sleep 2

echo
echo "=== Status ==="
systemctl --no-pager --full status sing-box | sed -n '1,12p'
echo
systemctl list-timers --all | grep hynet || true
echo
ss -lntp | grep ":${SOCKS_PORT}" || true
echo
echo "Testing SOCKS..."
curl --max-time 20 --socks5 "127.0.0.1:${SOCKS_PORT}" https://api.ipify.org || true
echo
echo
echo "=== Done ==="
echo "SOCKS5 proxy is listening on:"
echo "  RaspberryPi_IP:${SOCKS_PORT}"
echo
echo "On Keenetic create Proxy Client:"
echo "  Type: SOCKS5"
echo "  Server: this Raspberry Pi IP"
echo "  Port: ${SOCKS_PORT}"
echo
echo "Important:"
echo "  Add separate Keenetic rule for this Raspberry Pi to use provider directly, not HYNET, to avoid loop."
echo "  For Russian domains direct via provider use Keenetic DNS routes:"
echo "    ru"
echo "    su"
echo "    xn--p1ai"