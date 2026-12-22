#!/usr/bin/env bash
# Download the audited installer only after preparing TLS/download dependencies.
set -euo pipefail
umask 077
INSTALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/d965f144f053c45106408e5205fda6695365dc48/install.sh'
FIREWALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/da2de6767bcba356e0bff9f4a1394bee9ddf5ca9/firewall.sh'
FIREWALL_SHA256='87660bb218cf05d3f3c168328c4c4b3bbd64f22d55f7bd68833b0e0b5f8830d0'
WITH_FIREWALL=0
INSTALL_SHA256='170dfda170d5f4729ece6e71014c07517e3eb863795ddf86074a8ab8b4f8e233'

download_dependencies() {
    if ! command -v curl >/dev/null ||
       [[ "$(dpkg-query -W -f='${db:Status-Status}' ca-certificates 2>/dev/null || true)" != installed ]] ||
       [[ "$(dpkg-query -W -f='${db:Status-Status}' curl 2>/dev/null || true)" != installed ]]; then
        apt-get update
        apt-get install -y --no-install-recommends ca-certificates curl
    fi
    command -v curl >/dev/null
}

download_verified() {
    local url="$1" expected="$2" destination="$3"
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 --max-time 120 "$url" -o "$destination"
    if ! printf '%s  %s\n' "$expected" "$destination" | sha256sum --check --status; then
        echo "ERROR: Downloaded file failed SHA-256 verification. Nothing was executed." >&2
        return 1
    fi
}

download_and_run() (
    set -euo pipefail
    local work
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    download_verified "$INSTALL_URL" "$INSTALL_SHA256" "$work/install.sh"
    if (( WITH_FIREWALL )); then download_verified "$FIREWALL_URL" "$FIREWALL_SHA256" "$work/firewall.sh"; fi
    bash "$work/install.sh" "$@"
    if (( WITH_FIREWALL )); then bash "$work/firewall.sh" setup; fi
)

main() {
    if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
        echo "Usage: sudo bash install-online.sh [--install | --upgrade] [--no-configure] [--with-firewall]"
        return 0
    fi
    local arg modes=0
    local -a install_args=()
    for arg in "$@"; do
        case "$arg" in
            --install|--upgrade) modes=$((modes+1)); install_args+=("$arg");;
            --no-configure) install_args+=("$arg");;
            --with-firewall) WITH_FIREWALL=1;;
            *) echo "Invalid argument: $arg" >&2; return 2;;
        esac
    done
    (( modes <= 1 )) || { echo "Choose one installation mode." >&2; return 2; }
    [[ $EUID == 0 ]] || { echo "Run using sudo." >&2; return 1; }
    grep -qx 'ID=debian' /etc/os-release || { echo "Debian is required." >&2; return 1; }
    download_dependencies
    download_and_run "${install_args[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
