#!/usr/bin/env bash
# Download the audited installer only after preparing TLS/download dependencies.
set -euo pipefail
umask 077
INSTALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/c7fe1287e1a289648fbe08b64cbe2af3be4812c9/install.sh'
FIREWALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/02924aaf8fb152c240a2907cba4bdf8927eef066/firewall.sh'
FIREWALL_SHA256='08ced196df0a7a39ac037cef683bc766f83efd58bf45d36d6429056561650a81'
WITH_FIREWALL=0
FIREWALL_CHOICE=ask
INSTALL_SHA256='e15708531f0f8caaf17169e7803cfadd63649f7c98f8e2ed0c5f9af379eb841b'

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
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 --max-time 120 "$url" -o "$destination" || return 1
    if ! printf '%s  %s\n' "$expected" "$destination" | sha256sum --check --status; then
        echo "ERROR: Downloaded file failed SHA-256 verification. This file was not executed." >&2
        return 1
    fi
}

download_and_run() (
    set -euo pipefail
    local work
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    download_verified "$INSTALL_URL" "$INSTALL_SHA256" "$work/install.sh"
    bash "$work/install.sh" "$@" || return $?
    # Firewall is the final, optional step. Never prompt or configure it after a failed core installation.
    echo
    echo 'Plex setup complete. Optional firewall setup follows.'
    select_firewall
    if (( WITH_FIREWALL )); then
        if ! download_verified "$FIREWALL_URL" "$FIREWALL_SHA256" "$work/firewall.sh"; then
            echo 'Plex is installed; optional firewall download failed.' >&2
            return 1
        fi
        if ! bash "$work/firewall.sh" setup; then
            echo 'Plex is installed; optional firewall setup failed.' >&2
            return 1
        fi
    fi
)

online_interactive() { [[ -t 0 && -t 1 ]]; }
select_firewall() {
    local answer
    case "$FIREWALL_CHOICE" in
        yes) WITH_FIREWALL=1;;
        no) WITH_FIREWALL=0;;
        ask)
            WITH_FIREWALL=0
            if online_interactive && read -r -p 'Install and configure the optional Plex firewall? [y/N] ' answer &&
                [[ "$answer" == y || "$answer" == Y ]]; then WITH_FIREWALL=1; fi
            ;;
    esac
}

main() {
    if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
        echo "Usage: sudo bash install-online.sh [--install | --upgrade] [--no-configure] [--with-firewall | --no-firewall]"
        return 0
    fi
    local arg modes=0
    local -a install_args=()
    for arg in "$@"; do
        case "$arg" in
            --install|--upgrade) modes=$((modes+1)); install_args+=("$arg");;
            --no-configure) install_args+=("$arg");;
            --with-firewall)
                [[ "$FIREWALL_CHOICE" == ask ]] || { echo "Choose one firewall option." >&2; return 2; }
                FIREWALL_CHOICE=yes;;
            --no-firewall)
                [[ "$FIREWALL_CHOICE" == ask ]] || { echo "Choose one firewall option." >&2; return 2; }
                FIREWALL_CHOICE=no;;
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
