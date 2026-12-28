#!/bin/sh
set -e

# --- Variables ---
PROXY_HOST="host.docker.internal"
PROXY_PORT="10808"
# Same names as the native scenarios, so one setting reads the same everywhere.
EXPECTED_COUNTRY=${CLAUDE_EXPECTED_COUNTRY:-DE}
RECHECK_SECONDS=${CLAUDE_COUNTRY_RECHECK_SECONDS:-120}
TIMEZONE=${CLAUDE_TIMEZONE:-Europe/Berlin}

# The image carries a default timezone; honour the one asked for at run time so
# the clock matches the country the proxy exits in without a rebuild.
ln -snf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime 2>/dev/null || true
echo "$TIMEZONE" > /etc/timezone 2>/dev/null || true
export TZ="$TIMEZONE"

# --- 1. Check permissions (requires root) ---
if ! ip link add dummy0 type dummy >/dev/null 2>&1; then
    echo "❌ Error: Container was not run with '--cap-add=NET_ADMIN' permission."
    exit 1
fi
ip link del dummy0 >/dev/null 2>&1 || true

# --- 2. Activate Kill Switch (requires root) ---
PROXY_IP=$(getent ahostsv4 $PROXY_HOST 2>/dev/null | awk 'NR==1{print $1}')
[ -z "$PROXY_IP" ] && PROXY_IP=$(getent hosts $PROXY_HOST | awk '{ print $1 }')
if [ -z "$PROXY_IP" ]; then
    echo "❌ Error: Could not resolve IP for $PROXY_HOST."
    exit 1
fi
iptables -F OUTPUT
# Privoxy lives on 127.0.0.1. The rest of loopback carries Docker's embedded
# resolver on 127.0.0.11, which forwards queries out of the container in the
# clear, so it is rejected along with the port 53 rules that used to let any
# lookup leave. Nothing here needs local DNS: privoxy reaches the proxy by
# address and resolves names at the far end.
iptables -A OUTPUT -o lo -d 127.0.0.1 -j ACCEPT
iptables -A OUTPUT -o lo -j REJECT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -d $PROXY_IP -p tcp --dport $PROXY_PORT -j ACCEPT
iptables -P OUTPUT DROP

# Filtering v4 alone is worth nothing on a host that hands the container v6.
if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -F OUTPUT 2>/dev/null || true
    ip6tables -A OUTPUT -o lo -d ::1 -j ACCEPT 2>/dev/null || true
    ip6tables -P OUTPUT DROP 2>/dev/null || true
fi

# --- 4. Verify where the proxy leaves the network ---
# Over HTTPS: on plain HTTP anything along the path could answer with the
# expected country and walk straight through this check.
proxy_exit_country() {
    # Query the proxy's egress through HTTPS only, including the fallback APIs.
    python3 - "socks5h://${PROXY_IP}:${PROXY_PORT}" <<'COUNTRY_PY'
import json
import os
import re
import subprocess
import sys
from urllib.parse import quote

providers = [
    ("https://ipinfo.io/country", None),
    ("https://ipwho.is/?fields=success,country_code", "country_code"),
    ("https://api.country.is/", "country"),
    ("https://ipapi.co/country/", None),
]
key = os.environ.get("CLAUDE_IP_API_KEY")
if key:
    providers.append(("https://pro.ip-api.com/json/?fields=status,countryCode", "countryCode"))

curl = ["curl", "-q", "--noproxy", "", "--proxy", sys.argv[1], "--proto", "=https",
        "--silent", "--fail", "--connect-timeout", "4", "--max-time", "5"]
for url, field in providers:
    config = None
    if field == "countryCode":
        config = f'url = "{url}&key={quote(key, safe="")}"\n'
    arguments = ["--config", "-"] if config else [url]
    try:
        response = subprocess.run(curl + arguments, input=config, text=True,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  check=True, timeout=7).stdout
        if field:
            data = json.loads(response)
            if not isinstance(data, dict):
                continue
            if field == "country_code" and data.get("success") is not True:
                continue
            if field == "countryCode" and data.get("status") != "success":
                continue
            country = data.get(field)
        else:
            country = response.strip()
        if isinstance(country, str) and re.fullmatch(r"[A-Z]{2}", country):
            print(country)
            break
    except (OSError, ValueError, subprocess.SubprocessError):
        continue
COUNTRY_PY
}

COUNTRY_CODE=$(proxy_exit_country)
if [ "$COUNTRY_CODE" != "$EXPECTED_COUNTRY" ]; then
    echo "❌ Error: the proxy exit IP is in '${COUNTRY_CODE:-unknown}', expected '$EXPECTED_COUNTRY'."
    echo "   Switch the proxy to a $EXPECTED_COUNTRY endpoint, or set CLAUDE_EXPECTED_COUNTRY."
    exit 1
fi

# --- 5. Start Privoxy (SOCKS5 to HTTP Translator) ---
echo "listen-address 127.0.0.1:8118" > /etc/privoxy/config
# forward-socks5t ensures DNS requests are also tunneled securely
echo "forward-socks5t / $PROXY_IP:$PROXY_PORT ." >> /etc/privoxy/config
privoxy /etc/privoxy/config

# --- 6. Setup user and drop privileges ---
USER_ID=${HOST_UID:-1000}
GROUP_ID=${HOST_GID:-1000}

if ! getent group $GROUP_ID > /dev/null; then
    addgroup --gid $GROUP_ID claude-group >/dev/null 2>&1
fi
GROUP_NAME=$(getent group $GROUP_ID | cut -d: -f1)

mkdir -p /home/claude-user
if ! getent passwd $USER_ID > /dev/null; then
    adduser \
        --uid $USER_ID \
        --ingroup $GROUP_NAME \
        --home /home/claude-user \
        --shell /bin/sh \
        --no-create-home \
        --disabled-password \
        --gecos "" \
        claude-user >/dev/null 2>&1
fi

chown $USER_ID:$GROUP_ID /home/claude-user
chown -R $USER_ID:$GROUP_ID /app

# --- 7. Set HTTP_PROXY targeting the internal Privoxy ---
export HTTP_PROXY="http://127.0.0.1:8118"
export HTTPS_PROXY="http://127.0.0.1:8118"
export http_proxy="http://127.0.0.1:8118"
export https_proxy="http://127.0.0.1:8118"

# --- 8. Set working directory to the host project path (mounted 1:1) ---
if [ -n "$HOST_PWD" ]; then
    cd "$HOST_PWD"
    # Project venvs contain absolute paths; the 1:1 mount keeps them valid.
    # If one exists, put it on PATH so python/pip resolve to it automatically.
    if [ -x "$HOST_PWD/.venv/bin/python" ]; then
        export VIRTUAL_ENV="$HOST_PWD/.venv"
        export PATH="$VIRTUAL_ENV/bin:$PATH"
    fi
fi

# --- 9. Keep watching where the exit lands ---
# A check at startup only proves where the first packet went; nodes rotate
# under a live session. A lookup that fails to answer is not treated as a move,
# only a valid and different country is - and then everything is cut, including
# the connections already open.
(
    while sleep "$RECHECK_SECONDS"; do
        CURRENT_COUNTRY=$(proxy_exit_country)
        if echo "$CURRENT_COUNTRY" | grep -qE '^[A-Z]{2}$' && [ "$CURRENT_COUNTRY" != "$EXPECTED_COUNTRY" ]; then
            echo "❌ Error: the proxy exit IP moved to '$CURRENT_COUNTRY'. Cutting the tunnel." >&2
            iptables -I OUTPUT 1 -j REJECT
            kill 1 2>/dev/null
            exit 0
        fi
    done
) &

# --- 10. Run main command ---
unset CLAUDE_IP_API_KEY
exec gosu claude-user "$@"
