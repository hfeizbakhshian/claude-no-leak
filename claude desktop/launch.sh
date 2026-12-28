#!/usr/bin/env bash
set -euo pipefail

die() { printf 'Claude Desktop: %s\n' "$*" >&2; exit 1; }

# The same process that verifies the namespace starts Electron.
if [[ ${1:-} == --inside ]]; then
    shift
    /usr/bin/python3 - "$1" <<'PY'
import os
import socket
import sys

if os.readlink("/proc/self/ns/net") == sys.argv[1] or socket.if_nameindex() != [(1, "lo")]:
    sys.exit("Claude Desktop: private network namespace verification failed.")
PY
    shift
    /usr/bin/python3 "${BASH_SOURCE[0]%/*}/proxy_bridge.py" relay \
        /run/claude-desktop-bridge/proxy.sock 18118 </dev/null &
    relay_pid=$!
    trap 'kill "$relay_pid" 2>/dev/null || true' EXIT
    proxy=http://127.0.0.1:18118
    export HTTPS_PROXY="$proxy" HTTP_PROXY="$proxy" https_proxy="$proxy" http_proxy="$proxy"
    for _ in {1..50}; do
        if (exec 3<>/dev/tcp/127.0.0.1/18118) 2>/dev/null; then break; fi
        kill -0 "$relay_pid" 2>/dev/null || die 'The relay did not start.'
        sleep 0.1
    done
    /usr/bin/curl -q --silent --show-error --noproxy '' --proxy "$proxy" \
        --connect-timeout 5 --max-time 15 \
        --output /dev/null https://claude.ai/ || die 'Could not reach claude.ai through the private proxy.'
    if [[ $1 == --check ]]; then
        printf 'Private namespace and HTTPS through the proxy verified.\n'
        exit 0
    fi
    bus_socket="$XDG_RUNTIME_DIR/claude-dbus"
    /usr/bin/dbus-daemon --nofork --nopidfile \
        --config-file="${BASH_SOURCE[0]%/*}/private-dbus.conf" \
        --address="unix:path=$bus_socket" </dev/null &
    bus_pid=$!
    for _ in {1..50}; do
        [[ -S $bus_socket ]] && break
        kill -0 "$bus_pid" 2>/dev/null || die 'The private D-Bus stopped during startup.'
        sleep 0.1
    done
    [[ -S $bus_socket ]] || die 'The private D-Bus did not start.'
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$bus_socket"
    export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
    if [[ -n ${WAYLAND_DISPLAY:-} && ${CLAUDE_DESKTOP_RAW_LOGS:-0} != 1 ]]; then
        # Electron can emit this GTK assertion while the window loads normally.
        exec 2> >(/usr/bin/sed -u '/^\[[0-9][0-9]*:[^]]*:ERROR:content\/browser\/browser_main_loop\.cc:[0-9][0-9]*\] Gtk: gtk_widget_get_scale_factor: assertion '\''GTK_IS_WIDGET (widget)'\'' failed$/d' >&2)
    fi
    exec "$CLAUDE_DESKTOP_BINARY" "--proxy-server=$proxy" \
        --proxy-bypass-list='<-loopback>'
fi

mode=${1:-launch}
if [[ $mode == --download ]]; then
    [[ $# -eq 2 ]] || die 'Usage: bash launch.sh --download /path/to/claude-desktop.deb'
else
    [[ $# -le 1 && ( $mode == launch || $mode == --check ) ]] ||
        die 'Usage: bash launch.sh [--check | --download /path/to/claude-desktop.deb]'
fi
[[ $(id -u) != 0 ]] || die 'Run as your regular desktop user.'
for tool in curl python3; do
    command -v "$tool" >/dev/null || die "Missing dependency: $tool"
done

port=${CLAUDE_SOCKS_PORT:-10808}
country=${CLAUDE_EXPECTED_COUNTRY:-DE}
interval=${CLAUDE_COUNTRY_RECHECK_SECONDS:-120}
timezone=${CLAUDE_TIMEZONE:-Europe/Berlin}
[[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || die 'Invalid CLAUDE_SOCKS_PORT.'
[[ $country =~ ^[A-Z]{2}$ ]] || die 'CLAUDE_EXPECTED_COUNTRY must be a two-letter uppercase code.'
[[ $interval =~ ^[1-9][0-9]{0,8}$ ]] || die 'Invalid CLAUDE_COUNTRY_RECHECK_SECONDS.'
[[ ${CLAUDE_SOCKS_HOST:-127.0.0.1} == 127.0.0.1 ]] || die 'The SOCKS proxy must be on 127.0.0.1.'

proxy_curl=(/usr/bin/curl -q --noproxy '' --proxy "socks5h://127.0.0.1:$port"
    --connect-timeout 5 --max-time 15 --proto '=https' --fail --silent)
proxy_country() {
    # Query the proxy's egress through HTTPS only, including the fallback APIs.
    python3 - "socks5h://127.0.0.1:$port" <<'COUNTRY_PY'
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

exit_country=$(proxy_country)
[[ $exit_country == "$country" ]] ||
    die "Proxy on 127.0.0.1:$port reports '${exit_country:-unknown}', expected '$country'."

if [[ $mode == --download ]]; then
    destination=$2
    [[ ! -e $destination && ! -L $destination ]] || die "Destination already exists: $destination"
    download=$(mktemp -d -- "$(dirname -- "$destination")/.claude-download.XXXXXXXX")
    trap 'rm -rf -- "$download"' EXIT
    arch=$(dpkg --print-architecture)
    [[ $arch == amd64 || $arch == arm64 ]] || die "Unsupported package architecture: $arch"
    repo=https://downloads.claude.ai/claude-desktop/apt/stable
    dist="$repo/dists/stable"
    index="main/binary-$arch/Packages"
    "${proxy_curl[@]}" -o "$download/key.asc" https://downloads.claude.ai/claude-desktop/key.asc
    mkdir -m 700 -- "$download/gnupg"
    fingerprint=$(gpg --homedir "$download/gnupg" --batch --with-colons --show-keys "$download/key.asc" |
        awk -F: '$1 == "fpr" {print $10}')
    [[ $fingerprint == 31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE ]] ||
        die 'Anthropic signing key fingerprint mismatch.'
    gpg --homedir "$download/gnupg" --batch --dearmor -o "$download/key.gpg" "$download/key.asc"
    "${proxy_curl[@]}" -o "$download/Release" "$dist/Release"
    "${proxy_curl[@]}" -o "$download/Release.gpg" "$dist/Release.gpg"
    gpgv --keyring "$download/key.gpg" "$download/Release.gpg" "$download/Release"
    "${proxy_curl[@]}" -o "$download/Packages" "$dist/$index"
    index_hash=$(awk -v path="$index" '
        $1 == "SHA256:" {hash=1; next} /^[A-Za-z]/ {hash=0}
        hash && $3 == path {print $1; exit}' "$download/Release")
    [[ $index_hash =~ ^[0-9a-f]{64}$ ]] || die 'Signed package index checksum missing.'
    printf '%s  %s\n' "$index_hash" "$download/Packages" | sha256sum --check
    package_info=$(awk -v RS='' -F '\n' '
        {filename=""; hash=""}
        {for (i=1; i<=NF; i++) {
            if ($i ~ /^Filename: pool\/main\/c\/claude-desktop\/claude-desktop_/) filename=substr($i,11)
            if ($i ~ /^SHA256: /) hash=substr($i,9)
        }}
        filename && hash {print filename, hash}' "$download/Packages" | sort -V | tail -n 1)
    read -r package package_hash <<< "$package_info"
    [[ $package =~ ^pool/main/c/claude-desktop/claude-desktop_[a-zA-Z0-9._+~-]+\.deb$ &&
       $package_hash =~ ^[0-9a-f]{64}$ ]] || die 'Verified index has no Claude Desktop package.'
    "${proxy_curl[@]}" --max-time 300 --show-error -o "$download/package.deb" "$repo/$package"
    printf '%s  %s\n' "$package_hash" "$download/package.deb" | sha256sum --check
    ln -- "$download/package.deb" "$destination"
    printf 'Verified Claude Desktop package saved to %s\n' "$destination"
    exit 0
fi

for tool in dbus-daemon sudo systemctl systemd-run flock; do
    command -v "$tool" >/dev/null || die "Missing dependency: $tool"
done

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
binary=${CLAUDE_DESKTOP_BINARY:-/usr/bin/claude-desktop}
browser=${CLAUDE_DESKTOP_BROWSER:-}
if [[ -z $browser && -x /usr/bin/google-chrome-stable ]]; then browser=/usr/bin/google-chrome-stable; fi
if [[ $mode == launch ]]; then
    [[ $binary == /* && -x $binary ]] ||
        die 'Install the official Claude Desktop package or set CLAUDE_DESKTOP_BINARY to its executable.'
    [[ -z $browser || ( $browser == /* && -x $browser ) ]] ||
        die 'CLAUDE_DESKTOP_BROWSER must point to a native Chromium-based browser executable.'
fi

profile=${XDG_STATE_HOME:-$HOME/.local/state}/claude-desktop-proxy
mkdir -p -m 700 -- "$profile"
exec 9>"$profile/lock"
flock -n 9 || die 'This protected desktop session is already running.'

uid=$(id -u)
gid=$(id -g)
runtime=/run/user/$uid
service=(--property=PrivateNetwork=yes --property=PrivateTmp=yes --property=NoNewPrivileges=yes
    --property=KillMode=mixed --property=TimeoutStopSec=5s
    --property='InaccessiblePaths=-/run/dbus -/run/systemd/private -/run/systemd/resolve -/run/nscd'
    "--property=TemporaryFileSystem=$runtime:uid=$uid,gid=$gid,mode=0700")
session_env=(
    "--setenv=TZ=$timezone" "--setenv=XDG_RUNTIME_DIR=$runtime" "--setenv=XDG_CONFIG_HOME=$profile/config"
    "--setenv=XDG_CACHE_HOME=$profile/cache" "--setenv=XDG_DATA_HOME=$profile/data"
    "--setenv=CLAUDE_DESKTOP_BINARY=$binary"
    "--setenv=CLAUDE_DESKTOP_RAW_LOGS=${CLAUDE_DESKTOP_RAW_LOGS:-0}"
    "--setenv=CLAUDE_DESKTOP_BROWSER=$browser" "--setenv=CLAUDE_DESKTOP_BROWSER_PROFILE=$profile/browser"
    '--setenv=PATH=/run/claude-desktop-bridge/bin:/usr/local/bin:/usr/bin:/bin'
    '--setenv=BROWSER=/run/claude-desktop-bridge/bin/xdg-open')
if [[ $mode == launch ]]; then
    mkdir -p -- "$profile/data/applications"
    cat > "$profile/data/applications/claude-desktop-proxy-callback.desktop" <<'DESKTOP'
[Desktop Entry]
Name=Claude Desktop (protected callback)
Type=Application
Exec=/run/claude-desktop-bridge/bin/xdg-open %u
MimeType=x-scheme-handler/claude;
NoDisplay=true
DESKTOP
    if [[ ! -e $profile/data/applications/mimeapps.list ]]; then
        printf '[Default Applications]\nx-scheme-handler/claude=claude-desktop-proxy-callback.desktop;\n' \
            > "$profile/data/applications/mimeapps.list"
    fi
    wayland=${WAYLAND_DISPLAY:-}
    host_runtime=${XDG_RUNTIME_DIR:-$runtime}
    if [[ $wayland =~ ^wayland-[0-9]+$ && -S $host_runtime/$wayland ]]; then
        service+=("--property=BindReadOnlyPaths=$host_runtime/$wayland:$runtime/$wayland")
        session_env+=("--setenv=WAYLAND_DISPLAY=$wayland" '--setenv=XDG_SESSION_TYPE=wayland'
            '--setenv=ELECTRON_OZONE_PLATFORM_HINT=wayland')
    elif [[ ${DISPLAY:-} =~ ^:[0-9]+(\.[0-9]+)?$ ]]; then
        service+=(--property=BindReadOnlyPaths=/tmp/.X11-unix)
        session_env+=("--setenv=DISPLAY=$DISPLAY" "--setenv=XAUTHORITY=${XAUTHORITY:-$HOME/.Xauthority}")
    else
        die 'A local Wayland or X11 session is required.'
    fi
fi

sudo -v
work=$(mktemp -d /tmp/claude-desktop-run.XXXXXXXX)
unit="claude-desktop-proxy-$uid-${work##*.}.service"
bridge_pid=
watch_pid=
service_pid=
cleanup() {
    [[ -z $watch_pid ]] || kill "$watch_pid" 2>/dev/null || true
    if [[ -n $bridge_pid ]]; then
        kill "$bridge_pid" 2>/dev/null || true
        wait "$bridge_pid" 2>/dev/null || true
    fi
    if [[ -n $service_pid ]]; then
        sudo -n systemctl stop "$unit" 2>/dev/null || true
        wait "$service_pid" 2>/dev/null || true
    fi
    rm -f -- "$work/proxy.sock" "$work/bin/xdg-open"
    rmdir -- "$work/bin" "$work" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

mkdir -- "$work/bin"
ln -s -- "$here/xdg-open" "$work/bin/xdg-open"
/usr/bin/python3 "$here/proxy_bridge.py" host "$work/proxy.sock" "$port" 9>&- &
bridge_pid=$!
for _ in {1..50}; do
    [[ -S $work/proxy.sock ]] && break
    kill -0 "$bridge_pid" 2>/dev/null || die 'The proxy bridge stopped during startup.'
    sleep 0.1
done
[[ -S $work/proxy.sock ]] || die 'The proxy bridge did not start.'

host_namespace=$(readlink /proc/self/ns/net)
sudo -n systemd-run --quiet --wait --pipe --collect --unit="$unit" \
    --uid="$uid" --gid="$gid" --service-type=exec "${service[@]}" \
    "--property=BindReadOnlyPaths=$work:/run/claude-desktop-bridge" \
    "${session_env[@]}" /bin/bash "$here/launch.sh" --inside "$host_namespace" "$mode" </dev/null 9>&- &
service_pid=$!

(
    sleeper=
    trap '[[ -z $sleeper ]] || kill "$sleeper" 2>/dev/null || true; exit' TERM
    while true; do
        sleep "$interval" &
        sleeper=$!
        wait "$sleeper"
        sleeper=
        current=$(proxy_country)
        if [[ $current != "$country" ]]; then
            printf "Claude Desktop: proxy country is '%s', expected '%s'. Disconnecting.\n" \
                "${current:-unknown}" "$country" >&2
            kill "$bridge_pid" 2>/dev/null || true
            kill -TERM "$$"
            exit
        fi
    done
) 9>&- &
watch_pid=$!
wait "$service_pid"
