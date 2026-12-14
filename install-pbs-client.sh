#!/usr/bin/env bash
set -Eeuo pipefail

# Proxmox Backup Client installer for generic Linux distributions.
#
# Method selection:
#   apt    Debian bookworm/trixie: adds the Proxmox pbs-client repository and
#          installs the proxmox-backup-client package (signed apt repo).
#   static Any other distribution on x86_64: downloads the static
#          proxmox-backup-client-static .deb, verifies its SHA256 and installs
#          the binaries to INSTALL_DIR. Works without apt packages from Proxmox.
#
# Usage: sudo ./install-pbs-client-linux.sh [--method auto|apt|static] [--prefix DIR]
#   --method  default: auto (apt on Debian bookworm/trixie, otherwise static)
#   --prefix  static install directory (default /usr/local/bin)

REPO="https://download.proxmox.com/debian/pbs-client"
KEY_URL="https://enterprise.proxmox.com/debian"
METHOD="auto"
INSTALL_DIR="/usr/local/bin"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --method) METHOD="${2:-}"; shift 2 ;;
        --prefix) INSTALL_DIR="${2:-}"; shift 2 ;;
        -h|--help)
            sed -n '3,16p' "$0"; exit 0 ;;
        *) echo "ERROR: Unknown option: $1"; exit 1 ;;
    esac
done

case "$METHOD" in
    auto|apt|static) ;;
    *) echo "ERROR: --method must be auto, apt or static."; exit 1 ;;
esac

echo "=============================================="
echo " Proxmox Backup Client - Linux Installer"
echo "=============================================="

if [[ "$EUID" -ne 0 ]]; then
    echo "ERROR: Run this script as root (sudo)."
    exit 1
fi

if [[ ! -r /etc/os-release ]]; then
    echo "ERROR: /etc/os-release not found; cannot detect the distribution."
    exit 1
fi

# shellcheck disable=SC1091
. /etc/os-release
DISTRO_ID="${ID:-unknown}"
CODENAME="${VERSION_CODENAME:-}"
ARCH="$(uname -m)"
echo "Detected: ${PRETTY_NAME:-$DISTRO_ID} ($ARCH)"

# Choose method
if [[ "$METHOD" == "auto" ]]; then
    if [[ "$DISTRO_ID" == "debian" && ( "$CODENAME" == "bookworm" || "$CODENAME" == "trixie" ) ]] \
        && command -v apt-get >/dev/null 2>&1; then
        METHOD="apt"
    else
        METHOD="static"
    fi
fi
echo "Method: $METHOD"

install_apt() {
    if [[ "$DISTRO_ID" != "debian" ]]; then
        echo "WARNING: apt method is tested for Debian only; continuing on $DISTRO_ID."
    fi
    if [[ -z "$CODENAME" ]]; then
        echo "ERROR: Could not detect the distribution codename."
        exit 1
    fi

    echo "[1/4] Adding Proxmox pbs-client repository ($CODENAME)..."
    local keyring="/usr/share/keyrings/proxmox-release-${CODENAME}.gpg"
    if [[ ! -f "$keyring" ]]; then
        command -v wget >/dev/null 2>&1 || apt-get install -y wget
        wget -qO "$keyring" "$KEY_URL/proxmox-release-${CODENAME}.gpg"
    fi
    echo "deb [signed-by=$keyring] $REPO $CODENAME main" \
        > /etc/apt/sources.list.d/pbs-client.list

    echo "[2/4] Updating package index..."
    apt-get update

    echo "[3/4] Installing proxmox-backup-client..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y proxmox-backup-client

    echo "[4/4] Verifying installation..."
    proxmox-backup-client version
}

install_static() {
    if [[ "$ARCH" != "x86_64" ]]; then
        echo "ERROR: Static package is only available for x86_64 (this is $ARCH)."
        echo "       Use a distribution with apt on Debian bookworm/trixie, or build from source."
        exit 1
    fi

    for cmd in python3 ar tar install; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "ERROR: Required command missing: $cmd"
            echo "       Install it with your package manager (e.g. binutils, tar, python3, coreutils)."
            exit 1
        fi
    done

    local tmp
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$INSTALL_DIR"

    # Use Debian trixie static build; it is self-contained and runs on other distros.
    local dist="trixie"

    echo "[1/4] Fetching package index and verifying checksum..."
    local version
    version=$(python3 - "$REPO" "$tmp" "$dist" <<'PY'
import sys, urllib.request, hashlib, re, os
from urllib.parse import urljoin

repo, tmp, dist = sys.argv[1:4]
base = repo.rstrip("/") + "/"

def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "PBS-Linux-Installer/1.0"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return r.read()

index = get(base + f"dists/{dist}/main/binary-amd64/Packages").decode("utf-8")

packages = []
for stanza in re.split(r"\n\s*\n", index):
    fields, current = {}, None
    for line in stanza.splitlines():
        if line.startswith((" ", "\t")) and current:
            fields[current] += "\n" + line.strip()
        elif ": " in line:
            current, value = line.split(": ", 1)
            fields[current] = value
    if fields.get("Package") == "proxmox-backup-client-static" and fields.get("Architecture") == "amd64":
        packages.append(fields)

if not packages:
    sys.exit("ERROR: Static package not found.")

def vkey(v):
    return tuple(int(x) if x.isdigit() else x.lower() for x in re.split(r"([0-9]+)", v))

pkg = max(packages, key=lambda p: vkey(p["Version"]))
data = get(urljoin(base, pkg["Filename"]))
if hashlib.sha256(data).hexdigest().lower() != pkg["SHA256"].lower():
    sys.exit("ERROR: SHA256 checksum verification FAILED!")
with open(os.path.join(tmp, "pbs-client.deb"), "wb") as f:
    f.write(data)
print(pkg["Version"])
PY
)
    echo "Downloaded version: $version (SHA256 verified)"

    echo "[2/4] Extracting binaries..."
    mkdir -p "$tmp/extracted"
    local member
    member="$(ar t "$tmp/pbs-client.deb" | grep -E '^data\.tar' | head -n 1)"
    if [[ -z "$member" ]]; then
        echo "ERROR: Could not find package data archive."
        exit 1
    fi
    ar p "$tmp/pbs-client.deb" "$member" | tar -xf - -C "$tmp/extracted"

    local client="$tmp/extracted/usr/bin/proxmox-backup-client"
    local pxar="$tmp/extracted/usr/bin/pxar"
    if [[ ! -f "$client" || ! -f "$pxar" ]]; then
        echo "ERROR: Expected binaries not found in package."
        exit 1
    fi

    echo "[3/4] Installing to $INSTALL_DIR..."
    install -m 0755 "$client" "$INSTALL_DIR/proxmox-backup-client"
    install -m 0755 "$pxar" "$INSTALL_DIR/pxar"

    echo "[4/4] Verifying installation..."
    "$INSTALL_DIR/proxmox-backup-client" version
    echo "Installed: $INSTALL_DIR/proxmox-backup-client"
    echo "Installed: $INSTALL_DIR/pxar"
}

case "$METHOD" in
    apt) install_apt ;;
    static) install_static ;;
esac

echo
echo "=============================================="
echo " Installation completed successfully!"
echo "=============================================="
