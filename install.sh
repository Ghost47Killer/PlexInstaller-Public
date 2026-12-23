#!/usr/bin/env bash
# Standalone Plex + NAS installer for Debian/systemd, with in-place managed upgrade.
set -Eeuo pipefail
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
            REPAIR|REMOVED) color=33;;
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

VERSION=1.6
BASE=
CONF=/etc/plex-nas.conf
MANAGER=/usr/local/sbin/plex-nas
INSTALL_GUARD=/run/systemd/system/plexmediaserver.service.d/00-plexinstaller-install-guard.conf
GUARD_CREATED=0
MANAGED=(
    /etc/plex-nas.conf
    /usr/local/sbin/plex-nas
    /etc/systemd/system/plex-nas.service
    /etc/systemd/system/plex-nas.timer
    /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf
    /etc/systemd/system/plexmediaserver.service
    "$INSTALL_GUARD"
    /etc/apt/sources.list.d/plex.list
    /etc/apt/keyrings/plexmediaserver.v2.gpg
    /run/plex-nas/state
)
UNITS=(plex-nas.timer plex-nas.service plexmediaserver.service)
declare -A WAS_ACTIVE WAS_ENABLED
BACKUP= STAGE= TRANSACTION=0 COMMITTED=0 REPAIR_MOUNT_CREATED=0
MODE=auto CONFIGURE=1
REPAIRED_PACKAGES=() REINSTALLED_PACKAGES=() PLEX_PACKAGE_ACTION=unchanged
MOUNT_EXISTED=no MOUNT_MODE= MOUNT_OWNER=

fail() { echo "ERROR: $*" >&2; return 1; }
usage() {
    cat <<'USAGE'
PlexInstaller v1.6
  bash install.sh [--install | --upgrade | --repair | --health | --reconfigure | --uninstall | --reset] [--no-configure]
  --install       Initial installation (no older version required).
  --upgrade       Update Debian, Plex and managed files; no NAS wizard.
  --health        Read-only installation component check.
  --repair        Restore missing dependencies/files and update packages; keep settings.
  --reconfigure   Reconfigure existing NAS settings without reinstalling.
  --uninstall     Remove Plex and managed NAS services; optionally erase local Plex data.
  --reset         Erase local Plex data; keep Plex and NAS configuration installed.
  --no-configure  Install with storage disabled or skip NAS reconfiguration.
No option automatically selects upgrade if both managed files exist.
USAGE
}

backup_state() {
    BACKUP=$(mktemp -d "$BASE/root/plex-nas-backups/v1.6-XXXXXXXX")
    chmod 700 "$BACKUP"
    local path unit state
    for path in "${MANAGED[@]}"; do
        if [[ -e "$BASE$path" || -L "$BASE$path" ]]; then
            mkdir -p "$BACKUP/files$(dirname "$path")"
            cp -a -- "$BASE$path" "$BACKUP/files$path"
        fi
    done
    for unit in "${UNITS[@]}"; do
        state=$(systemctl is-active "$unit" 2>/dev/null || true)
        case "$state" in
            active) WAS_ACTIVE[$unit]=yes;;
            inactive|failed|unknown|not-found|'') WAS_ACTIVE[$unit]=no;;
            *) fail "Service $unit is transitioning ($state). Retry once idle."; return 1;;
        esac
        state=$(systemctl is-enabled "$unit" 2>/dev/null || true)
        # Refuse to override a custom/masked unit rather than guess at restoration.
        case "$state" in enabled|enabled-runtime|disabled|static|indirect|not-found|'') ;;
            *) fail "Unsupported service enablement state for $unit: $state"; return 1;;
        esac
        WAS_ENABLED[$unit]=${state:-not-found}
        printf '%s %s %s\n' "$unit" "${WAS_ENABLED[$unit]}" "${WAS_ACTIVE[$unit]}" >> "$BACKUP/service-state"
    done
    printf '%s\n' "${MANAGED[@]}" > "$BACKUP/managed-paths"
    if [[ "$MODE" == install && -d "$BASE/mnt/Plex" ]]; then
        MOUNT_EXISTED=yes
        MOUNT_MODE=$(stat -c %a "$BASE/mnt/Plex")
        MOUNT_OWNER=$(stat -c %u:%g "$BASE/mnt/Plex")
        printf '%s %s\n' "$MOUNT_MODE" "$MOUNT_OWNER" > "$BACKUP/mount-dir-state"
    fi
    echo "Backup: $BACKUP"
}

# Only replace known regular files, via a same-directory temporary.
publish_file() {
    local src="$1" path="$2" mode="$3" dest temp
    dest="$BASE$path"
    [[ ! -L "$dest" && ! -d "$dest" ]] || { fail "Refusing to replace non-regular path $path"; return 1; }
    mkdir -p "$(dirname "$dest")"
    temp=$(mktemp "$(dirname "$dest")/.plex-install.XXXXXXXX")
    if ! install -m "$mode" "$src" "$temp" || ! mv -fT "$temp" "$dest"; then
        rm -f -- "$temp"; return 1
    fi
}

rollback() {
    # Caller disables errexit; collect each restoration failure.
    local path unit failed=0 original
    echo "Restoring the previous managed files and service state." >&2
    for unit in "${UNITS[@]}"; do
        if systemctl is-active --quiet "$unit"; then systemctl stop "$unit" || failed=1; fi
    done
    # Remove enablement links created during this transaction before restoring files.
    for unit in plex-nas.timer plexmediaserver.service; do
        systemctl disable "$unit" >/dev/null 2>&1 || true
    done
    for path in "${MANAGED[@]}"; do
        original="$BACKUP/files$path"
        if [[ -e "$original" || -L "$original" ]]; then
            mkdir -p "$(dirname "$BASE$path")" || failed=1
            # Each path was backed up as a known file/symlink, never a directory.
            if [[ -d "$BASE$path" && ! -L "$BASE$path" ]]; then failed=1; continue; fi
            rm -f -- "$BASE$path" && cp -a -- "$original" "$BASE$path" || failed=1
        else
            rm -f -- "$BASE$path" || failed=1
        fi
    done
    if [[ "$MODE" == install ]] && [[ -d "$BASE/mnt/Plex" ]]; then
        if [[ -L "$BASE/mnt" || -L "$BASE/mnt/Plex" ]]; then
            echo "Unexpected symlink in mount path; not restoring its permissions." >&2; failed=1
        elif findmnt -n -M /mnt/Plex >/dev/null 2>&1; then
            echo "Mount now active; not modifying its directory." >&2; failed=1
        elif [[ "$MOUNT_EXISTED" == yes ]]; then
            chown "$MOUNT_OWNER" "$BASE/mnt/Plex" && chmod "$MOUNT_MODE" "$BASE/mnt/Plex" || failed=1
        else
            rmdir "$BASE/mnt/Plex" || failed=1
        fi
    fi
    if (( REPAIR_MOUNT_CREATED )) && [[ -d "$BASE/mnt/Plex" ]]; then
        if [[ -L "$BASE/mnt" || -L "$BASE/mnt/Plex" ]]; then failed=1
        elif findmnt -n -M /mnt/Plex >/dev/null 2>&1; then failed=1
        else rmdir "$BASE/mnt/Plex" || failed=1; fi
    fi
    systemctl daemon-reload || failed=1
    for unit in "${UNITS[@]}"; do
        case "${WAS_ENABLED[$unit]}" in
            enabled) systemctl enable "$unit" || failed=1;;
            enabled-runtime) systemctl enable --runtime "$unit" || failed=1;;
            disabled|not-found)
                # A failed fresh package installation can leave new enablement links.
                # If the unit now exists, explicitly disable it after restoration.
                if [[ "$(systemctl is-enabled "$unit" 2>/dev/null || true)" == enabled* ]]; then systemctl disable "$unit" || failed=1; fi;;
        esac
    done
    # Restore recovery last. A pre-existing Plex instance starts against the
    # original mount; installer has not unmounted or edited it.
    for unit in plexmediaserver.service plex-nas.service plex-nas.timer; do
        if [[ "${WAS_ACTIVE[$unit]}" == yes ]]; then systemctl start "$unit" || failed=1; fi
    done
    if (( failed )); then
        echo "Rollback incomplete. Retain $BACKUP; inspect service-state before retrying." >&2
        return 1
    fi
    echo "Managed files and prior service state restored. APT packages are not rolled back." >&2
}

finish() {
    local code=$?
    trap - EXIT INT TERM
    if (( TRANSACTION && ! COMMITTED )); then
        set +e
        rollback || code=1
        (( code != 0 )) || code=1
    fi
    if (( code != 0 && ${RESET_DATA_STARTED:-0} )); then echo "Note: erased Plex metadata cannot be restored by managed-file rollback." >&2; fi
    if [[ -n "$STAGE" ]]; then rm -rf -- "$STAGE"; fi
    exit "$code"
}

check_prerequisites() {
    local cmd path
    if [[ -e "$BASE$CONF.transaction" || -L "$BASE$CONF.transaction" ]]; then
        fail "Interrupted NAS configuration needs restoration. Run sudo plex-nas recover before changing the installation."; return 1
    fi
    for cmd in systemctl findmnt flock stat install mktemp; do command -v "$cmd" >/dev/null || { fail "Missing required Debian base command: $cmd"; return 1; }; done
    [[ "$(ps -p 1 -o comm=)" == systemd ]] || { fail "Run on a booted Debian systemd VM."; return 1; }
    # Never infer a fresh install from missing credentials.
    if [[ "$MODE" == install ]]; then
        for path in /etc/systemd/system/plex-nas.{timer,service} /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf; do
            [[ ! -e "$BASE$path" && ! -L "$BASE$path" ]] ||
                { fail "Orphaned managed service $path. Restore the saved configuration before repair."; return 1; }
        done
    fi
    # Only these specific managed paths may be changed.
    for path in "${MANAGED[@]}"; do
        [[ ! -d "$BASE$path" || -L "$BASE$path" ]] || { fail "Unexpected directory at $path"; return 1; }
    done
    if [[ -L "$BASE$CONF" || -L "$BASE$MANAGER" ]]; then fail "Refusing symlinked manager or configuration."; return 1; fi
    if [[ -e "$BASE$INSTALL_GUARD" || -L "$BASE$INSTALL_GUARD" ]]; then
        fail "A previous installation startup guard remains. Review the interrupted installation before retrying."; return 1
    fi
    if systemctl is-active --quiet plex-nas-mount.service; then fail "Legacy mount service is active; stop and review it before migrating."; return 1; fi
    if [[ "$MODE" == install && ( -L "$BASE/mnt" || -L "$BASE/mnt/Plex" || ( -e "$BASE/mnt/Plex" && ! -d "$BASE/mnt/Plex" ) ) ]]; then fail "Unexpected /mnt/Plex path."; return 1; fi
    # A legacy fstab/manual mount is not owned by this installer; don't erase or remount it.
    if [[ "$MODE" == install ]] && { findmnt -n -M /mnt/Plex >/dev/null 2>&1 || awk '$1 !~ /^#/ && $2=="/mnt/Plex" { found=1 } END{exit !found}' "$BASE/etc/fstab"; }; then
        fail "/mnt/Plex already has a mount or fstab entry. Resolve it deliberately before initial setup."; return 1
    fi
    if [[ "$MODE" == install && -d "$BASE/mnt/Plex" ]] && [[ -n "$(find "$BASE/mnt/Plex" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then fail "/mnt/Plex is not empty."; return 1; fi
}

package_installed() { [[ "$(dpkg-query -W -f='${db:Status-Status}' plexmediaserver 2>/dev/null || true)" == installed ]]; }
verify_plex_key() {
    local fingerprints
    fingerprints=$(gpg --batch --show-keys --with-colons "$1" | awk -F: '$1=="pub"{primary=1;next} $1=="fpr"&&primary{print $10;primary=0}') || return 1
    [[ "$fingerprints" == 6EFFEB478A6559D75C7C4FE706C521790B9CFFDE ]]
}
REQUIRED_PACKAGES=(ca-certificates curl gnupg cifs-utils smbclient netcat-openbsd nano util-linux iproute2)
declare -A PACKAGE_COMMANDS=([curl]=curl [gnupg]=gpg [cifs-utils]=mount.cifs [smbclient]=smbclient [netcat-openbsd]=nc [nano]=nano [util-linux]=setpriv [iproute2]=ip)
dependency_present() { [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)" == installed ]]; }
dependency_healthy() {
    dependency_present "$1" && { [[ -z "${PACKAGE_COMMANDS[$1]:-}" ]] || command -v "${PACKAGE_COMMANDS[$1]}" >/dev/null; }
}
plex_payload_present() {
    id plex >/dev/null 2>&1 && [[ -x "$BASE/usr/lib/plexmediaserver/Plex Media Server" ]] &&
        [[ -f "$BASE/lib/systemd/system/plexmediaserver.service" || -f "$BASE/usr/lib/systemd/system/plexmediaserver.service" ]]
}
HEALTH_MISSING=0 HEALTH_BLOCKED=0
health_missing() { status_line REPAIR " $1"; HEALTH_MISSING=1; }
health_blocked() { status_line REVIEW " $1"; HEALTH_BLOCKED=1; }
health_ok() { status_line OK " $1"; }
safe_owned_file() {
    local mode owner
    [[ -f "$BASE$1" && ! -L "$BASE$1" ]] || return 1
    owner=$(stat -c %u "$BASE$1") || return 1
    mode=$(stat -c %a "$BASE$1") || return 1
    [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 ))
}
health_managed_file() {
    local path="$1" marker="$2" label="$3"
    if [[ ! -e "$BASE$path" && ! -L "$BASE$path" ]]; then
        health_missing "$label missing"
    elif ! safe_owned_file "$path" || ! grep -Fq -- "$marker" "$BASE$path"; then
        health_blocked "$label is not a recognized managed file"
    else
        health_ok "$label"
    fi
}
startup_overrides_known() {
    local paths path
    local -a overrides
    paths=$(systemctl show --property=DropInPaths --value plexmediaserver.service) || return 1
    read -r -a overrides <<< "$paths"
    for path in "${overrides[@]}"; do
        [[ "$path" == /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf ]] ||
            { [[ "$path" == "$INSTALL_GUARD" && "$GUARD_CREATED" == 1 ]] || return 1; }
    done
    [[ "${1:-}" == optional ]] && return 0
    [[ " $paths " == *" /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf "* ]] || return 1
}
startup_guard_effective() {
    local commands
    startup_overrides_known || return 1
    commands=$(systemctl show --property=ExecStartPre --value plexmediaserver.service) || return 1
    [[ "$commands" == *'path=/usr/local/sbin/plex-nas ; argv[]=/usr/local/sbin/plex-nas check ; ignore_errors=no ;'* ]]
}

health_check() {
    HEALTH_MISSING=0 HEALTH_BLOCKED=0
    local pkg path repo expected actual enabled key_dir mount_contents
    printf '\n%s\n%s\n' 'PLEX & SYSTEM' '--------------------------------------------------'
    if package_installed && plex_payload_present; then health_ok "Plex Media Server installed"
    else health_missing "Plex Media Server package, executable or vendor service"; fi
    if systemctl is-active --quiet plexmediaserver.service; then health_ok "Plex service running"
    else status_line INFO " Plex service stopped"; fi
    local -a missing=()
    for pkg in "${REQUIRED_PACKAGES[@]}"; do dependency_healthy "$pkg" || missing+=("$pkg"); done
    if (( ${#missing[@]} )); then health_missing "Dependencies: ${missing[*]}"; else health_ok "Debian dependencies installed"; fi
    repo="$BASE/etc/apt/sources.list.d/plex.list"
    if [[ ! -e "$repo" && ! -L "$repo" ]]; then
        health_missing "Plex update repository missing"
    elif ! safe_owned_file /etc/apt/sources.list.d/plex.list || [[ "$(cat "$repo")" != 'deb [signed-by=/etc/apt/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main' ]]; then
        health_blocked "Plex APT source differs from the managed source"
    else
        health_ok "Plex update repository configured"
    fi
    for path in "$BASE"/etc/apt/sources.list.d/plex*; do
        if [[ ( -e "$path" || -L "$path" ) && "$path" != "$repo" ]]; then health_blocked "Additional Plex APT source; review manually"; fi
    done
    path=/etc/apt/keyrings/plexmediaserver.v2.gpg
    if [[ -e "$BASE$path" || -L "$BASE$path" ]] && ! safe_owned_file "$path"; then
        health_blocked "Unexpected Plex signing key path"
    elif [[ -f "$BASE$path" ]] && command -v gpg >/dev/null; then
        key_dir=$(mktemp -d "$STAGE/key-health.XXXXXXXX")
        if GNUPGHOME="$key_dir" verify_plex_key "$BASE$path" 2>/dev/null; then health_ok "Plex repository signing key"
        else health_missing "Plex APT signing key verification failed"; fi
        rm -rf -- "$key_dir"
    else health_missing "Plex signing key or verification tool"; fi
    if [[ -e "$BASE$INSTALL_GUARD" || -L "$BASE$INSTALL_GUARD" || -L "$BASE/etc/systemd/system/plexmediaserver.service" || -e "$BASE/etc/systemd/system/plexmediaserver.service" ]]; then
        health_blocked "Unexpected Plex startup override or interrupted startup guard"
    fi
    printf '\n%s\n%s\n' 'NAS STORAGE & RECOVERY' '--------------------------------------------------'
    if [[ -e "$BASE$CONF.transaction" || -L "$BASE$CONF.transaction" ]]; then
        health_blocked "Interrupted NAS configuration; run sudo plex-nas recover"
    fi
    if safe_owned_file "$CONF" && [[ "$(stat -c '%u:%a' "$BASE$CONF")" == '0:600' ]] && grep -Eq '^ENABLED=(yes|no)$' "$BASE$CONF" && grep -q '^NAS_IP=' "$BASE$CONF" && grep -q '^NAS_SHARE=' "$BASE$CONF"; then
        if bash "$STAGE/manager" validate-config >/dev/null 2>&1; then
            health_ok "Saved NAS settings"
        else
            health_blocked "Saved NAS configuration is invalid; use Reconfigure or restore a backup"
        fi
    else
        health_blocked "NAS configuration is missing or unsafe; restore it from backup before Repair"
    fi
    health_managed_file "$MANAGER" 'PLEX STORAGE MANAGEMENT' "Storage manager"
    if [[ -f "$BASE$MANAGER" && ! -L "$BASE$MANAGER" && ! -x "$BASE$MANAGER" ]]; then health_missing "NAS command is not executable"; fi
    health_managed_file /etc/systemd/system/plex-nas.service 'ExecStart=/usr/local/sbin/plex-nas recover' "Recovery service"
    health_managed_file /etc/systemd/system/plex-nas.timer 'Unit=plex-nas.service' "Recovery timer"
    health_managed_file /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf 'ExecStartPre=+/usr/local/sbin/plex-nas check' "Plex startup protection"
    local gate=/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf
    if package_installed && ! startup_overrides_known optional; then
        health_blocked "Unrecognized Plex startup overrides"
    fi
    if [[ -f "$BASE$gate" ]]; then
        if ! cmp -s "$BASE$gate" "$STAGE/dropin"; then health_blocked "Unrecognized startup protection"
        elif package_installed && ! startup_guard_effective; then health_blocked "Startup gate ineffective or overridden"; fi
    fi
    if [[ -L "$BASE/mnt" || -L "$BASE/mnt/Plex" || ( -e "$BASE/mnt/Plex" && ! -d "$BASE/mnt/Plex" ) ]]; then
        health_blocked "Unexpected mount directory"
    elif awk '$1 !~ /^#/ && $2=="/mnt/Plex" { found=1 } END{exit !found}' "$BASE/etc/fstab"; then
        health_blocked "Manual /mnt/Plex fstab entry"
    elif findmnt -n -M /mnt/Plex >/dev/null 2>&1; then
        expected=$(awk -F= '$1=="NAS_IP"{ip=substr($0,index($0,"=")+1)} $1=="NAS_SHARE"{share=substr($0,index($0,"=")+1)} END{if(ip!=""&&share!="")print "//"ip"/"share}' "$BASE$CONF" 2>/dev/null || true)
        actual=$(findmnt -n -M /mnt/Plex -t cifs -o SOURCE 2>/dev/null || true)
        if [[ -n "$expected" && "$actual" == "$expected" ]] && bash "$STAGE/manager" inspect-mount; then health_ok "CIFS flags and Plex read access verified"
        else health_blocked "Unexpected, unsafe or unreadable mount at /mnt/Plex"; fi
    elif [[ ! -d "$BASE/mnt/Plex" ]]; then health_missing "NAS mount directory"
    elif ! mount_contents=$(find "$BASE/mnt/Plex" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null); then health_blocked "Cannot inspect the unmounted NAS directory"
    elif [[ -n "$mount_contents" ]]; then health_blocked "Unmounted NAS directory contains local files"
    elif grep -qx ENABLED=yes "$BASE$CONF"; then health_missing "Configured NAS unavailable (not mounted)"
    else health_ok "NAS disabled (not mounted)"; fi
    if [[ -f "$BASE$CONF" && ! -L "$BASE$CONF" ]]; then
        enabled=$(awk -F= '$1=="ENABLED"{v=$2} END{print v}' "$BASE$CONF")
        if [[ "$enabled" == yes ]]; then
            if systemctl is-active --quiet plex-nas.timer && systemctl is-enabled --quiet plex-nas.timer; then health_ok "Automatic recovery enabled"
            else health_missing "NAS recovery is enabled in settings but timer is unavailable or inactive"; fi
        elif [[ "$enabled" == no ]]; then
            status_line OFF "  NAS setup disabled; Plex remains stopped"
        fi
    fi
    if (( HEALTH_BLOCKED )); then printf '\nCore status: REVIEW REQUIRED. Unknown files or lost settings will not be overwritten.\n'; return 5; fi
    if (( HEALTH_MISSING )); then printf '\nCore status: REPAIR AVAILABLE. Some components are missing or damaged.\n'; return 4; fi
    printf '\nCore status: OK. Installed components are present.\n'
}

# The transient condition prevents a vendor package upgrade from starting
# Plex before its managed storage gate is ready; a full service mask is not supported.
ensure_plex_startup_guard() {
    if (( GUARD_CREATED )); then return 0; fi
    if [[ -e "$BASE/etc/systemd/system/plexmediaserver.service" || -L "$BASE/etc/systemd/system/plexmediaserver.service" ]]; then
        fail "Plex does not support a complete service override. Review it before installing."; return 1
    fi
    if [[ -e "$BASE$INSTALL_GUARD" || -L "$BASE$INSTALL_GUARD" ]]; then
        fail "A previous Plex installation startup guard remains."; return 1
    fi
    printf '[Unit]\nConditionPathExists=%s/allow-plex-start\n' "$STAGE" > "$STAGE/install-guard"
    publish_file "$STAGE/install-guard" "$INSTALL_GUARD" 644
    GUARD_CREATED=1
    systemctl daemon-reload
}

# Check the selected version against the signed Plex public repository index.
# Do not silently prefer a different repository supplying the same package.
verify_plex_candidate() {
    local policy candidate digest
    policy=$(LC_ALL=C apt-cache policy plexmediaserver) || return 1
    candidate=$(awk '$1=="Candidate:" {print $2;exit}' <<< "$policy")
    [[ -n "$candidate" && "$candidate" != '(none)' ]] ||
        { fail "No Plex package candidate from the refreshed APT index."; return 1; }
    if ! awk -v candidate="$candidate" '
        $1=="***" {version=$2;next}
        NF==2 && $2 ~ /^-?[0-9]+$/ {version=$1;next}
        version==candidate && $1 ~ /^-?[0-9]+$/ {
            if ($2 ~ /^https:\/\/repo\.plex\.tv\/deb\/?$/ && $3=="public/main") official=1
            else if ($2!="/var/lib/dpkg/status") foreign=1
        }
        END {exit !(official&&!foreign)}' <<< "$policy"; then
        fail "APT's Plex candidate is not exclusively available from the official public repository. Review APT sources and policy."; return 1
    fi
    digest=$(LC_ALL=C apt-cache show "plexmediaserver=$candidate" |
        awk '$1=="SHA256:" {print $2}' | LC_ALL=C sort -u) || return 1
    [[ "$digest" =~ ^[a-f0-9]{64}$ ]] ||
        { fail "Cannot identify one verified Plex archive digest in APT's signed index."; return 1; }
    PLEX_APPROVED_VERSION="$candidate"
    PLEX_APPROVED_DIGEST="$digest"
}

# Debian owns package selection and locking. The simulation gives a useful early
# warning; a temporary version-2 APT hook checks the actual dpkg plan under APT's
# lock, without changing the system's package preferences or existing hooks.
write_apt_guard() {
    local protect_ssh=no
    printf "%s\n" "$MODE" > "$STAGE/apt-mode"
    if [[ -n "${SSH_CONNECTION:-}" ]] || dependency_present openssh-server; then protect_ssh=yes; fi
    printf '%s\n%s\n%s\n' "${PLEX_APPROVED_VERSION:-}" "${PLEX_APPROVED_DIGEST:-}" "$protect_ssh" > "$STAGE/apt-approved"
    cat > "$STAGE/apt-guard" <<'APT_GUARD'
#!/usr/bin/env bash
set -euo pipefail
mapfile -t approved < "$(dirname "$0")/apt-approved"
[[ "${#approved[@]}" == 3 ]] || exit 1
IFS= read -r mode < "$(dirname "$0")/apt-mode"
IFS= read -r header
[[ "$header" == 'VERSION 2' ]] || { echo "PlexInstaller: unknown APT hook protocol; aborting." >&2; exit 1; }
separator=no
while IFS= read -r line; do
    if [[ -z "$line" ]]; then separator=yes; break; fi
done
[[ "$separator" == yes ]] || { echo "PlexInstaller: incomplete APT hook input; aborting." >&2; exit 1; }
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    read -r package before direction after action <<< "$line"
    [[ -n "$package" && -n "$before" && -n "$after" && -n "$action" &&
       ( "$direction" == '<' || "$direction" == '>' || "$direction" == '=' ) ]] ||
       { echo "PlexInstaller: malformed APT action; aborting." >&2; exit 1; }
    package="${package%%:*}"
    if [[ "$mode" == uninstall ]]; then
        [[ "$action" == '**REMOVE**' && "$package" == plexmediaserver ]] ||
            { echo "Unapproved uninstall action for $package" >&2; exit 1; }
        continue
    fi
    case "$action" in
        '**REMOVE**'|'**PURGE**')
            if [[ "$package" == plexmediaserver || ( "$package" == openssh-server && "${approved[2]}" == yes ) ]]; then
                echo "PlexInstaller: actual APT transaction would remove $package; refusing." >&2; exit 1
            fi
            ;;
        '**CONFIGURE**') ;;
        *)
            if [[ "$package" == plexmediaserver ]]; then
                [[ -n "${approved[0]}" && "$after" == "${approved[0]}" && "${approved[1]}" =~ ^[a-f0-9]{64}$ && -f "$action" ]] ||
                    { echo "PlexInstaller: unapproved Plex archive or version; refusing." >&2; exit 1; }
                printf '%s  %s\n' "${approved[1]}" "$action" | sha256sum --check --status ||
                    { echo "PlexInstaller: Plex archive differs from the signed repository candidate; refusing." >&2; exit 1; }
            fi
            ;;
    esac
done
APT_GUARD
    chmod 700 "$STAGE/apt-guard"
}

guarded_apt() {
    write_apt_guard || return 1
    DEBIAN_FRONTEND=noninteractive apt-get \
        -o "DPkg::Pre-Install-Pkgs::=$STAGE/apt-guard" \
        -o "DPkg::Tools::Options::$STAGE/apt-guard::Version=2" "$@"
}

install_dependencies() {
    export DEBIAN_FRONTEND=noninteractive
    # Never remove unrelated sources; package upgrades run separately.
    local file
    for file in "$BASE"/etc/apt/sources.list.d/plex*; do
        [[ ! -e "$file" || "$file" == "$BASE/etc/apt/sources.list.d/plex.list" ]] || { fail "Another Plex APT source exists: $file"; return 1; }
    done
    if [[ "$MODE" == repair ]]; then
        # Temporarily remove only the recognized source so missing/broken signing
        # keys cannot prevent Debian dependency repair. It is in the backup.
        if [[ -f "$BASE/etc/apt/sources.list.d/plex.list" ]]; then
            rm -f -- "$BASE/etc/apt/sources.list.d/plex.list"
        fi
        local pkg
        local -a missing=() damaged=()
        for pkg in "${REQUIRED_PACKAGES[@]}"; do
            if ! dependency_present "$pkg"; then missing+=("$pkg")
            elif ! dependency_healthy "$pkg"; then damaged+=("$pkg"); fi
        done
        if (( ${#missing[@]} || ${#damaged[@]} )); then
            apt-get update --error-on=any
            if (( ${#missing[@]} )); then guarded_apt install -y "${missing[@]}"; REPAIRED_PACKAGES=("${missing[@]}"); fi
            if (( ${#damaged[@]} )); then guarded_apt install -y --reinstall "${damaged[@]}"; REINSTALLED_PACKAGES=("${damaged[@]}"); fi
        fi
    else
        apt-get update --error-on=any
        guarded_apt install -y ca-certificates curl gnupg cifs-utils smbclient netcat-openbsd nano util-linux iproute2
    fi
    # Verify exactly one primary key, not merely the first key in a bundle.
    curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 https://downloads.plex.tv/plex-keys/PlexSign.v2.key -o "$STAGE/plex.key"
    verify_plex_key "$STAGE/plex.key" || { fail "Plex signing key verification failed."; return 1; }
    gpg --batch --yes --dearmor -o "$STAGE/plex.gpg" "$STAGE/plex.key"
    publish_file "$STAGE/plex.gpg" /etc/apt/keyrings/plexmediaserver.v2.gpg 644
    printf '%s\n' 'deb [signed-by=/etc/apt/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main' > "$STAGE/plex.list"
    publish_file "$STAGE/plex.list" /etc/apt/sources.list.d/plex.list 644
    apt-get update --error-on=any
    verify_plex_candidate
    if ! package_installed || { [[ "$MODE" == repair ]] && ! plex_payload_present; }; then
        # Plex's pre-install script rejects /etc/systemd/system/plexmediaserver.service,
        # including the symlink created by a mask. Use a transient *condition* drop-in
        # instead: systemd skips activation without reporting a failed start job.
        # Keep the guard until our permanent storage check has been installed.
        ensure_plex_startup_guard
        if package_installed; then guarded_apt install -y --reinstall "plexmediaserver=$PLEX_APPROVED_VERSION"; PLEX_PACKAGE_ACTION=reinstalled
        else guarded_apt install -y "plexmediaserver=$PLEX_APPROVED_VERSION"; PLEX_PACKAGE_ACTION=restored; fi
        if systemctl is-active --quiet plexmediaserver.service; then
            systemctl stop plexmediaserver.service
            fail "Plex started despite its installation guard; installation stopped."; return 1
        fi
    fi
    package_installed || { fail "Plex package installation did not complete."; return 1; }
    if [[ "$MODE" == install ]]; then report_plex_package_version; fi
    id plex >/dev/null
    if [[ "$MODE" == repair ]]; then
        plex_payload_present || { fail "Plex package payload is still missing."; return 1; }
        local pkg
        for pkg in "${REQUIRED_PACKAGES[@]}"; do
            dependency_healthy "$pkg" || { fail "Dependency $pkg is still missing."; return 1; }
        done
    fi
}

validate_existing() {
    local cmd
    package_installed || { fail "Existing managed setup has no installed Plex package."; return 1; }
    for cmd in mount.cifs smbclient nc setpriv timeout ip; do command -v "$cmd" >/dev/null || { fail "Existing install is missing $cmd. Install the missing dependency before upgrading."; return 1; }; done
    [[ "$(stat -c '%u:%a' "$BASE$CONF")" == '0:600' ]] || { fail "Existing config must be root-owned and mode 600."; return 1; }
    bash "$STAGE/manager" validate-config
}

stage_payload() {
    STAGE=$(mktemp -d "$BASE/tmp/plex-installer.XXXXXXXX")
    cat > "$STAGE/manager" <<'MANAGER'
#!/bin/bash

set -u
umask 077
VERSION=1.6

CONF="/etc/plex-nas.conf"
MOUNT="/mnt/Plex"
CRED=""

log() {
    echo "[$(date '+%F %T')] $*"
}

cleanup() {
    if [ -n "$CRED" ]; then
        rm -f -- "$CRED"
    fi
}

trap cleanup EXIT

if [ "$(id -u)" -ne 0 ]; then
    echo "Run using sudo."
    exit 1
fi

# ==========================================
# CONFIGURATION MANAGEMENT
# ==========================================

secure_config() {
    [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%a' -- "$1")" == 0:600 ]]
}

load_config() {
    local config_path="${1:-$CONF}"

    ENABLED=no
    NAS_IP=""
    NAS_SHARE=""
    NAS_USER=""
    NAS_PASSWORD=""
    NAS_DOMAIN=""
    SMB_VERSION=default
    ACCESS_MODE=ro
    CONNECT_TIMEOUT=5
    DISCOVERY_TIMEOUT=20
    MOUNT_TIMEOUT=30
    READ_TIMEOUT=10
    HEALTHY_INTERVAL=60
    RETRY_INTERVAL=15
    FAILURE_THRESHOLD=3
    ECHO_INTERVAL=10
    AUTH_BACKOFF_MAX=900

    if ! secure_config "$config_path"; then
        log "Configuration must be a regular root-owned file with mode 600."
        return 1
    fi

    # Read configuration without executing it.

    while IFS= read -r LINE || [ -n "$LINE" ]; do

        case "$LINE" in
            \#*|"") continue ;;
        esac

        KEY="${LINE%%=*}"
        VALUE="${LINE#*=}"

        case "$KEY" in
            ENABLED|NAS_IP|NAS_SHARE|NAS_USER|\
            NAS_PASSWORD|NAS_DOMAIN|SMB_VERSION|\
            ACCESS_MODE|CONNECT_TIMEOUT|\
            DISCOVERY_TIMEOUT|MOUNT_TIMEOUT|READ_TIMEOUT|\
            HEALTHY_INTERVAL|RETRY_INTERVAL|FAILURE_THRESHOLD|\
            ECHO_INTERVAL|AUTH_BACKOFF_MAX)

                printf -v "$KEY" '%s' "$VALUE"
                ;;
        esac

    done < "$config_path"

    SOURCE="//$NAS_IP/$NAS_SHARE"
    case "$ENABLED" in yes|no) ;; *) log "Invalid ENABLED value."; return 1;; esac

    return 0
}

valid_address() {

    local ADDRESS="$1"

    if [ -z "$ADDRESS" ]; then
        return 1
    fi

    if [[ "$ADDRESS" == -* ]] ||
       [[ "$ADDRESS" == */* ]] ||
       [[ "$ADDRESS" =~ [[:space:]] ]]; then
        return 1
    fi

    return 0
}

validate_config() {

    if [ "$ENABLED" != yes ]; then
        log "Storage configuration is disabled."
        return 1
    fi

    if ! valid_address "$NAS_IP"; then
        log "Invalid storage address."
        return 1
    fi

    if [ -z "$NAS_USER" ] ||
       [ -z "$NAS_SHARE" ]; then

        log "Missing username or shared folder."
        return 1
    fi

    if [[ "$NAS_SHARE" == */* ]]; then
        log "Invalid shared folder name."
        return 1
    fi

    case "$ACCESS_MODE" in
        ro|rw) ;;
        *)
            log "ACCESS_MODE must be ro or rw."
            return 1
            ;;
    esac

    case "$SMB_VERSION" in
        default|3.1.1|3.0|2.1) ;;
        *)
            log "Invalid SMB_VERSION."
            return 1
            ;;
    esac

    for KEY in CONNECT_TIMEOUT DISCOVERY_TIMEOUT \
        MOUNT_TIMEOUT READ_TIMEOUT HEALTHY_INTERVAL RETRY_INTERVAL \
        FAILURE_THRESHOLD ECHO_INTERVAL AUTH_BACKOFF_MAX
    do
        if ! [[ "${!KEY}" =~ ^[1-9][0-9]{0,3}$ ]]; then
            log "Invalid timeout: $KEY"
            return 1
        fi
    done

    return 0
}

save_config() {

    local TMP destination="${1:-$CONF}"

    TMP=$(mktemp "$(dirname "$destination")/.plex-nas.conf.XXXXXX") || return 1

    cat > "$TMP" <<EOF
# ==========================================
# PLEX STORAGE CONFIGURATION
# ==========================================
# Interactive setup: sudo plex-nas configure
# Manual editing:    sudo plex-nas edit
# Apply changes:     sudo plex-nas restart
#
# Do not surround values with quotation marks.
# ==========================================

# Enable automatic recovery: yes or no
ENABLED=$ENABLED

# Storage IP address
NAS_IP=$NAS_IP

# Storage username
NAS_USER=$NAS_USER

# Storage password
NAS_PASSWORD=$NAS_PASSWORD

# Optional SMB domain
NAS_DOMAIN=$NAS_DOMAIN

# Shared folder name
NAS_SHARE=$NAS_SHARE

# SMB version: default, 3.1.1, 3.0, 2.1
SMB_VERSION=$SMB_VERSION

# Access mode: ro or rw
ACCESS_MODE=$ACCESS_MODE

# Timeouts in seconds
CONNECT_TIMEOUT=$CONNECT_TIMEOUT
DISCOVERY_TIMEOUT=$DISCOVERY_TIMEOUT
MOUNT_TIMEOUT=$MOUNT_TIMEOUT
READ_TIMEOUT=$READ_TIMEOUT

# Recovery policy (seconds)
HEALTHY_INTERVAL=$HEALTHY_INTERVAL
RETRY_INTERVAL=$RETRY_INTERVAL
FAILURE_THRESHOLD=$FAILURE_THRESHOLD
ECHO_INTERVAL=$ECHO_INTERVAL
AUTH_BACKOFF_MAX=$AUTH_BACKOFF_MAX
EOF
    if [ "$?" -ne 0 ]; then rm -f -- "$TMP"; return 1; fi

    chmod 600 "$TMP" && chown root:root "$TMP" && mv -fT "$TMP" "$destination" || { rm -f -- "$TMP"; return 1; }

    sync -f "$(dirname "$destination")" || return 1
    log "Configuration saved."
}

create_credentials() {

    cleanup

    CRED=$(mktemp /run/plex-nas-credentials.XXXXXX) || return 1

    chmod 600 "$CRED" || return 1

    printf 'username=%s\npassword=%s\n' \
        "$NAS_USER" "$NAS_PASSWORD" > "$CRED" || return 1

    if [ -n "$NAS_DOMAIN" ]; then
        printf 'domain=%s\n' "$NAS_DOMAIN" >> "$CRED" || return 1
    fi
}

# ==========================================
# MOUNT MANAGEMENT
# ==========================================

# Mount identity and security options are checked separately from I/O health.
# An incorrect or unsafe mount never qualifies for the transient failure grace.
mount_path_safe() {
    local parent mode
    [[ "$(realpath -m -- "$MOUNT")" == "$(realpath -ms -- "$MOUNT")" ]] &&
        [[ ! -e "$MOUNT" || -d "$MOUNT" ]] && [[ ! -L "$MOUNT" ]] || return 1
    parent=$(dirname "$MOUNT")
    [[ -d "$parent" && "$(stat -c %u -- "$parent")" == 0 ]] || return 1
    mode=$(stat -c %a -- "$parent") || return 1
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 ))
}

ensure_mount_target() {
    mount_path_safe || { log "Unsafe mount path: $MOUNT"; return 1; }
    mountpoint -q "$MOUNT" && return 1
    if [[ ! -d "$MOUNT" ]]; then mkdir -- "$MOUNT" || return 1; fi
    [[ "$(stat -c %u -- "$MOUNT")" == 0 ]] || return 1
    local contents
    contents=$(find "$MOUNT" -mindepth 1 -maxdepth 1 -print -quit) || return 1
    [[ -z "$contents" ]] || { log "Refusing to hide local files at $MOUNT."; return 1; }
    chmod 000 -- "$MOUNT"
}

mount_safe() {
    mount_path_safe || return 1
    local current_source options flag
    current_source=$(findmnt -n -M "$MOUNT" -t cifs -o SOURCE) || return 1
    [ "$current_source" = "$SOURCE" ] || return 1
    options=$(findmnt -n -M "$MOUNT" -t cifs -o VFS-OPTIONS) || return 1
    for flag in "$ACCESS_MODE" nosuid nodev noexec; do
        case ",$options," in *",$flag,"*) ;; *) return 1;; esac
    done
    case "$ACCESS_MODE:$options" in
        ro:*) [[ ",$options," != *,rw,* ]] || return 1 ;;
        rw:*) [[ ",$options," != *,ro,* ]] || return 1 ;;
        *) return 1 ;;
    esac
}

verify_mount() {
    mount_safe || return 1
    timeout -k 3 "$READ_TIMEOUT" \
        setpriv --reuid=plex --regid=plex --init-groups ls -AU "$MOUNT" \
        >/dev/null 2>&1
}

connect_storage() {

    mount_path_safe || return 1
    load_config "${1:-$CONF}" || return 1
    validate_config || return 1

    if ! nc -z -w "$CONNECT_TIMEOUT" \
        "$NAS_IP" 445; then

        log "Storage SMB port 445 unavailable."
        return 1
    fi

    if verify_mount; then
        log "Storage mounted and accessible."
        return 0
    fi

    if mountpoint -q "$MOUNT"; then
        local mounted_source
        mounted_source=$(findmnt -n -M "$MOUNT" -t cifs -o SOURCE) || mounted_source=""
        if [ "$mounted_source" != "$SOURCE" ]; then
            log "Unexpected mount at $MOUNT; Plex must stay stopped. Review the mount manually."
            return 1
        fi

        log "Existing mount requires recovery."

        systemctl stop plexmediaserver.service \
            || return 1

        if ! timeout -k 5 30 umount "$MOUNT"; then
            log "Mount is busy. Will retry later."
            return 1
        fi
    fi

    ensure_mount_target || return 1

    create_credentials || return 1

    PLEX_UID=$(id -u plex)
    PLEX_GID=$(id -g plex)

    OPTIONS="credentials=$CRED"
    OPTIONS="$OPTIONS,uid=$PLEX_UID,gid=$PLEX_GID"
    OPTIONS="$OPTIONS,file_mode=0644,dir_mode=0755"
    OPTIONS="$OPTIONS,$ACCESS_MODE"
    OPTIONS="$OPTIONS,nosuid,nodev,noexec"
    OPTIONS="$OPTIONS,cache=strict,echo_interval=$ECHO_INTERVAL"

    if [ "$SMB_VERSION" != default ]; then
        OPTIONS="$OPTIONS,vers=$SMB_VERSION"
    fi

    log "Mounting $SOURCE to $MOUNT"

    local MOUNT_OUTPUT
    MOUNT_OUTPUT=$(timeout -k 5 "$MOUNT_TIMEOUT" \
        mount -t cifs "$SOURCE" "$MOUNT" \
        -o "$OPTIONS" 2>&1)
    RESULT=$?
    if [ "$RESULT" -ne 0 ]; then
        printf '%s\n' "$MOUNT_OUTPUT"
        if grep -qiE 'permission denied|error\(13\)|logon.failure|access.denied' <<< "$MOUNT_OUTPUT"; then
            return_auth=1
        fi
    fi

    cleanup
    CRED=""

    if [ "$RESULT" -ne 0 ]; then
        log "Mount failed. Exit code: $RESULT"
        return 1
    fi

    # One lightweight safety check.
    # No additional installation retry loop.

    if verify_mount; then
        log "PASS: Storage mounted successfully."
        log "PASS: Plex can access the shared folder."
        return 0
    fi

    log "Mount or permission verification failed."

    if mount_path_safe && [[ "$(findmnt -n -M "$MOUNT" -t cifs -o SOURCE)" == "$SOURCE" ]]; then
        timeout -k 5 30 umount "$MOUNT" || true
    fi

    return 1
}

pause_recovery() {

    systemctl stop plex-nas.timer || return 1
    systemctl stop plex-nas.service || return 1
    systemctl stop plexmediaserver.service || return 1
    rm -f "$STATE_FILE"
}

resume_recovery() {

    rm -f "$STATE_FILE"
    systemctl reset-failed plex-nas.service \
        2>/dev/null || true

    systemctl reset-failed plexmediaserver.service \
        2>/dev/null || true

    systemctl enable --now plex-nas.timer
}

# Apply NAS changes only after the user has supplied the new settings.
# If a signal or error occurs during application, restore the previous config
# and service state while the management lock is still held.
journal_path() { printf '%s.transaction' "$CONF"; }

journal_valid() {
    local dir
    dir=$(journal_path)
    [[ -d "$dir" && ! -L "$dir" && "$(stat -c '%u:%a' -- "$dir")" == 0:700 ]] &&
        secure_config "$dir/previous.conf" && secure_config "$dir/candidate.conf" &&
        secure_config "$dir/state"
}

publish_config() {
    local source="$1" tmp
    secure_config "$source" || return 1
    tmp=$(mktemp "$(dirname "$CONF")/.plex-nas.conf.XXXXXX") || return 1
    cp -p -- "$source" "$tmp" && mv -fT -- "$tmp" "$CONF" &&
        sync -f "$(dirname "$CONF")" || { rm -f -- "$tmp"; return 1; }
}

clear_journal() {
    local dir retired
    dir=$(journal_path)
    journal_valid || return 1
    retired=$(mktemp -d "$(dirname "$CONF")/.plex-nas-finished.XXXXXX") || return 1
    mv -T -- "$dir" "$retired" || return 1
    sync -f "$(dirname "$CONF")" || return 1
    rm -rf -- "$retired"
}

prepare_nas_change() {
    local dir staged mounted_source
    dir=$(journal_path)
    [[ ! -e "$dir" && ! -L "$dir" ]] || return 1
    mount_path_safe || return 1
    CONFIG_PREVIOUS_TIMER_ENABLED=$(systemctl is-enabled plex-nas.timer 2>/dev/null) || true
    case "$CONFIG_PREVIOUS_TIMER_ENABLED" in
        enabled|enabled-runtime|disabled) ;;
        *) log "Unexpected recovery timer enablement; no settings changed."; return 1;;
    esac
    if systemctl is-active --quiet plex-nas.timer; then CONFIG_PREVIOUS_TIMER_ACTIVE=yes; fi
    if systemctl is-active --quiet plexmediaserver.service; then CONFIG_PREVIOUS_PLEX_ACTIVE=yes; fi
    if mountpoint -q "$MOUNT"; then
        mounted_source=$(findmnt -n -M "$MOUNT" -t cifs -o SOURCE) || return 1
        if [[ "$mounted_source" != "$CONFIG_PREVIOUS_SOURCE" || "$CONFIG_PREVIOUS_ENABLED" != yes ]]; then
            log "Unexpected mount at $MOUNT; no settings changed."
            return 1
        fi
        CONFIG_PREVIOUS_MOUNTED=yes
    fi
    staged=$(mktemp -d "$(dirname "$CONF")/.plex-nas-transaction.XXXXXX") || return 1
    cp -p -- "$CONF" "$staged/previous.conf" &&
        save_config "$staged/candidate.conf" &&
        printf '%s %s %s %s\n' "$CONFIG_PREVIOUS_TIMER_ENABLED" "$CONFIG_PREVIOUS_TIMER_ACTIVE" \
           "$CONFIG_PREVIOUS_PLEX_ACTIVE" "$CONFIG_PREVIOUS_MOUNTED" > "$staged/state" &&
        sync -f "$staged" &&
        mv -T -- "$staged" "$dir" && sync -f "$(dirname "$CONF")" ||
        { rm -rf -- "$staged"; return 1; }
    CONFIG_DIRTY=1
    # Keep the timer active across a hard crash. Its recovery job cannot
    # mutate anything while the management lock is held.
    systemctl enable --now plex-nas.timer || return 1
    systemctl stop plex-nas.service || return 1
    systemctl stop plexmediaserver.service || return 1
    rm -f "$STATE_FILE"
    if [[ "$CONFIG_PREVIOUS_MOUNTED" == yes ]]; then
        while mountpoint -q "$MOUNT"; do
            if timeout -k 5 30 umount "$MOUNT"; then break; fi
            log "Existing NAS mount is busy."
            if ! retry_or_skip_nas </dev/tty; then return 3; fi
        done
    fi
    # Mark that the next mount may be the candidate even when both share paths match.
    printf 'candidate\n' > "$dir/mount-phase" && sync -f "$dir"
}

rollback_nas_change() {
    local dir failed=0 mounted_source previous_source candidate_source
    cleanup
    CRED=""
    dir=$(journal_path)
    journal_valid || { log "Unsafe or incomplete NAS recovery journal; manual review required."; return 1; }
    read -r CONFIG_PREVIOUS_TIMER_ENABLED CONFIG_PREVIOUS_TIMER_ACTIVE CONFIG_PREVIOUS_PLEX_ACTIVE CONFIG_PREVIOUS_MOUNTED < "$dir/state" || return 1
    case "$CONFIG_PREVIOUS_TIMER_ENABLED" in enabled|enabled-runtime|disabled) ;; *) return 1;; esac
    for value in "$CONFIG_PREVIOUS_TIMER_ACTIVE" "$CONFIG_PREVIOUS_PLEX_ACTIVE" "$CONFIG_PREVIOUS_MOUNTED"; do
        case "$value" in yes|no) ;; *) return 1;; esac
    done
    load_config "$dir/candidate.conf" || return 1
    candidate_source="$SOURCE"
    load_config "$dir/previous.conf" || return 1
    previous_source="$SOURCE"
    CONFIG_PREVIOUS_ENABLED="$ENABLED"
    if [[ "${1:-}" != recover ]]; then systemctl stop plex-nas.service || return 1; fi
    systemctl stop plexmediaserver.service || return 1
    # Old settings remain authoritative even if an interrupted commit
    # had already published the verified candidate.
    publish_config "$dir/previous.conf" || return 1
    mount_path_safe || return 1
    if mountpoint -q "$MOUNT"; then
        mounted_source=$(findmnt -n -M "$MOUNT" -t cifs -o SOURCE) || return 1
        if [[ ! -e "$dir/mount-phase" && "$CONFIG_PREVIOUS_MOUNTED" == yes && "$mounted_source" == "$previous_source" ]] && verify_mount; then
            :
        elif [[ "$mounted_source" == "$candidate_source" ]] ||
             [[ "$CONFIG_PREVIOUS_MOUNTED" == yes && "$mounted_source" == "$previous_source" ]]; then
            timeout -k 5 30 umount "$MOUNT" || return 1
        else
            log "Unexpected mount during NAS recovery; refusing to unmount."
            return 1
        fi
    fi
    if [[ "$CONFIG_PREVIOUS_MOUNTED" == yes ]]; then
        if ! verify_mount && ! connect_storage; then
            log "Previous NAS settings restored, but storage is unavailable; recovery will retry."
            return 1
        fi
    fi
    case "$CONFIG_PREVIOUS_TIMER_ENABLED" in
        enabled) systemctl enable plex-nas.timer >/dev/null || return 1;;
        enabled-runtime) systemctl enable --runtime plex-nas.timer >/dev/null || return 1;;
        disabled) systemctl disable plex-nas.timer >/dev/null || return 1;;
    esac
    # Permit the verified original config during Plex ExecStartPre only.
    printf 'restored\n' > "$dir/restored" && sync -f "$dir" || return 1
    if [[ "$CONFIG_PREVIOUS_PLEX_ACTIVE" == yes ]]; then
        if verify_mount; then systemctl start plexmediaserver.service || failed=1
        else log "Plex remains stopped until its original NAS is accessible."; failed=1; fi
    fi
    if [[ "$CONFIG_PREVIOUS_TIMER_ACTIVE" == yes ]]; then systemctl start plex-nas.timer || failed=1
    else systemctl stop plex-nas.timer || failed=1; fi
    (( failed == 0 )) && clear_journal || return 1
    return 0
}

finish_nas_change() {
    local rc=$?
    trap - EXIT
    trap '' INT TERM HUP
    if [[ "$CONFIG_DIRTY" == 1 && "$CONFIG_COMMITTED" == 0 ]]; then
        if rollback_nas_change; then
            log "Previous NAS settings and service state restored."
        else
            log "NAS restoration needs attention; run sudo plex-nas status."
            rc=1
        fi
    elif [[ "$CONFIG_DIRTY" == 0 && "$rc" != 0 ]]; then
        log "NAS configuration cancelled; previous settings and services unchanged."
    fi
    cleanup
    exit "$rc"
}

skip_config() {
    log "Storage configuration skipped; previous NAS settings retained."
    return 0
}

# ==========================================
# INTERACTIVE STORAGE SETUP
# ==========================================

# Readline supports both terminal erase conventions (Backspace and DEL),
# cursor edits and bracketed paste. Passwords stay hidden and case-sensitive.
read_nas_field() {
    local prompt="$1" variable="$2"
    if [[ "${3:-}" == secret ]]; then
        IFS= read -e -r -s -p "$prompt" "$variable" </dev/tty
    else
        read -e -r -p "$prompt" "$variable" </dev/tty
    fi
}

prompt_address() {

    local INPUT

    while true; do

        read_nas_field "Storage IP: " INPUT \
            || return 1

        case "$INPUT" in
            s|S)
                return 2
                ;;
        esac

        if valid_address "$INPUT"; then
            NAS_IP="$INPUT"
            return 0
        fi

        echo "Invalid storage address. Try again."

    done
}

retry_or_skip_nas() {
    local choice
    while read -e -r -p 'Retry NAS setup? [Y/n]: ' choice; do
        case "${choice,,}" in
            ''|y|yes) return 0 ;;
            n|no) return 1 ;;
            *) echo "Please enter Y or N." ;;
        esac
    done
    return 1
}

# Return zero to keep the current address, one to enter a new address,
# two to skip the wizard, or three if the terminal closes.
keep_current_storage_ip() {
    local choice
    while read -e -r -p 'Keep current storage IP? [Y/n]: ' choice; do
        case "${choice,,}" in
            ''|y|yes) return 0;;
            n|no) return 1;;
            s|skip) return 2;;
            *) echo "Please enter Y or N.";;
        esac
    done
    return 3
}

configure_storage() (
    CONFIG_DIRTY=0 CONFIG_COMMITTED=0
    CONFIG_PREVIOUS_TIMER_ACTIVE=no CONFIG_PREVIOUS_PLEX_ACTIVE=no CONFIG_PREVIOUS_MOUNTED=no
    CONFIG_PREVIOUS_TIMER_ENABLED="" CONFIG_CANDIDATE_SOURCE=""
    trap finish_nas_change EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    load_config || return 1
    CONFIG_PREVIOUS_ENABLED="$ENABLED"
    CONFIG_PREVIOUS_SOURCE="$SOURCE"
    configure_storage_wizard
)

configure_storage_wizard() {

    echo
    echo "=========================================="
    echo "       STORAGE CONFIGURATION"
    echo "=========================================="
    echo "After a failed authentication or mount, choose Yes to retry or No to skip."
    echo "Enter S to skip storage configuration, or Ctrl+C to cancel."
    echo "Current NAS settings stay in place until the new settings are ready."
    echo

    local ATTEMPT=0 return_auth=0
    local INPUT
    local DISCOVERY
    local DISCOVERY_RC
    local CHOICE
    local SELECTED
    local RESULT
    local i
    local -a SHARES

    # Do not suggest or prefill a storage IP.

    prompt_address
    RESULT=$?

    if [ "$RESULT" -ne 0 ]; then
        skip_config
        return $?
    fi

    while true; do
        ATTEMPT=$((ATTEMPT + 1))

        echo
        echo "===== AUTHENTICATION ATTEMPT $ATTEMPT ====="
        echo "Storage IP: $NAS_IP"

        read_nas_field "Username: " NAS_USER \
            || return 1

        case "$NAS_USER" in
            s|S)
                skip_config
                return $?
                ;;
        esac

        read_nas_field "Password: " NAS_PASSWORD secret \
            || return 1

        echo

        read_nas_field "SMB domain (optional): " NAS_DOMAIN || return 1

        DISCOVERY_RC=1
        DISCOVERY=""

        if [ -z "$NAS_USER" ]; then

            log "FAILED: Username cannot be empty."

        elif ! nc -z -w "$CONNECT_TIMEOUT" \
            "$NAS_IP" 445; then

            log "FAILED: Storage SMB connection unavailable."
            echo "Check the storage IP and TCP port 445."

        else

            log "PASS: Storage SMB port reachable."

            create_credentials || return 1

            echo "Authenticating and discovering shared folders..."

            DISCOVERY=$(timeout -k 3 "$DISCOVERY_TIMEOUT" \
                smbclient -g -L "$NAS_IP" \
                -A "$CRED" 2>&1)

            DISCOVERY_RC=$?

            cleanup
            CRED=""

            if [ "$DISCOVERY_RC" -ne 0 ]; then

                log "FAILED: Authentication or share discovery."
                printf '%s\n' "$DISCOVERY"

            fi

        fi

        # ==================================
        # FAILED AUTHENTICATION
        # ==================================

        if [ "$DISCOVERY_RC" -ne 0 ]; then

            if ! retry_or_skip_nas </dev/tty; then
                skip_config
                return $?
            fi


            echo
            echo "Current storage IP: $NAS_IP"

            RESULT=0
            keep_current_storage_ip </dev/tty || RESULT=$?
            case "$RESULT" in
                0) ;;
                1)
                    prompt_address
                    RESULT=$?
                    if (( RESULT != 0 )); then skip_config; return $?; fi
                    ;;
                2) skip_config; return $?;;
                *) return 1;;
            esac

            echo
            echo "Please enter your credentials again."

            continue

        fi

        # ==================================
        # SUCCESSFUL AUTHENTICATION
        # ==================================

        log "PASS: Authentication and discovery successful."

        mapfile -t SHARES < <(
            printf '%s\n' "$DISCOVERY" |
            awk -F'|' '$1=="Disk" && $2!="" {print $2}'
        )

        # ==================================
        # SHARED FOLDER SELECTION
        # ==================================

        while true; do

            echo
            echo "=========================================="
            echo "        AVAILABLE SHARED FOLDERS"
            echo "=========================================="

            if [ "${#SHARES[@]}" -eq 0 ]; then
                echo "No disk shares were discovered."
            else
                for i in "${!SHARES[@]}"; do
                    printf "[%d] %s\n" \
                        "$((i + 1))" "${SHARES[$i]}"
                done
            fi

            echo
            echo "[M] Enter shared folder manually"
            echo "[S] Skip storage configuration"
            echo

            read_nas_field "Select folder: " CHOICE \
                || return 1

            case "$CHOICE" in

                s|S)
                    skip_config
                    return $?
                    ;;

                m|M)
                    read_nas_field "Shared folder name: " SELECTED || return 1

                    if [ -z "$SELECTED" ] ||
                       [[ "$SELECTED" == */* ]]; then

                        echo "Invalid shared folder name."
                        continue
                    fi
                    ;;

                *)
                    if [[ "$CHOICE" =~ ^[1-9][0-9]*$ ]] &&
                       [ "${#CHOICE}" -le 5 ] &&
                       [ "$CHOICE" -le "${#SHARES[@]}" ]; then

                        SELECTED="${SHARES[$((CHOICE - 1))]}"

                    else
                        echo "Invalid selection."
                        continue
                    fi
                    ;;
            esac

            NAS_SHARE="$SELECTED"

            echo
            echo "Storage:    //$NAS_IP/$NAS_SHARE"
            echo "Mount:      $MOUNT"

            while true; do
                read_nas_field "Allow write access? [y/N]: " INPUT || return 1
                case "${INPUT,,}" in
                    y|yes) ACCESS_MODE=rw; break;;
                    ''|n|no) ACCESS_MODE=ro; break;;
                    *) echo "Please enter Y or N.";;
                esac
            done

            ENABLED=yes
            validate_config || return 1
            CONFIG_CANDIDATE_SOURCE="//$NAS_IP/$NAS_SHARE"
            local change_rc=0
            prepare_nas_change || change_rc=$?
            if [[ "$change_rc" == 3 ]]; then skip_config; return $?; fi
            (( change_rc == 0 )) || return "$change_rc"
            echo
            echo "===== MOUNTING STORAGE ====="

            while true; do
                if connect_storage "$(journal_path)/candidate.conf"; then
                    publish_config "$(journal_path)/candidate.conf" || return 1
                    echo
                    echo "PASS: Storage configuration successful."
                    resume_recovery || return 1
                    clear_journal || return 1
                    CONFIG_COMMITTED=1
                    systemctl start --no-block plex-nas.service || return 1
                    return 0
                fi

                echo
                echo "WARNING: NAS mount failed."
                if ! retry_or_skip_nas </dev/tty; then
                    skip_config
                    return $?
                fi
                echo "Retrying the NAS mount..."
            done

        done

    done

}

# ==========================================
# AUTOMATIC RECOVERY
# ==========================================

# Runtime state is numeric data only; never source it as shell code.
STATE_DIR=/run/plex-nas
STATE_FILE=$STATE_DIR/state

recover() {
    if ! load_config; then
        systemctl stop plexmediaserver.service || true
        return 1
    fi
    if [ "$ENABLED" != yes ]; then
        if systemctl is-active --quiet plexmediaserver.service; then systemctl stop plexmediaserver.service || return 1; fi
        return 0
    fi
    if ! validate_config; then
        systemctl stop plexmediaserver.service || true
        return 1
    fi
    install -d -m 700 "$STATE_DIR" || return 1
    local next=0 failures=0 auth=0 phase=unknown outage=0 now delay
    local return_auth=0
    if [ -f "$STATE_FILE" ]; then
        read -r next failures auth phase outage < "$STATE_FILE" || true
    fi
    for value in "$next" "$failures" "$auth" "$outage"; do
        if ! [[ "$value" =~ ^[0-9]{1,12}$ ]]; then
            next=0 failures=0 auth=0 phase=unknown outage=0
            break
        fi
    done
    now=$(date +%s)
    # The timer wakes cheaply every 15s; real probes follow configured intervals.
    if [ "$now" -lt "$next" ]; then return 0; fi
    delay=$RETRY_INTERVAL
    if nc -z -w "$CONNECT_TIMEOUT" "$NAS_IP" 445 >/dev/null 2>&1 &&
       verify_mount; then
        if ! systemctl is-active --quiet plexmediaserver.service; then
            systemctl start plexmediaserver.service || return 1
        fi
        if [ "$phase" != healthy ]; then
            log "Storage healthy; outage duration (observed seconds): $((outage > 0 ? now - outage : 0))"
        fi
        phase=healthy failures=0 auth=0 outage=0 delay=$HEALTHY_INTERVAL
    else
        [ "$outage" -gt 0 ] || outage=$now
        failures=$((failures + 1))
        if [ "$phase" = healthy ] || [ "$phase" = unknown ]; then
            log "Storage health check failed; starting failure counter."
        fi
        phase=degraded
        # An absent mount is unsafe immediately; a mounted share gets a grace period.
        if ! mount_safe ||
           [ "$failures" -ge "$FAILURE_THRESHOLD" ]; then
            if systemctl is-active --quiet plexmediaserver.service; then
                log "Stopping Plex after storage failure threshold."
                systemctl stop plexmediaserver.service || return 1
            fi
            if connect_storage && systemctl start plexmediaserver.service; then
                log "Storage recovered; outage duration (observed seconds): $(($(date +%s) - outage))"
                phase=healthy failures=0 auth=0 outage=0 delay=$HEALTHY_INTERVAL
            elif [ "$return_auth" -eq 1 ]; then
                auth=$((auth + 1))
                [ "$auth" -le 10 ] || auth=10
                delay=$((RETRY_INTERVAL * (1 << auth)))
                [ "$delay" -le "$AUTH_BACKOFF_MAX" ] || delay=$AUTH_BACKOFF_MAX
                log "Authentication/access failure; retry in $delay seconds."
            fi
        fi
    fi
    now=$(date +%s)
    printf '%s %s %s %s %s\n' "$((now + delay))" "$failures" "$auth" "$phase" "$outage" > "$STATE_FILE.tmp" &&
        mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

restart_storage() {
    load_config || return 1
    validate_config || return 1

    mount_path_safe || return 1
    if mountpoint -q "$MOUNT" &&
       [[ "$(findmnt -n -M "$MOUNT" -t cifs -o SOURCE)" != "$SOURCE" ]]; then
        log "Unexpected mount; refusing to unmount."
        return 1
    fi
    # Leave the timer running: the management lease prevents overlapping
    # recovery, and a busy mount must not disable future recovery.
    WAS_PLEX_ACTIVE=no
    if systemctl is-active --quiet plexmediaserver.service; then WAS_PLEX_ACTIVE=yes; fi
    systemctl stop plex-nas.service || return 1
    systemctl stop plexmediaserver.service || return 1
    if mountpoint -q "$MOUNT" && ! timeout -k 5 30 umount "$MOUNT"; then
        log "Mount is busy; recovery settings unchanged."
        if [[ "$WAS_PLEX_ACTIVE" == yes ]] && verify_mount; then systemctl start plexmediaserver.service || true; fi
        return 1
    fi

    resume_recovery || return 1

    systemctl start --no-block plex-nas.service
}

# ==========================================
# MANAGEMENT COMMANDS
# ==========================================

# Serialize manual mutations and timer work. ExecStartPre check must not acquire
# this lock, because recovery starts Plex synchronously under the same lease.
case "${1:-help}" in
    configure|edit|test|restart|start|stop|recover)
        exec 9>/run/lock/plex-nas-admin.lock || exit 1
        if ! flock -n 9; then
            [ "${1:-}" = recover ] && exit 0
            echo "Storage management is busy; retry shortly." >&2
            exit 1
        fi
        dir=$(journal_path)
        if [[ -e "$dir" || -L "$dir" ]]; then
            log "Restoring interrupted NAS configuration."
            rollback_nas_change "$1" || exit 1
            [[ "$1" != recover ]] || exit 0
        fi
        ;;
esac

case "${1:-help}" in

    version)
        echo "$VERSION"
        ;;

    inspect-mount)
        load_config && [ "$ENABLED" = yes ] && validate_config && verify_mount || exit 1
        ;;
    validate-config)
        load_config || exit 1
        if [ "$ENABLED" = yes ]; then validate_config || exit 1; fi
        ;;

    configure)
        configure_storage
        ;;

    edit)
        load_config || exit 1
        "${EDITOR:-nano}" "$CONF" || exit 1
        load_config || exit 1

        echo
        echo "Settings saved."
        echo "Apply: sudo plex-nas restart"
        ;;

    check)
        dir=$(journal_path)
        if [[ -e "$dir" || -L "$dir" ]]; then
            journal_valid && secure_config "$dir/restored" && cmp -s "$dir/previous.conf" "$CONF" || exit 1
        fi
        load_config &&
        validate_config &&
        verify_mount
        ;;

    test)
        load_config || exit 1
        validate_config || exit 1

        WAS_ACTIVE=no

        if systemctl is-active --quiet plex-nas.timer; then
            WAS_ACTIVE=yes
        fi

        systemctl stop plex-nas.timer
        systemctl stop plex-nas.service
        rm -f "$STATE_FILE"

        connect_storage
        RESULT=$?

        if [ "$WAS_ACTIVE" = yes ]; then
            resume_recovery
        fi

        exit "$RESULT"
        ;;

    recover)
        recover
        ;;

    restart)
        restart_storage
        ;;

    start)
        load_config || exit 1

        ENABLED=yes

        validate_config || exit 1
        save_config || exit 1

        resume_recovery

        systemctl start --no-block plex-nas.service
        ;;

    stop)
        load_config || exit 1
        systemctl disable --now plex-nas.timer
        pause_recovery

        load_config || exit 1

        ENABLED=no
        save_config || exit 1

        echo "Plex and automatic recovery stopped."
        ;;

    status)
        clear

        echo "===== NETWORK INTERFACES ====="
        ip -br addr

        echo
        echo "===== NETWORK ROUTES ====="
        ip route

        echo
        echo "===== PLEX VERSION ====="
        dpkg-query -W plexmediaserver

        echo
        echo "===== STORAGE SETTINGS ====="
        dir=$(journal_path)
        if [[ -e "$dir" || -L "$dir" ]]; then
            echo "Interrupted NAS configuration pending restoration."
        fi

        if load_config; then

            echo "Enabled:    $ENABLED"
            echo "Storage IP: $NAS_IP"
            echo "Username:   $NAS_USER"
            echo "Share:      $NAS_SHARE"
            echo "Access:     $ACCESS_MODE"
            echo "Protocol:   $SMB_VERSION"

            if [ -n "$NAS_IP" ]; then

                echo
                echo "===== STORAGE ROUTE ====="

                ip route get "$NAS_IP" || true

                echo
                echo "===== STORAGE CONNECTIVITY ====="

                nc -zv -w 5 "$NAS_IP" 445 || true

                echo
                echo "===== MOUNT VERIFICATION ====="

                if verify_mount; then
                    echo "PASS: Storage accessible by Plex."
                else
                    echo "Storage not mounted or inaccessible."
                fi

            else

                echo "Storage has not been configured."

            fi

        fi

        echo
        echo "===== CIFS MOUNT ====="
        findmnt -M "$MOUNT" || true

        echo
        echo "===== RECOVERY STATE ====="
        if [ -r /run/plex-nas/state ]; then
            read -r next failures auth phase outage < /run/plex-nas/state
            echo "State: $phase; consecutive failures: $failures; auth failures: $auth"
        fi
        echo "===== BLOCKED PROCESSES ====="
        ps -eo pid,stat,wchan:32,comm | awk 'NR==1 || $2 ~ /^D/'
        echo "===== RECOVERY TIMER ====="
        systemctl list-timers plex-nas.timer --no-pager

        echo
        echo "===== RECOVERY SERVICE ====="
        systemctl status plex-nas.service \
            --no-pager || true

        echo
        echo "===== PLEX SERVICE ====="
        systemctl status plexmediaserver.service \
            --no-pager || true

        echo
        echo "===== PLEX REPOSITORY ====="
        apt-cache policy plexmediaserver

        echo
        echo "===== PLEX WEB PORT ====="
        ss -lntp | grep ':32400' || true

        echo
        echo "===== INITIAL SETUP ====="
        "$0" setup
        echo
        echo "===== PLEX WEB URLS ====="

        for ADDRESS in $(hostname -I); do
            if [[ "$ADDRESS" != *:* ]]; then
                echo "http://$ADDRESS:32400/web"
            fi
        done
        ;;

    setup)
        local_identity=$(curl -fsS --max-time 5 http://127.0.0.1:32400/identity 2>/dev/null || true)
        case "$local_identity" in
            *'claimed="1"'*) echo "Plex server is claimed." ;;
            *'claimed="0"'*) echo "Plex server is not yet claimed." ;;
            *) echo "Plex claim status unavailable (server may be stopped)." ;;
        esac
        echo "Disable automatic Remote Access, Relay, GDM and DLNA unless needed."
        echo "Disable automatic emptying of library trash."
        ;;

    logs)
        journalctl -u plex-nas.service \
            -n 100 --no-pager
        ;;

    live)
        journalctl -u plex-nas.service -f
        ;;

    plexlogs)
        journalctl -u plexmediaserver.service \
            -n 100 --no-pager
        ;;

    help|*)
        echo "=========================================="
        echo "       PLEX STORAGE MANAGEMENT"
        echo "=========================================="
        echo "plex-nas version    Installed management version"
        echo "plex-nas setup      Initial claim and security guidance"
        echo "plex-nas configure  Interactive setup"
        echo "plex-nas edit       Manual configuration"
        echo "plex-nas test       Test connection"
        echo "plex-nas restart    Apply settings and remount"
        echo "plex-nas status     Complete system status"
        echo "plex-nas logs       Recovery logs"
        echo "plex-nas live       Live recovery logs"
        echo "plex-nas plexlogs   Plex application logs"
        echo "plex-nas start      Enable recovery"
        echo "plex-nas stop       Disable recovery"
        ;;
esac
MANAGER
    cat > "$STAGE/config" <<'CONFIG'
# Plex NAS configuration, root-only (mode 600). Edit using sudo plex-nas edit.
ENABLED=no
NAS_IP=
NAS_USER=
NAS_PASSWORD=
NAS_DOMAIN=
NAS_SHARE=
SMB_VERSION=default
ACCESS_MODE=ro
CONNECT_TIMEOUT=5
DISCOVERY_TIMEOUT=20
MOUNT_TIMEOUT=30
READ_TIMEOUT=10
HEALTHY_INTERVAL=60
RETRY_INTERVAL=15
FAILURE_THRESHOLD=3
ECHO_INTERVAL=10
AUTH_BACKOFF_MAX=900
CONFIG
    cat > "$STAGE/service" <<'SERVICE'
[Unit]
Description=Plex Storage Mount and Recovery
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/plex-nas recover
TimeoutStartSec=300
UMask=0077
SERVICE
    cat > "$STAGE/timer" <<'TIMER'
[Unit]
Description=Automatic Plex Storage Recovery

[Timer]
OnBootSec=10s
OnActiveSec=15s
OnUnitInactiveSec=15s
AccuracySec=1s
Unit=plex-nas.service

[Install]
WantedBy=timers.target
TIMER
    cat > "$STAGE/dropin" <<'PLEX'
[Unit]
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStartPre=+/usr/local/sbin/plex-nas check
PLEX
    bash -n "$STAGE/manager"
}

# APT owns dependency resolution. The installer never forces held, unauthenticated,
# essential-package or downgrade operations. Selecting Update / Repair approves
# the ordinary APT transaction, including dependency-related removals. Fresh
# installations perform the same update before installing Plex.
snapshot_packages() {
    LC_ALL=C dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' |
        awk -F '\t' '$3=="installed" {print $1 "\t" $2}' | LC_ALL=C sort
}
run_guest_package_upgrade() {
    local plan
    printf '\n%s\n%s\n' "$1" '=================================================='
    echo "Updating packages inside this Debian guest. APT may install or remove dependencies."
    echo "Package upgrades cannot be automatically rolled back. No automatic reboot."
    apt-get update --error-on=any
    PLEX_APPROVED_VERSION= PLEX_APPROVED_DIGEST=
    if [[ "${2:-}" == plex ]]; then verify_plex_candidate; fi
    snapshot_packages > "$STAGE/packages-before"
    plan=$(LC_ALL=C apt-get -s dist-upgrade) || return 1
    # Do not let an upgrade turn this appliance into an uninstalled Plex server
    # or remove the SSH server carrying the current management session.
    if grep -Eq '^(Remv|Purg) plexmediaserver(:[^[:space:]]+)?([[:space:]]|$)' <<< "$plan" ||
       { [[ -n "${SSH_CONNECTION:-}" ]] && grep -Eq '^(Remv|Purg) openssh-server(:[^[:space:]]+)?([[:space:]]|$)' <<< "$plan"; }; then
        printf '%s\n' "$plan"
        fail "APT would remove Plex or the active SSH server. Review package conflicts before updating."; return 1
    fi
    echo "Applying the APT package upgrade automatically (Yes)."
    guarded_apt -y -o Dpkg::Options::=--force-confold dist-upgrade
    snapshot_packages > "$STAGE/packages-after"
}
upgrade_guest_packages() {
    # Use the exact signed public repository already validated/repaired by the
    # installation health check, never a cached index after a refresh error.
    if ! safe_owned_file /etc/apt/sources.list.d/plex.list ||
       [[ "$(cat "$BASE/etc/apt/sources.list.d/plex.list")" != 'deb [signed-by=/etc/apt/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main' ]] ||
       ! safe_owned_file /etc/apt/keyrings/plexmediaserver.v2.gpg ||
       ! verify_plex_key "$BASE/etc/apt/keyrings/plexmediaserver.v2.gpg"; then
        fail "Official Plex repository or signing key is not valid; repair before package updates."; return 1
    fi
    run_guest_package_upgrade 'DEBIAN AND PLEX PACKAGE UPDATES' plex
    package_installed && plex_payload_present || { fail "Plex is missing after the package upgrade."; return 1; }
    local pkg
    for pkg in "${REQUIRED_PACKAGES[@]}"; do
        dependency_healthy "$pkg" || { fail "Required dependency missing after upgrade: $pkg"; return 1; }
    done
    if systemctl is-active --quiet plexmediaserver.service; then
        systemctl stop plexmediaserver.service
        fail "Plex started despite the update guard; update stopped."; return 1
    fi
    report_plex_package_version
}
report_plex_package_version() {
    local installed candidate
    installed=$(LC_ALL=C dpkg-query -W -f='${Version}' plexmediaserver)
    candidate=$(LC_ALL=C apt-cache policy plexmediaserver | awk '$1=="Candidate:" {print $2;exit}')
    PLEX_INSTALLED_VERSION="$installed"
    PLEX_CANDIDATE_VERSION="$candidate"
    if [[ -z "$candidate" || "$candidate" == '(none)' ]]; then
        status_line REVIEW ' APT has no Plex package candidate. Review the repository.'
    elif [[ "$installed" == "$candidate" ]]; then
        status_line OK " Plex is at the current APT candidate: $installed"
    else
        status_line REVIEW " Plex installed: $installed; APT candidate: $candidate. Check held packages or package policy."
    fi
}
report_package_changes() {
    [[ -f "$STAGE/packages-before" && -f "$STAGE/packages-after" ]] || return 0
    printf '\n%s\n%s\n' 'DEBIAN AND PLEX PACKAGE CHANGE REPORT' '--------------------------------------------------'
    local status detail changes=0
    while IFS=$'\t' read -r status detail; do
        status_line "$status" " $detail"
        changes=$((changes+1))
    done < <(awk -F '\t' '
        FILENAME==ARGV[1] {old[$1]=$2;next}
        FILENAME==ARGV[2] {new[$1]=$2;next}
        END {
            for (p in old) {
                if (!(p in new)) printf "REMOVED\t%s (%s)\n",p,old[p]
                else if (old[p]!=new[p]) printf "UPDATED\t%s (%s -> %s)\n",p,old[p],new[p]
            }
            for (p in new) if (!(p in old)) printf "CREATED\t%s (%s)\n",p,new[p]
        }' "$STAGE/packages-before" "$STAGE/packages-after" | LC_ALL=C sort -t $'\t' -k2,2)
    if (( changes == 0 )); then status_line UNCHANGED ' All installed package versions'; fi
    if [[ -f "$BASE/run/reboot-required" ]]; then
        status_line REPAIR ' Debian requests a reboot. Reboot manually when convenient.'
    else
        status_line INFO ' No reboot requested by package hooks.'
    fi
}

# Revalidate immediately before changing permissions, including after APT.
prepare_installer_mount_target() {
    local contents
    [[ ! -L "$BASE/mnt" && ! -L "$BASE/mnt/Plex" &&
       ( ! -e "$BASE/mnt/Plex" || -d "$BASE/mnt/Plex" ) ]] ||
        { fail "Unexpected mount path; refusing to change ownership or permissions."; return 1; }
    if findmnt -n -M /mnt/Plex >/dev/null 2>&1; then fail "Mount appeared during install."; return 1; fi
    mkdir -p -- "$BASE/mnt/Plex"
    contents=$(find "$BASE/mnt/Plex" -mindepth 1 -maxdepth 1 -print -quit) || return 1
    [[ -z "$contents" ]] || { fail "Refusing to hide local files at /mnt/Plex."; return 1; }
}

apply_managed() {
    # Stop timer before recovery job to prevent a new invocation.
    local unit mount_contents
    for unit in "${UNITS[@]}"; do
        if systemctl is-active --quiet "$unit"; then systemctl stop "$unit"; fi
    done
    if [[ "$MODE" == install ]]; then
        # Bring the dedicated guest up to date before resolving Plex dependencies.
        run_guest_package_upgrade 'DEBIAN PACKAGE UPDATES'
        install_dependencies
        snapshot_packages > "$STAGE/packages-after"
        prepare_installer_mount_target
        chown root:root "$BASE/mnt/Plex"
        chmod 000 "$BASE/mnt/Plex"
        publish_file "$STAGE/config" "$CONF" 600
    elif [[ "$MODE" == repair ]]; then
        install_dependencies
        if [[ ! -d "$BASE/mnt/Plex" ]]; then
            prepare_installer_mount_target
            REPAIR_MOUNT_CREATED=1
            chown root:root "$BASE/mnt/Plex"
            chmod 000 "$BASE/mnt/Plex"
        elif ! findmnt -n -M /mnt/Plex >/dev/null 2>&1; then
            # Do not overwrite an existing mount directory or its permissions.
            mount_contents=$(find "$BASE/mnt/Plex" -mindepth 1 -maxdepth 1 -print -quit) || { fail "Cannot inspect mount directory."; return 1; }
            [[ -z "$mount_contents" ]] || { fail "Local mount directory is not empty."; return 1; }
        fi
    fi
    publish_file "$STAGE/manager" "$MANAGER" 755
    publish_file "$STAGE/service" /etc/systemd/system/plex-nas.service 644
    publish_file "$STAGE/timer" /etc/systemd/system/plex-nas.timer 644
    publish_file "$STAGE/dropin" /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf 644
    systemctl daemon-reload
    startup_guard_effective || { fail "Startup gate ineffective or overridden."; return 1; }
    systemctl disable plexmediaserver.service
    bash "$BASE$MANAGER" validate-config
    # Ensure systemd can load the new definitions, without starting recovery.
    systemd-analyze verify "$BASE/etc/systemd/system/plex-nas.service" "$BASE/etc/systemd/system/plex-nas.timer"
    if [[ "$MODE" == upgrade || "$MODE" == repair ]]; then
        ensure_plex_startup_guard
        upgrade_guest_packages
        systemctl daemon-reload
        systemctl disable plexmediaserver.service
        systemd-analyze verify "$BASE/etc/systemd/system/plex-nas.service" "$BASE/etc/systemd/system/plex-nas.timer"
    fi
    if (( GUARD_CREATED )); then
        # The permanent ExecStartPre gate and disabled NAS configuration are now
        # present. Remove only the transient drop-in created by this transaction.
        rm -f -- "$BASE$INSTALL_GUARD"
        systemctl daemon-reload
        GUARD_CREATED=0
    fi
    startup_guard_effective || { fail "Startup protection changed."; return 1; }
    if [[ "$MODE" == repair ]]; then
        rm -f -- "$BASE/run/plex-nas/state"
        if [[ "$(awk -F= '$1=="ENABLED"{v=$2} END{print v}' "$BASE$CONF")" == yes ]]; then
            systemctl enable plex-nas.timer
            systemctl start plex-nas.timer
            if [[ "${WAS_ACTIVE[plexmediaserver.service]}" == yes ]] && bash "$BASE$MANAGER" check; then systemctl start plexmediaserver.service; fi
        else
            systemctl disable plex-nas.timer
        fi
    elif [[ "$MODE" == upgrade ]]; then
        # Maintain existing enablement and running intent. Never alter config bytes.
        rm -f -- "$BASE/run/plex-nas/state"
        if [[ "${WAS_ACTIVE[plexmediaserver.service]}" == yes ]]; then
            if bash "$BASE$MANAGER" check; then
                systemctl start plexmediaserver.service
            else
                echo "Storage is unavailable or unsafe; Plex remains stopped until recovery."
            fi
        fi
        if [[ "${WAS_ACTIVE[plex-nas.timer]}" == yes ]]; then
            # Asynchronous: recovery cannot acquire the install lease until we release it.
            systemctl start plex-nas.timer
        fi
    fi
}

verify_managed_ownership() {
    local path
    for path in "$CONF" "$MANAGER" /etc/systemd/system/plex-nas.service /etc/systemd/system/plex-nas.timer /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf; do
        [[ -f "$BASE$path" && ! -L "$BASE$path" && "$(stat -c %u "$BASE$path")" == 0 && -z "$(find "$BASE$path" -maxdepth 0 -perm /022 -print)" ]] || { fail "Incomplete or unexpected managed file at $path; review manually."; return 1; }
    done
    grep -Fq 'CONF="/etc/plex-nas.conf"' "$BASE$MANAGER" &&
    grep -Fq 'PLEX STORAGE MANAGEMENT' "$BASE$MANAGER" &&
    grep -Fxq 'ExecStart=/usr/local/sbin/plex-nas recover' "$BASE/etc/systemd/system/plex-nas.service" &&
    grep -Fxq 'Unit=plex-nas.service' "$BASE/etc/systemd/system/plex-nas.timer" &&
    grep -Fxq 'ExecStartPre=+/usr/local/sbin/plex-nas check' "$BASE/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf" ||
        { fail "Existing files do not match PlexInstaller-managed services."; return 1; }
    [[ "$(stat -c '%u:%a' "$BASE$CONF")" == '0:600' ]] || { fail "Expected root-owned NAS configuration (mode 600)."; return 1; }
}

# Match the full confirmation word. Accept either capitalization, terminal
# whitespace and the bracketed-paste markers some SSH clients supply.
confirm_uninstall() {
    local answer=
    while IFS= read -e -r -p 'Type UNINSTALL to proceed, or CANCEL to exit: ' answer; do
        answer="${answer#$'\e[200~'}"
        answer="${answer%$'\r'}"
        answer="${answer%$'\e[201~'}"
        if [[ "${answer,,}" =~ ^[[:space:]]*uninstall[[:space:]]*$ ]]; then
            echo "Uninstall confirmation accepted."
            return 0
        fi
        if [[ "${answer,,}" =~ ^[[:space:]]*(n|no|0|cancel)[[:space:]]*$ ]]; then
            echo "Uninstall cancelled; nothing removed."
            return 3
        fi
        echo "Confirmation not recognized. Type uninstall or cancel."
    done
    echo "No confirmation received from the terminal. Uninstall cancelled; nothing removed."
    return 3
}

# Plex's documented default Debian data directory contains local server identity,
# account settings, database and metadata. Never traverse custom paths or mounts.
PLEX_DATA_PATH='/var/lib/plexmediaserver/Library/Application Support/Plex Media Server'
REMOVE_PLEX_DATA=0

confirm_plex_data_reset() {
    local answer= mode="${1:-uninstall}"
    if [[ "$mode" == reset ]]; then
        echo "Reset Plex keeps the installed application, NAS configuration and firewall."
    else
        echo "Optional clean reinstall: remove local Plex data after uninstall."
    fi
    echo "Permanently deletes the local server identity, settings, library database and metadata."
    echo "Media on the NAS is not deleted."
    while read -e -r -p 'Delete all local Plex server settings and data? [y/N] ' answer; do
        case "${answer,,}" in
            ''|n|no) return 1;;
            y|yes) return 0;;
            *) echo "Please enter Y or N.";;
        esac
    done
    return 1
}

plex_mountinfo() { cat /proc/self/mountinfo; }
# Inspect systemd's actual environment sources without sourcing or printing
# credentials. Unknown/custom paths must be handled manually.
plex_support_path_is_default() {
    local env files line file value values
    env=$(systemctl show --property=Environment --value plexmediaserver.service 2>/dev/null) || return 1
    if [[ "$env" == *PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=* ]]; then
        if [[ "$(grep -o 'PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=' <<< "$env" | wc -l)" != 1 ]] ||
           [[ "$env " != *'PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=/var/lib/plexmediaserver/Library/Application Support '* &&
              "$env" != *'"PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=/var/lib/plexmediaserver/Library/Application Support"'* &&
              "$env " != *'PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=/var/lib/plexmediaserver/Library/Application\x20Support '* ]]; then
            return 1
        fi
    fi
    files=$(systemctl show --property=EnvironmentFiles --value plexmediaserver.service 2>/dev/null) || return 1
    # The native vendor unit may use /etc/default/plexmediaserver. Also check
    # listed environment files; refuse unrecognized path syntax, rather than
    # silently deleting the default directory of a customized installation.
    local -a sources=("$BASE/etc/default/plexmediaserver")
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$line" =~ ^(/[^[:space:]]+)[[:space:]]+\(ignore_errors=(yes|no)\)$ ]]; then
            file="${BASH_REMATCH[1]}"
            if [[ "${BASH_REMATCH[2]}" == no && ! -f "$BASE$file" ]]; then return 1; fi
            sources+=("$BASE$file")
        else return 1; fi
    done <<< "$files"
    for file in "${sources[@]}"; do
        [[ -e "$file" || -L "$file" ]] || continue
        [[ -f "$file" && -r "$file" ]] || return 1
        # Any non-literal or non-default override needs manual assessment.
        values=$(awk '/^[[:space:]]*(export[[:space:]]+)?PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR[[:space:]]*=/ {
            sub(/^[^=]*=[[:space:]]*/, "PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR="); sub(/[[:space:]]+$/, ""); print }' "$file") || return 1
        [[ -n "$values" ]] || continue
        while IFS= read -r value; do
            value="${value#*=}"
            value="${value#\"}"; value="${value%\"}"
            value="${value#\'}"; value="${value%\'}"
            [[ "$value" == '/var/lib/plexmediaserver/Library/Application Support' ]] || return 1
        done <<< "$values"
    done
}
safe_plex_data_reset() {
    local data="$BASE$PLEX_DATA_PATH" path fstype mounted escaped environment
    [[ "$PLEX_DATA_PATH" == '/var/lib/plexmediaserver/Library/Application Support/Plex Media Server' ]] || return 1
    for path in /var /var/lib /var/lib/plexmediaserver /var/lib/plexmediaserver/Library '/var/lib/plexmediaserver/Library/Application Support' "$PLEX_DATA_PATH"; do
        [[ ! -L "$BASE$path" && ( ! -e "$BASE$path" || -d "$BASE$path" ) ]] ||
            { fail "Unexpected or symlinked Plex data path; refusing to delete it."; return 1; }
    done
    # Check the running unit before removal. Afterwards, the path itself
    # is revalidated, but a removed service no longer has environment metadata.
    if package_installed && ! plex_support_path_is_default; then
        fail "Cannot verify the standard Plex application-support path; review service environment and environment files before deleting local data."; return 1
    fi
    [[ -d "$data" ]] || return 0
    fstype=$(findmnt -n -T "$data" -o FSTYPE) || { fail "Could not verify the Plex data filesystem."; return 1; }
    case "$fstype" in ext2|ext3|ext4|xfs|btrfs|zfs|f2fs|overlay) ;;
        *) fail "Plex data is not on a recognized local filesystem ($fstype); no data deleted."; return 1;;
    esac
    # Reject mounts above, at or below the data path, including same-device binds.
    escaped="${data//\\/\\134}"; escaped="${escaped// /\\040}"
    escaped="${escaped//$'\t'/\\011}"; escaped="${escaped//$'\n'/\\012}"
    local mounts
    mounts=$(plex_mountinfo) || { fail "Could not inspect mount table; no data deleted."; return 1; }
    [[ -n "$mounts" ]] || return 1
    while IFS=' ' read -r _ _ _ _ mounted _; do
        [[ "$mounted" == /* ]] || return 1
        if [[ "$mounted" != / && "$escaped" == "$mounted/"* ]]; then
            fail "Mounted ancestor of Plex data; refusing deletion."; return 1
        fi
        if [[ "$mounted" == "$escaped" || "$mounted" == "$escaped/"* ]]; then
            fail "A filesystem is mounted at or inside Plex data; refusing to delete it."; return 1
        fi
    done <<< "$mounts"
}
erase_local_plex_data() {
    safe_plex_data_reset || return 1
    if systemctl is-active --quiet plexmediaserver.service; then
        fail "Plex is still running; no data deleted."; return 1
    fi
    local data="$BASE$PLEX_DATA_PATH"
    if [[ ! -d "$data" ]]; then status_line UNCHANGED ' No default local Plex data directory exists.'; return 0; fi
    RESET_DATA_STARTED=1
    rm -rf --one-file-system -- "$data" || { fail "Could not fully remove local Plex data; review the path."; return 1; }
    [[ ! -e "$data" && ! -L "$data" ]] || { fail "Local Plex data remains; review manually."; return 1; }
    status_line REMOVED ' Local Plex server settings, identity, library database and metadata.'
    status_line PRESERVED ' Remote NAS media.'
}

reset_managed_plex() {
    local unit enabled
    verify_managed_ownership
    package_installed && plex_payload_present || { fail "Plex is missing or incomplete; run Update / Repair first."; return 1; }
    bash "$BASE$MANAGER" validate-config || { fail "NAS settings are invalid; repair before resetting."; return 1; }
    safe_plex_data_reset || return 1
    backup_state
    TRANSACTION=1
    for unit in "${UNITS[@]}"; do
        if systemctl is-active --quiet "$unit"; then systemctl stop "$unit"; fi
    done
    erase_local_plex_data || return 1
    rm -f -- "$BASE/run/plex-nas/state"
    enabled=$(awk -F= '$1=="ENABLED"{v=$2} END{print v}' "$BASE$CONF")
    if [[ "${WAS_ACTIVE[plex-nas.timer]}" == yes ]]; then
        systemctl start plex-nas.timer
    fi
    if [[ "$enabled" == yes && ( "${WAS_ACTIVE[plexmediaserver.service]}" == yes || "${WAS_ACTIVE[plex-nas.timer]}" == yes ) ]]; then
        if bash "$BASE$MANAGER" check; then systemctl start plexmediaserver.service
        else echo "NAS is unavailable or unsafe; Plex remains stopped until recovery."; fi
    fi
    COMMITTED=1
    printf '\n%s\n%s\n' 'PLEX RESET COMPLETE' '=================================================='
    status_line PRESERVED ' Plex package, NAS configuration, media and firewall.'
    if systemctl is-active --quiet plexmediaserver.service; then
        status_line OK ' Plex restarted. Open its web interface to set it up again.'
    else
        status_line INFO ' Plex is stopped. Start it once NAS storage is configured and accessible.'
    fi
}

uninstall_managed() {
    local unit expected= actual plan path source_file key_file ref_rc=0 data_rc=0
    if [[ -z "$STAGE" ]]; then STAGE=$(mktemp -d "$BASE/tmp/plex-installer.XXXXXXXX") || return 1; fi
    if (( REMOVE_PLEX_DATA )); then safe_plex_data_reset || return 1; fi
    # No automatic removal of an unrelated or manually maintained mount.
    if awk '$1 !~ /^#/ && $2=="/mnt/Plex" { found=1 } END{exit !found}' "$BASE/etc/fstab"; then
        fail "A manual fstab entry exists for /mnt/Plex. Review before uninstall."; return 1
    fi
    if findmnt -n -M /mnt/Plex >/dev/null 2>&1; then
        expected=$(awk -F= '$1=="NAS_IP"{ip=substr($0,index($0,"=")+1)} $1=="NAS_SHARE"{share=substr($0,index($0,"=")+1)} END{if(ip!=""&&share!="")print "//"ip"/"share}' "$BASE$CONF")
        actual=$(findmnt -n -M /mnt/Plex -t cifs -o SOURCE) || { fail "Unknown mount at /mnt/Plex; not unmounting."; return 1; }
        [[ -n "$expected" && "$actual" == "$expected" ]] || { fail "Mount does not match the configured NAS; not unmounting."; return 1; }
    fi
    if package_installed; then
        plan=$(LC_ALL=C apt-get -s -o APT::Get::AutomaticRemove=false remove plexmediaserver) || return 1
        if ! awk '/^(Remv|Purg|Inst) / { if ($1!="Remv" || $2 !~ /^plexmediaserver(:[[:alnum:]-]+)?$/) bad=1; else found=1 } END{exit (bad||!found)}' <<< "$plan"; then
            fail "APT removal would affect additional packages or could not be verified; nothing removed."; return 1
        fi
    fi
    backup_state
    TRANSACTION=1
    for unit in "${UNITS[@]}"; do
        if systemctl is-active --quiet "$unit"; then systemctl stop "$unit"; fi
    done
    systemctl disable plex-nas.timer
    if package_installed; then systemctl disable plexmediaserver.service; fi
    if findmnt -n -M /mnt/Plex >/dev/null 2>&1; then
        [[ "$(findmnt -n -M /mnt/Plex -t cifs -o SOURCE)" == "$expected" && -n "$expected" ]] || { fail "NAS mount changed; not unmounting."; return 1; }
        timeout -k 5 30 umount /mnt/Plex || { fail "NAS mount is busy; stop using it and retry."; return 1; }
    fi
    # Package operations are not transactional. Keep the backup and managed
    # files intact if removal fails; do not restart Plex on an unmounted NAS.
    COMMITTED=1
    if package_installed; then
        if ! guarded_apt -y -o APT::Get::AutomaticRemove=false remove plexmediaserver || package_installed; then
            fail "Plex removal did not complete. Services remain stopped; managed files and backup retained. Retry after reviewing APT."; return 1
        fi
    fi
    if (( REMOVE_PLEX_DATA )); then
        # Only after package removal has completed and the previous mount was disconnected.
        erase_local_plex_data || data_rc=$?
        if (( data_rc != 0 )); then
            fail "Plex package removed, but local data reset was not completed. Managed settings retained; review and retry."; return "$data_rc"
        fi
    fi
    for path in /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf /etc/systemd/system/plex-nas.timer /etc/systemd/system/plex-nas.service "$MANAGER" "$CONF" /run/plex-nas/state; do
        rm -f -- "$BASE$path"
    done
    source_file="$BASE/etc/apt/sources.list.d/plex.list"
    key_file="$BASE/etc/apt/keyrings/plexmediaserver.v2.gpg"
    # Delete only our exact APT source and a key not referenced by another source.
    if [[ -f "$source_file" && ! -L "$source_file" && "$(cat "$source_file")" == 'deb [signed-by=/etc/apt/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main' ]]; then
        rm -f -- "$source_file"
        grep -rFq '/etc/apt/keyrings/plexmediaserver.v2.gpg' "$BASE/etc/apt/sources.list.d" "$BASE/etc/apt/sources.list" 2>/dev/null || ref_rc=$?
        if [[ "$ref_rc" == 1 && ! -L "$key_file" ]]; then
            rm -f -- "$key_file"
        fi
    fi
    systemctl daemon-reload
    # Normal uninstall preserves local library data; explicit reset only removes the verified default metadata directory.
    echo "Plex and the NAS manager were removed without purging. Managed configuration backup: $BACKUP"
    if (( REMOVE_PLEX_DATA )); then
        echo "Local Plex data reset complete. NAS media and shared dependencies retained."
    else
        echo "Plex library data and NAS media were not deliberately deleted; shared dependencies were retained."
    fi
}

report_file_change() {
    local label="$1" path="$2"
    if [[ ! -f "$BASE$path" ]]; then
        status_line REVIEW "   $label still missing"
    elif [[ ! -f "$BACKUP/files$path" ]]; then
        status_line RESTORED " $label"
    elif cmp -s "$BASE$path" "$BACKUP/files$path"; then
        status_line UNCHANGED " $label"
    else
        status_line UPDATED "  $label"
    fi
}
report_managed_changes() {
    local pkg enabled
    printf '\n%s\n%s\n' 'UPDATE / REPAIR CHANGE REPORT' '=================================================='
    case "$PLEX_PACKAGE_ACTION" in
        restored) status_line RESTORED ' Plex Media Server package';;
        reinstalled) status_line RESTORED ' Plex Media Server package files (reinstalled)';;
        *)
            if [[ -f "$STAGE/packages-before" && -f "$STAGE/packages-after" ]] &&
               [[ "$(awk -F '\t' '$1 ~ /^plexmediaserver(:|$)/{print $2;exit}' "$STAGE/packages-before")" != "$(awk -F '\t' '$1 ~ /^plexmediaserver(:|$)/{print $2;exit}' "$STAGE/packages-after")" ]]; then
                status_line UPDATED " Plex Media Server package ($PLEX_INSTALLED_VERSION)"
            else status_line UNCHANGED ' Plex Media Server package'; fi;;
    esac
    for pkg in "${REPAIRED_PACKAGES[@]}"; do status_line RESTORED " Dependency: $pkg"; done
    for pkg in "${REINSTALLED_PACKAGES[@]}"; do status_line RESTORED " Dependency files: $pkg (reinstalled)"; done
    if (( ${#REPAIRED_PACKAGES[@]} == 0 && ${#REINSTALLED_PACKAGES[@]} == 0 )); then status_line OK ' Required Debian dependencies; no missing or damaged package files'; fi
    report_file_change 'Plex update repository' /etc/apt/sources.list.d/plex.list
    report_file_change 'Plex signing key' /etc/apt/keyrings/plexmediaserver.v2.gpg
    report_file_change 'NAS management command' "$MANAGER"
    report_file_change 'NAS recovery service' /etc/systemd/system/plex-nas.service
    report_file_change 'NAS recovery timer' /etc/systemd/system/plex-nas.timer
    report_file_change 'Plex startup protection' /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf
    if cmp -s "$BASE$CONF" "$BACKUP/files$CONF"; then status_line PRESERVED ' NAS settings (unchanged)'
    else status_line REVIEW ' NAS settings differ from the saved backup' >&2; return 1; fi
    if (( REPAIR_MOUNT_CREATED )); then status_line RESTORED ' NAS mount directory'; else status_line PRESERVED ' NAS mount directory'; fi
    enabled=$(awk -F= '$1=="ENABLED"{v=$2} END{print v}' "$BASE$CONF")
    if [[ "$enabled" == yes ]] && systemctl is-active --quiet plex-nas.timer; then
        if [[ "${WAS_ACTIVE[plex-nas.timer]}" == yes ]]; then status_line UNCHANGED ' Automatic recovery active'
        else status_line RESTORED ' Automatic recovery active'; fi
    elif [[ "$enabled" == no ]]; then status_line PRESERVED ' NAS recovery disabled by settings'
    else status_line REVIEW ' NAS recovery not active'; fi
    status_line PRESERVED ' Plex library data and media'
    echo "  Managed file backup: $BACKUP"
    report_package_changes
}

main() {
    while (( $# )); do
        case "$1" in
            --install|--upgrade|--repair|--health|--reconfigure|--uninstall|--reset) [[ "$MODE" == auto ]] || { fail "Choose one installation mode."; return 1; }; MODE=${1#--};;
            --no-configure) CONFIGURE=0;;
            -h|--help) usage; return 0;;
            *) usage; return 2;;
        esac
        shift
    done
    [[ $EUID == 0 ]] || { fail "Run: sudo bash install.sh [--install|--upgrade|--reconfigure|--uninstall|--reset]"; return 1; }
    BASE=
    # Never source external configuration; distribution check only.
    grep -qx 'ID=debian' /etc/os-release || { fail "Only Debian is supported."; return 1; }
    exec 9>/run/lock/plex-nas-admin.lock
    flock -n 9 || { fail "Another installer or recovery operation is active. Retry shortly."; return 1; }
    if [[ "$MODE" == auto ]]; then
        if [[ -f "$CONF" && -f "$MANAGER" ]]; then MODE=upgrade
        elif [[ -f "$CONF" && ! -L "$CONF" && ! -e "$MANAGER" && ! -L "$MANAGER" ]]; then
            echo "Manager missing. Checking saved configuration for safe repair."
            MODE=repair
        elif [[ ! -e "$CONF" && ! -e "$MANAGER" ]]; then
            if package_installed; then fail "Plex exists without the managed installer. Review it, then explicitly use --install to configure storage."; return 1; fi
            MODE=install
        else fail "Incomplete existing managed installation. Review before proceeding."; return 1
        fi
    fi
    if [[ "$MODE" == health || "$MODE" == repair ]]; then
        : # health_check explains missing/unsafe config without overwriting it.
    elif [[ "$MODE" == upgrade || "$MODE" == reconfigure || "$MODE" == uninstall || "$MODE" == reset ]]; then
        [[ -f "$CONF" && -f "$MANAGER" ]] || { fail "No existing managed installation; use --install."; return 1; }
    else
        [[ ! -e "$CONF" && ! -e "$MANAGER" ]] || { fail "Managed installation already exists; use --upgrade."; return 1; }
    fi
    if [[ "$MODE" == health ]]; then
        trap finish EXIT
        stage_payload
        health_check
        return $?
    fi
    check_prerequisites
    if [[ "$MODE" == reconfigure ]]; then
        verify_managed_ownership
        package_installed || { fail "Plex package is missing."; return 1; }
        flock -u 9
        exec 9>&-
        if (( CONFIGURE )); then "$MANAGER" configure; fi
        return 0
    fi
    mkdir -p /root/plex-nas-backups
    chmod 700 /root/plex-nas-backups
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ "$MODE" == reset ]]; then
        [[ -t 0 && -t 1 ]] || { fail "Reset requires an interactive terminal."; return 1; }
        if ! confirm_plex_data_reset reset </dev/tty; then
            echo "Plex reset cancelled; nothing changed."
            return 3
        fi
        reset_managed_plex
        return 0
    fi
    if [[ "$MODE" == uninstall ]]; then
        verify_managed_ownership
        [[ -t 0 && -t 1 ]] || { fail "Uninstall requires an interactive terminal."; return 1; }
        echo "Uninstall stops Plex and removes the package and NAS manager (no purge). Back up your library before continuing. NAS media is not deleted."
        confirm_uninstall </dev/tty || return $?
        if confirm_plex_data_reset </dev/tty; then REMOVE_PLEX_DATA=1
        else echo "Local Plex data will be kept."; fi
        uninstall_managed
        return 0
    fi
    stage_payload
    if [[ "$MODE" == upgrade ]]; then
        # Recheck under the management lease even after a menu health check.
        # Do not trust a prior check or the command-line route to overwrite files.
        local upgrade_health=0
        health_check > "$STAGE/upgrade-health" || upgrade_health=$?
        if (( upgrade_health != 0 )); then cat "$STAGE/upgrade-health"; return "$upgrade_health"; fi
        verify_managed_ownership
        validate_existing
    fi
    if [[ "$MODE" == repair ]]; then
        local health_rc=0
        health_check || health_rc=$?
        (( health_rc == 0 || health_rc == 4 )) || return "$health_rc"
    fi
    backup_state
    TRANSACTION=1
    apply_managed
    if [[ "$MODE" == upgrade || "$MODE" == repair ]]; then report_managed_changes
    elif [[ "$MODE" == install ]]; then report_package_changes; fi
    COMMITTED=1
    flock -u 9
    exec 9>&-
    echo "PlexInstaller v$VERSION ($MODE) complete. Backup: $BACKUP"
    if [[ "$MODE" == install ]]; then
        if (( CONFIGURE )) && [[ -t 0 && -t 1 ]]; then
            if ! "$MANAGER" configure; then echo "Storage setup incomplete. Rerun sudo plex-nas configure."; return 1; fi
        else
            echo "Storage remains disabled. Run sudo plex-nas configure when ready."
        fi
    fi
    echo "Status: sudo plex-nas status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
