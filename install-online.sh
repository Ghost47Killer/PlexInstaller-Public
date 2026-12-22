#!/usr/bin/env bash
# Download the audited installer only after preparing TLS/download dependencies.
set -euo pipefail
umask 077
INSTALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/ec27de840206ee29309f5f4b9eeb7f6e80d979fd/install.sh'
FIREWALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/259b3c7cf813580ccb217c7942c3c4b7a3675c2d/firewall.sh'
FIREWALL_SHA256='31d810fd9242487b35cca77b7f24c13520b9e80f02986cc46faee6762306ab19'
WITH_FIREWALL=0
FIREWALL_CHOICE=ask
INSTALL_SHA256='e4941f14d18665455de1b02eb58a0eb7ff6ade803cf5cec6ae65a68d4dc3a8d6'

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

managed_installation() {
    [[ -f /etc/plex-nas.conf && ! -L /etc/plex-nas.conf && -f /usr/local/sbin/plex-nas && ! -L /usr/local/sbin/plex-nas ]]
}
partial_installation() {
    [[ -e /etc/plex-nas.conf || -L /etc/plex-nas.conf || -e /usr/local/sbin/plex-nas || -L /usr/local/sbin/plex-nas ||
       -e /etc/systemd/system/plex-nas.timer || -L /etc/systemd/system/plex-nas.timer || -e /etc/systemd/system/plex-nas.service || -L /etc/systemd/system/plex-nas.service ||
       -e /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf || -L /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf ]]
}
plex_package_present() {
    local status
    status=$(dpkg-query -W -f='${db:Status-Status}' plexmediaserver 2>/dev/null || true)
    case "$status" in ''|not-installed|config-files) return 1;; *) return 0;; esac
}
firewall_present() { [[ -f /usr/local/sbin/plex-firewall && -f /etc/systemd/system/plexinstaller-firewall.service ]]; }
SELECTED_MODE=
select_mode() {
    local requested="$1" answer
    if managed_installation; then
        case "$requested" in
            --upgrade|--reconfigure|--uninstall) SELECTED_MODE="$requested"; return 0;;
            --install) echo 'PlexInstaller is already installed; rerun without --install for the menu.' >&2; return 1;;
        esac
        online_interactive || { echo 'Existing installation: choose --upgrade, --reconfigure or --uninstall explicitly.' >&2; return 1; }
        echo 'PlexInstaller installation detected.'
        echo '  1) Update installer (keep settings and firewall rules)'
        echo '  2) Reconfigure NAS or firewall'
        echo '  3) Uninstall (retain library data and NAS media)'
        echo '  0) Exit'
        while read -r -p 'Select an option [0]: ' answer; do
            case "$answer" in
                1|u|U) SELECTED_MODE=--upgrade; return 0;;
                2|r|R) SELECTED_MODE=--reconfigure; return 0;;
                3) SELECTED_MODE=--uninstall; return 0;;
                0|'') return 3;;
                *) echo 'Choose 1, 2, 3 or 0.';;
            esac
        done
        return 3
    fi
    if partial_installation || plex_package_present; then
        echo 'Existing unmanaged or incomplete Plex installation detected. Review it manually; no changes made.' >&2
        return 1
    fi
    [[ "$requested" == auto || "$requested" == --install ]] || { echo 'No managed installation found.' >&2; return 1; }
    SELECTED_MODE=--install
}

download_and_run() (
    set -euo pipefail
    local work mode="${1:---install}" rc
    local -a args=("$@") firewall_action=()
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    if [[ "$mode" == --reconfigure && " $* " != *' --no-configure '* ]]; then
        local answer
        if ! online_interactive || ! read -r -p 'Reconfigure NAS storage? [y/N] ' answer || [[ "$answer" != y && "$answer" != Y ]]; then
            args+=(--no-configure)
        fi
    fi
    download_verified "$INSTALL_URL" "$INSTALL_SHA256" "$work/install.sh"
    rc=0
    bash "$work/install.sh" "${args[@]}" || rc=$?
    if (( rc == 3 )) && [[ "$mode" == --uninstall ]]; then return 0; fi
    (( rc == 0 )) || return "$rc"
    if [[ "$mode" == --uninstall ]]; then
        if ! firewall_present; then return 0; fi
        select_firewall 'Remove the managed firewall too (stops its inbound filtering)? [y/N] '
        firewall_action=(uninstall)
    elif [[ "$mode" == --upgrade ]] && firewall_present; then
        if [[ "$FIREWALL_CHOICE" != no ]]; then WITH_FIREWALL=1; fi
        firewall_action=(setup --no-configure)
    else
        echo
        echo 'Plex setup complete. Optional firewall setup follows.'
        if [[ "$mode" == --reconfigure ]] && firewall_present; then
            select_firewall 'Reconfigure the existing Plex firewall? [y/N] '
        else
            select_firewall 'Install and configure the optional Plex firewall? [y/N] '
        fi
        firewall_action=(setup)
    fi
    if (( WITH_FIREWALL )); then
        if ! download_verified "$FIREWALL_URL" "$FIREWALL_SHA256" "$work/firewall.sh"; then
            echo 'Plex operation completed; optional firewall download failed.' >&2
            return 1
        fi
        if ! bash "$work/firewall.sh" "${firewall_action[@]}"; then
            echo 'Plex operation completed; optional firewall operation failed.' >&2
            return 1
        fi
    fi
)

online_interactive() { [[ -t 0 && -t 1 ]]; }
select_firewall() {
    local answer prompt="${1:-Install and configure the optional Plex firewall? [y/N] }"
    case "$FIREWALL_CHOICE" in
        yes) WITH_FIREWALL=1;;
        no) WITH_FIREWALL=0;;
        ask)
            WITH_FIREWALL=0
            if online_interactive && read -r -p "$prompt" answer &&
                [[ "$answer" == y || "$answer" == Y ]]; then WITH_FIREWALL=1; fi
            ;;
    esac
}

main() {
    if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
        echo "Usage: sudo bash install-online.sh [--install | --upgrade | --reconfigure | --uninstall] [--no-configure] [--with-firewall | --no-firewall]"
        return 0
    fi
    local arg modes=0 requested=auto rc=0
    local -a install_args=()
    for arg in "$@"; do
        case "$arg" in
            --install|--upgrade|--reconfigure|--uninstall) modes=$((modes+1)); requested="$arg";;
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
    select_mode "$requested" || rc=$?
    (( rc != 3 )) || return 0
    (( rc == 0 )) || return "$rc"
    download_dependencies
    download_and_run "$SELECTED_MODE" "${install_args[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
