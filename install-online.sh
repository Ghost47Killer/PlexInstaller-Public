#!/usr/bin/env bash
# Download the audited installer only after preparing TLS/download dependencies.
set -euo pipefail
umask 077

# Color only human-facing status labels; keep redirected output clean.
status_label() {
    local label="$1" color=
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        case "$label" in
            OK|PASS|RESTORED|CREATED|ON) color=32;;
            UPDATED) color=36;;
            UNCHANGED|INFO|OFF) color=37;;
            PRESERVED) color=94;;
            REPAIR) color=33;;
            REVIEW|FAIL|ERROR) color=31;;
        esac
    fi
    if [[ -n "$color" ]]; then printf '\033[%sm[%s]\033[0m' "$color" "$label"
    else printf '[%s]' "$label"; fi
}
status_line() {
    printf '  '
    status_label "$1"
    printf '%s\n' "$2"
}

INSTALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/86ebbe1b3f851537ab6afdcd98eaa93869121d54/install.sh'
FIREWALL_URL='https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/477b6cb4c32b50ca7e44ebffefdfc6b40f8c23e5/firewall.sh'
FIREWALL_SHA256='a6444a62e48d2f8accf92883a1df8ef1c3bfbc41372e9e9bf1acba24769836e3'
WITH_FIREWALL=0
FIREWALL_CHOICE=ask
INSTALL_SHA256='1bab8ac7d6da63137f5496bed50de0659946dfe8424ba2370b4b8ace572f4d9a'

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
    # A saved managed config is sufficient to offer Repair if the manager is missing.
    [[ -f /etc/plex-nas.conf && ! -L /etc/plex-nas.conf ]]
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
FIREWALL_CONF=/etc/plex-firewall.conf
FIREWALL_RULES=/etc/plexinstaller/firewall.nft
FIREWALL_MANAGER=/usr/local/sbin/plex-firewall
FIREWALL_UNIT=/etc/systemd/system/plexinstaller-firewall.service
FIREWALL_JOURNAL=/etc/plexinstaller/.firewall-transaction
firewall_present() { [[ -f "$FIREWALL_MANAGER" && -f "$FIREWALL_UNIT" ]]; }
firewall_footprint() {
    local path
    for path in "$FIREWALL_MANAGER" "$FIREWALL_CONF" "$FIREWALL_UNIT" "$FIREWALL_RULES" "$FIREWALL_JOURNAL"; do
        if [[ -e "$path" || -L "$path" ]]; then return 0; fi
    done
    return 1
}

# Normalize only the managed ruleset grammar; reject other tables, chains,
# expressions or missing base protections. Compare access semantics, not
# nft's formatting of singleton sets, host prefixes, names or CIDR order.
firewall_rule_fingerprint() {
    python3 - "$1" <<'PYRULES'
import ipaddress, json, re, sys
from pathlib import Path
def canonical(line):
    return " ".join(line.split()).rstrip(";")
try:
    rows = [canonical(x) for x in Path(sys.argv[1]).read_text().splitlines() if x.strip()]
    if len(rows) < 12 or rows[:2] != ["table inet plexinstaller {", "chain input {"] or rows[-2:] != ["}", "}"]:
        raise ValueError("unexpected table or chain")
    if rows[2] not in ("type filter hook input priority filter; policy drop", "type filter hook input priority 0; policy drop"):
        raise ValueError("missing default-drop input policy")
    fixed = rows[3:10]
    fixed[0] = fixed[0].replace("iifname lo ", 'iifname "lo" ')
    fixed[2] = re.sub(r"ct state\s*\{?\s*(established\s*,\s*related|related\s*,\s*established)\s*\}?\s+accept", "ct state established,related accept", fixed[2])
    fixed[3] = fixed[3].replace("ip protocol 1 ", "ip protocol icmp ")
    fixed[4] = fixed[4].replace("meta l4proto 58 ", "meta l4proto ipv6-icmp ")
    if fixed != ['iifname "lo" accept', "ct state invalid drop", "ct state established,related accept",
                  "ip protocol icmp accept", "meta l4proto ipv6-icmp accept", "udp sport 67 udp dport 68 accept",
                  "ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept"]:
        raise ValueError("missing or changed essential rules")
    access = {}
    for row in rows[10:-2]:
        m = re.fullmatch(r"(ip6?) saddr (\{[^}]+\}|\S+) (tcp|udp) dport ([0-9]+) accept", row)
        if not m:
            raise ValueError("unexpected managed rule")
        family, source, proto, port = m.groups()
        port = int(port)
        if not 1 <= port <= 65535:
            raise ValueError("invalid destination port")
        nets = access.setdefault((family, proto, port), [])
        for value in source.strip("{} ").split(","):
            value = value.strip()
            if "-" in value:
                first, last = (ipaddress.ip_address(x) for x in value.split("-",1))
                incoming = list(ipaddress.summarize_address_range(first,last))
            else:
                incoming = [ipaddress.ip_network(value, strict=False)]
            for net in incoming:
                if net.version != (6 if family=="ip6" else 4) or net.prefixlen == 0:
                    raise ValueError("invalid source network")
                nets.append(net)
    if not any(proto=="tcp" and port==32400 for _,proto,port in access):
        raise ValueError("no confirmed Plex access")
    print(json.dumps([[list(k), [str(n) for n in ipaddress.collapse_addresses(v)]] for k,v in sorted(access.items())]))
except (OSError, ValueError) as exc:
    print(f"Firewall rules failed policy validation: {exc}", file=sys.stderr)
    sys.exit(1)
PYRULES
}

verify_firewall_policy() (
    set -euo pipefail
    local work live=no saved_fp live_fp proposed_fp
    work=$(mktemp -d) || return 1
    trap 'rm -rf -- "$work"' EXIT
    if ! download_verified "$FIREWALL_URL" "$FIREWALL_SHA256" "$work/firewall.sh"; then
        status_line REVIEW ' Could not download the verified firewall validator.'; return 1
    fi
    if ! SSH_CONNECTION= bash -c 'source "$1"; render_rules "$2" validate' _ "$work/firewall.sh" "$FIREWALL_CONF"; then
        status_line REVIEW ' Saved firewall allowlist is invalid.'; return 1
    fi
    status_line OK ' Saved allowlist syntax'
    if nft -n list table inet plexinstaller > "$work/live" 2>/dev/null; then live=yes
    elif ! nft -n list ruleset >/dev/null 2>&1; then
        status_line REVIEW ' Cannot inspect live nftables rules.'; return 1
    fi
    if [[ ! -f "$FIREWALL_RULES" ]]; then
        if [[ "$live" == yes ]] || systemctl is-enabled --quiet "$(basename "$FIREWALL_UNIT")"; then
            status_line REVIEW ' Firewall is live/enabled without confirmed rules; review before changing it.'; return 1
        fi
        status_line OFF ' No confirmed firewall rules (choose Reconfigure to enable)'
        return 0
    fi
    saved_fp=$(firewall_rule_fingerprint "$FIREWALL_RULES") ||
        { status_line REVIEW ' Confirmed firewall rules are malformed or unsafe.'; return 1; }
    # nft --check validates the replacement in the kernel without applying it.
    if [[ "$live" == yes ]]; then printf 'delete table inet plexinstaller\n' > "$work/check"
    else : > "$work/check"; fi
    cat "$FIREWALL_RULES" >> "$work/check" || return 1
    if ! nft --check -f "$work/check" >/dev/null 2>&1; then
        status_line REVIEW ' Confirmed rules failed nftables kernel validation.'; return 1
    fi
    status_line OK ' Confirmed firewall rules validated'
    if SSH_CONNECTION= bash -c 'source "$1"; render_rules "$2"' _ "$work/firewall.sh" "$FIREWALL_CONF" > "$work/proposed" 2>/dev/null &&
       proposed_fp=$(firewall_rule_fingerprint "$work/proposed") && [[ "$proposed_fp" == "$saved_fp" ]]; then
        status_line OK ' Allowlist matches confirmed rules'
    else
        status_line INFO ' Allowlist contains unapplied changes (choose Reconfigure or Apply)'
    fi
    if [[ "$live" == yes ]]; then
        live_fp=$(firewall_rule_fingerprint "$work/live") || { status_line REVIEW ' Unexpected live firewall structure.'; return 1; }
        if [[ "$live_fp" != "$saved_fp" ]]; then
            status_line REVIEW ' Active firewall differs from confirmed rules.'; return 1
        fi
        status_line OK ' Live rules match confirmed rules'
        if systemctl is-enabled --quiet "$(basename "$FIREWALL_UNIT")" &&
           systemctl is-active --quiet "$(basename "$FIREWALL_UNIT")"; then
            status_line OK ' Firewall service enabled for reboot'
        else
            status_line REVIEW ' Active rules are not confirmed persistent across reboot.'; return 1
        fi
    elif systemctl is-enabled --quiet "$(basename "$FIREWALL_UNIT")"; then
        status_line REVIEW ' Firewall is enabled but no active managed table was found.'; return 1
    else
        status_line OFF ' Firewall intentionally inactive (choose Reconfigure to enable)'
    fi
)
firewall_health() {
    local missing=0 blocked=0 path cmd label deps_missing=0
    printf '\n%s\n%s\n' 'OPTIONAL FIREWALL' '--------------------------------------------------'
    if ! firewall_footprint; then status_line OFF ' Firewall manager not installed (optional)'; return 0; fi
    local firewall_dir
    firewall_dir=$(dirname "$FIREWALL_RULES")
    if [[ -e "$firewall_dir" || -L "$firewall_dir" ]]; then
        if [[ ! -d "$firewall_dir" || -L "$firewall_dir" || "$(stat -c '%u:%a' "$firewall_dir" 2>/dev/null || true)" != 0:700 ]]; then
            status_line REVIEW ' Unsafe firewall state directory; expected root-owned mode 700.'
            blocked=1
        fi
    fi
    if [[ -e "$FIREWALL_JOURNAL" || -L "$FIREWALL_JOURNAL" ]]; then
        status_line REVIEW ' Interrupted firewall transaction; run sudo plex-firewall recover from the VM console.'
        blocked=1
    fi
    path="$FIREWALL_CONF"
    if [[ ! -f "$path" || -L "$path" || "$(stat -c '%u:%a' "$path" 2>/dev/null || true)" != 0:600 ]]; then
        status_line REVIEW ' Firewall allowlist missing or unsafe; restore manually before repair'; blocked=1
    fi
    for path in "$FIREWALL_MANAGER" "$FIREWALL_UNIT"; do
        if [[ "$path" == "$FIREWALL_MANAGER" ]]; then label="Firewall manager"; else label="Firewall service"; fi
        if [[ ! -e "$path" && ! -L "$path" ]]; then status_line REPAIR " $label missing"; missing=1
        elif [[ ! -f "$path" || -L "$path" || "$(stat -c %u "$path")" != 0 || -n "$(find "$path" -maxdepth 0 -perm /022 -print)" ]]; then
            status_line REVIEW " Unexpected $path"; blocked=1
        elif [[ "$path" == "$FIREWALL_MANAGER" ]] && ! grep -Fq 'Optional host-only nftables firewall' "$path"; then
            status_line REVIEW ' Unrecognized firewall manager'; blocked=1
        elif [[ "$path" == "$FIREWALL_UNIT" ]] && ! grep -Fxq 'ExecStart=/usr/local/sbin/plex-firewall boot' "$path"; then
            status_line REVIEW ' Unrecognized firewall service'; blocked=1
        elif [[ "$path" == "$FIREWALL_MANAGER" && ! -x "$path" ]]; then
            status_line REPAIR ' Firewall manager not executable'; missing=1
        else status_line OK " $label"; fi
    done
    for cmd in nft python3 nano ip; do
        if ! command -v "$cmd" >/dev/null; then status_line REPAIR " Firewall dependency $cmd missing"; deps_missing=1; missing=1; fi
    done
    for cmd in nftables python3 nano iproute2; do
        if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$cmd" 2>/dev/null || true)" != installed ]]; then
            status_line REPAIR " Firewall package $cmd missing"; deps_missing=1; missing=1
        fi
    done
    if (( deps_missing == 0 )); then status_line OK ' Firewall dependencies installed'; fi
    if [[ -e "$FIREWALL_RULES" || -L "$FIREWALL_RULES" ]]; then
        if [[ ! -f "$FIREWALL_RULES" || -L "$FIREWALL_RULES" || "$(stat -c '%u:%a' "$FIREWALL_RULES" 2>/dev/null || true)" != 0:600 ]]; then
            status_line REVIEW ' Unexpected confirmed firewall rules path'; blocked=1
        fi
    fi
    if (( blocked == 0 && deps_missing == 0 )); then
        verify_firewall_policy || blocked=1
    fi
    (( blocked == 0 )) || return 5
    (( missing == 0 )) || return 4
    return 0
}
installation_health() (
    local work rc=0 fw_rc=0
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    download_verified "$INSTALL_URL" "$INSTALL_SHA256" "$work/install.sh" || return 5
    printf '\n%s\n%s\n' 'PLEXINSTALLER | INSTALLATION CHECK' '=================================================='
    bash "$work/install.sh" --health || rc=$?
    firewall_health || fw_rc=$?
    printf '\n%s\n%s\n' 'OVERALL STATUS' '--------------------------------------------------'
    if (( (rc != 0 && rc != 4) || (fw_rc != 0 && fw_rc != 4) )); then
        status_line REVIEW ' Manual review required. See the issues above.'
        return 5
    fi
    if (( rc == 4 || fw_rc == 4 )); then
        status_line REPAIR ' Missing components detected. Choose Repair.'
        return 4
    fi
    status_line OK ' Installed components are present.'
    return 0
)

SELECTED_MODE=
select_mode() {
    local requested="$1" answer health_rc=0 checked_health="${2:-}"
    if managed_installation; then
        if [[ "$checked_health" == 0 ]]; then health_rc=0
        else installation_health || health_rc=$?; fi
        if (( health_rc == 5 )); then echo "Some components need manual review. Repair will not overwrite unrecognized files."; fi
        case "$requested" in
            --repair) (( health_rc != 5 )) || return 1; SELECTED_MODE="$requested"; return 0;;
            --upgrade) if (( health_rc == 0 )); then SELECTED_MODE=--upgrade; elif (( health_rc == 4 )); then SELECTED_MODE=--repair; else echo "Manual review required before Update / Repair."; return 1; fi; return 0;;
            --reconfigure|--uninstall|--reset) SELECTED_MODE="$requested"; return 0;;
            --install) echo 'PlexInstaller is already installed; rerun without --install for the menu.' >&2; return 1;;
        esac
        online_interactive || { echo 'Existing installation: choose --upgrade, --reconfigure, --uninstall, --reset or --repair explicitly.' >&2; return 1; }
        printf '\n%s\n%s\n' 'MANAGE PLEXINSTALLER' '=================================================='
        if (( health_rc == 0 )); then
            printf '  %-19s %s\n' '1) Update / Repair' 'Update Debian, Plex and installer; keep settings'
        elif (( health_rc == 4 )); then
            printf '  %-19s %s\n' '1) Update / Repair' 'Repair missing components and update packages'
        else
            printf '  %-19s %s\n' '1) Update / Repair' 'Unavailable until manual review'
        fi
        printf '  %-19s %s\n' '2) Reconfigure' 'Change NAS or firewall settings'
        printf '  %-19s %s\n' '3) Uninstall' 'Remove Plex; optionally erase local data'
        printf '  %-19s %s\n' '4) Reset Plex' 'Erase local data; keep installation'
        printf '  %-19s %s\n\n' '0) Exit' 'Make no changes'
        while read -e -r -p 'Choose an option [0]: ' answer; do
            case "${answer,,}" in
                1|u|update|repair) if (( health_rc == 0 )); then SELECTED_MODE=--upgrade; return 0; elif (( health_rc == 4 )); then SELECTED_MODE=--repair; return 0; else echo "Manual review required before Update / Repair."; fi;;
                2|r|reconfigure) SELECTED_MODE=--reconfigure; return 0;;
                3|uninstall) SELECTED_MODE=--uninstall; return 0;;
                4|reset) SELECTED_MODE=--reset; return 0;;
                0|exit|'') return 3;;
                *) echo 'Choose an available option.';;
            esac
        done
        return 3
    fi
    if partial_installation || plex_package_present; then
        if partial_installation; then installation_health || true; fi
        echo 'Existing unmanaged or incomplete Plex installation detected. Review it manually; no changes made.' >&2
        return 1
    fi
    [[ "$requested" == auto || "$requested" == --install ]] || { echo 'No managed installation found.' >&2; return 1; }
    SELECTED_MODE=--install
}

show_nas_summary() {
    printf '\n%s\n%s\n' 'CURRENT NAS CONFIGURATION' '=================================================='
    if [[ -f /etc/plex-nas.conf && ! -L /etc/plex-nas.conf ]]; then
        awk -F= '
$1=="NAS_IP" {ip=substr($0,index($0,"=")+1)}
$1=="NAS_SHARE" {share=substr($0,index($0,"=")+1)}
$1=="NAS_USER" {user=substr($0,index($0,"=")+1)}
$1=="ACCESS_MODE" {access=$2}
$1=="ENABLED" {enabled=$2}
END {
    printf "  %-18s %s\n","NAS address:", (ip==""?"Not configured":ip)
    printf "  %-18s %s\n","Share:", (share==""?"Not configured":share)
    printf "  %-18s %s\n","Username:", (user==""?"Not configured":user)
    printf "  %-18s %s\n","Saved access:", (access=="rw"?"Read/write":(access=="ro"?"Read-only":"Unknown"))
    printf "  %-18s %s\n","Recovery setting:", (enabled=="yes"?"Enabled":(enabled=="no"?"Disabled":"Unknown"))
}' /etc/plex-nas.conf
    else
        echo "  No saved NAS configuration available."
    fi
    local source
    if source=$(findmnt -n -M /mnt/Plex -o SOURCE 2>/dev/null); then
        printf '  %-18s %s\n' 'Live mount:' "$source"
    else printf '  %-18s %s\n' 'Live mount:' 'Not mounted'; fi
    if systemctl is-active --quiet plex-nas.timer; then printf '  %-18s %s\n' 'Recovery timer:' 'Active'
    else printf '  %-18s %s\n' 'Recovery timer:' 'Inactive'; fi
    if systemctl is-active --quiet plexmediaserver.service; then printf '  %-18s %s\n' 'Plex service:' 'Running'
    else printf '  %-18s %s\n' 'Plex service:' 'Stopped'; fi
    echo
}

show_install_complete() {
    local ssh_server= address
    local -a addresses=()
    # Prefer the VM address used by the current SSH session when it still
    # belongs to a live IPv4 interface; otherwise list the detected addresses.
    read -r _ _ ssh_server _ <<< "${SSH_CONNECTION:-}"
    mapfile -t addresses < <(ip -o -4 addr show up scope global 2>/dev/null |
        awk '$3=="inet" {split($4,a,"/"); if (a[1] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !seen[a[1]]++) print a[1]}' || true)
    printf '\n%s\n%s\n' 'INSTALLATION COMPLETE' '=================================================='
    if systemctl is-active --quiet plexmediaserver.service 2>/dev/null; then
        status_line OK ' Plex Media Server is running.'
        echo 'Open Plex in your browser from an allowed client:'
    else
        status_line INFO ' Plex is not running yet. If NAS setup was skipped, run sudo plex-nas configure.'
        echo 'When Plex is running, open:'
    fi
    if (( ${#addresses[@]} == 0 )); then
        echo '  No active IPv4 address detected. Check the VM network configuration.'
        return 0
    fi
    for address in "${addresses[@]}"; do
        if [[ "$address" == "$ssh_server" ]]; then printf '  http://%s:32400/web/\n' "$address"; break; fi
    done
    for address in "${addresses[@]}"; do
        if [[ "$address" != "$ssh_server" ]]; then printf '  http://%s:32400/web/\n' "$address"; fi
    done
}

download_and_run() (
    set -euo pipefail
    local work mode="${1:---install}" rc
    local -a args=("$@") firewall_action=()
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    if [[ "$mode" == --reconfigure && " $* " != *' --no-configure '* ]]; then
        if online_interactive; then show_nas_summary; fi
        if ! online_interactive || ! interactive_yes_no 'Reconfigure NAS storage? [Y/n] ' yes; then
            args+=(--no-configure)
        fi
    fi
    download_verified "$INSTALL_URL" "$INSTALL_SHA256" "$work/install.sh"
    rc=0
    bash "$work/install.sh" "${args[@]}" || rc=$?
    if (( rc == 3 )) && [[ "$mode" == --uninstall || "$mode" == --reset ]]; then return 0; fi
    (( rc == 0 )) || return "$rc"
    if [[ "$mode" == --reset ]]; then return 0; fi
    if [[ "$mode" == --uninstall ]]; then
        if ! firewall_present; then return 0; fi
        select_firewall 'Remove the managed firewall too (stops its inbound filtering)? [Y/n] ' yes
        firewall_action=(uninstall)
    elif [[ "$mode" == --repair ]]; then
        if firewall_footprint && [[ "$FIREWALL_CHOICE" != no ]]; then
            local fw_rc=0
            firewall_health || fw_rc=$?
            if (( fw_rc == 5 )); then echo "Plex repaired; firewall needs manual review. No firewall rules changed." >&2; return 1; fi
            WITH_FIREWALL=1
            firewall_action=(setup --no-configure)
        fi
    elif [[ "$mode" == --upgrade ]] && firewall_present; then
        if [[ "$FIREWALL_CHOICE" != no ]]; then WITH_FIREWALL=1; fi
        firewall_action=(setup --no-configure)
    else
        echo
        echo 'Plex setup complete. Optional firewall setup follows.'
        if [[ "$mode" == --reconfigure ]] && firewall_present; then
            # The firewall manager displays the live rules before requesting
            # permission to modify them. Do not ask a duplicate prompt here.
            if [[ "$FIREWALL_CHOICE" != no ]] && online_interactive; then WITH_FIREWALL=1; fi
            firewall_action=(setup --reconfigure)
        else
            select_firewall 'Install and configure the optional Plex firewall? [Y/n] '
            firewall_action=(setup)
        fi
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
    if [[ "$mode" == --repair || "$mode" == --upgrade ]]; then installation_health
    elif [[ "$mode" == --install ]]; then show_install_complete; fi
)

online_interactive() { [[ -t 0 && -t 1 ]]; }
interactive_yes_no() {
    local prompt="$1" default="$2" answer
    while read -e -r -p "$prompt" answer; do
        case "${answer,,}" in
            y|yes) return 0;;
            n|no) return 1;;
            '') [[ "$default" == yes ]]; return $?;;
            *) echo "Please enter Y or N.";;
        esac
    done
    return 1
}
select_firewall() {
    local answer prompt="${1:-Install and configure the optional Plex firewall? [Y/n] }" default="${2:-yes}"
    case "$FIREWALL_CHOICE" in
        yes) WITH_FIREWALL=1;;
        no) WITH_FIREWALL=0;;
        ask)
            WITH_FIREWALL=0
            if online_interactive && interactive_yes_no "$prompt" "$default"; then WITH_FIREWALL=1; fi
            ;;
    esac
}

# Interactive management stays open until Exit, uninstall, or a failed operation.
# Explicit command-line modes and first-time installation remain one-shot.
manage_session() {
    local requested="$1" rc=0 checked_health=
    shift
    while true; do
        rc=0
        SELECTED_MODE=
        select_mode "$requested" "$checked_health" || rc=$?
        (( rc != 3 )) || return 0
        (( rc == 0 )) || return "$rc"
        # Do not put the installer in an if/|| condition: its transaction shell
        # relies on errexit to stop when a command fails.
        download_and_run "$SELECTED_MODE" "$@"
        rc=$?
        (( rc == 0 )) || return "$rc"
        if [[ "$requested" != auto ]] || ! online_interactive; then return 0; fi
        case "$SELECTED_MODE" in
            --upgrade|--repair)
                # download_and_run already printed a successful health recheck.
                checked_health=0;;
            --reconfigure|--reset) checked_health=;;
            *) return 0;;
        esac
        # Never silently fall into a fresh install if managed settings disappear.
        if ! managed_installation; then
            echo "Managed installation is no longer detected; ending management." >&2
            return 1
        fi
    done
}

main() {
    if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
        echo "Usage: sudo bash install-online.sh [--install | --upgrade | --reconfigure | --uninstall | --reset | --repair] [--no-configure] [--with-firewall | --no-firewall]"
        return 0
    fi
    local arg modes=0 requested=auto
    local -a install_args=()
    for arg in "$@"; do
        case "$arg" in
            --install|--upgrade|--reconfigure|--uninstall|--reset|--repair) modes=$((modes+1)); requested="$arg";;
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
    manage_session "$requested" "${install_args[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
