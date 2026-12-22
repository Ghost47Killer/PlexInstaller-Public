#!/usr/bin/env bash
# Execute staged installer operations with a disposable filesystem and fake systemd/APT.
# No real package, service, mount or NAS operations are permitted in this test.
set -euo pipefail
cd "$(dirname "$0")/.."
script=$PWD/install.sh
if [[ "${1:-}" != worker ]]; then
    root=$(mktemp -d)
    trap 'rm -rf "$root"' EXIT
    bash "$script" --help | grep -q -- --upgrade
    bash -n "$script"
    for scenario in fresh upgrade rollback fresh-rollback; do
        fixture="$root/$scenario"
        mkdir -p "$fixture"
        rc=0
        bash "$0" worker "$fixture" "$scenario" || rc=$?
        case "$scenario" in
            fresh)
                test "$rc" = 0
                test -f "$fixture/usr/local/sbin/plex-nas"
                grep -qx 'ENABLED=no' "$fixture/etc/plex-nas.conf"
                test -f "$fixture/apt-called"
                test -f "$fixture/etc/systemd/system/plex-nas.timer"
                ;;
            upgrade)
                test "$rc" = 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                grep -qx 'VERSION=1.5' "$fixture/usr/local/sbin/plex-nas"
                test ! -e "$fixture/apt-called"
                grep -qx 'active=1' "$fixture/state/plexmediaserver.service"
                grep -qx 'active=1' "$fixture/state/plex-nas.timer"
                ;;
            rollback)
                test "$rc" != 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                grep -qx 'old manager' "$fixture/usr/local/sbin/plex-nas"
                grep -qx 'old service' "$fixture/etc/systemd/system/plex-nas.service"
                grep -qx 'active=1' "$fixture/state/plexmediaserver.service"
                grep -qx 'active=1' "$fixture/state/plex-nas.timer"
                grep -qx 'enabled=enabled' "$fixture/state/plex-nas.timer"
                test ! -e "$fixture/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf"
                ;;
            fresh-rollback)
                test "$rc" != 0
                test ! -e "$fixture/usr/local/sbin/plex-nas"
                test ! -e "$fixture/etc/plex-nas.conf"
                test ! -e "$fixture/etc/systemd/system/plex-nas.timer"
                test ! -e "$fixture/mnt/Plex"
                ;;
        esac
        echo "PASS: $scenario"
    done
    exit 0
fi
source "$script"
BASE=$2; scenario=$3
mkdir -p "$BASE/"{root/plex-nas-backups,tmp,etc/systemd/system,usr/local/sbin,state,mnt}
state_file() { printf '%s/state/%s' "$BASE" "$1"; }
write_state() { printf 'active=%s\nenabled=%s\n' "$2" "$3" > "$(state_file "$1")"; }
for unit in "${UNITS[@]}"; do write_state "$unit" 0 disabled; done
case "$scenario" in
    upgrade|rollback)
        MODE=upgrade
        printf 'ENABLED=yes\nNAS_IP=fixture.invalid\nNAS_USER=fixture\nNAS_PASSWORD=fixture-secret\nNAS_SHARE=media\n' > "$BASE$CONF"
        cp "$BASE$CONF" "$BASE/original-config"
        printf 'old manager\n' > "$BASE$MANAGER"
        printf 'old service\n' > "$BASE/etc/systemd/system/plex-nas.service"
        printf 'old timer\n' > "$BASE/etc/systemd/system/plex-nas.timer"
        write_state plex-nas.timer 1 enabled
        write_state plexmediaserver.service 1 disabled
        ;;
    *) MODE=install;;
esac
# All externally consequential commands are mocked; files are rooted at BASE.
systemctl() {
    local op=$1 unit arg active enabled file
    shift
    case "$op" in daemon-reload) return 0;; esac
    unit="${*: -1}"; file=$(state_file "$unit")
    [[ -f "$file" ]] || { [[ "$op" == is-enabled ]] && echo not-found; return 1; }
    active=$(sed -n 's/^active=//p' "$file")
    enabled=$(sed -n 's/^enabled=//p' "$file")
    case "$op" in
        is-active)
            if [[ "$active" == 1 ]]; then [[ "$1" == --quiet ]] || echo active; return 0
            else [[ "$1" == --quiet ]] || echo inactive; return 1; fi;;
        is-enabled) echo "$enabled"; [[ "$enabled" == enabled ]];;
        stop) write_state "$unit" 0 "$enabled";;
        start) write_state "$unit" 1 "$enabled";;
        disable) write_state "$unit" "$active" disabled;;
        enable) write_state "$unit" "$active" enabled;;
        *) echo "Unexpected mock systemctl command: $op" >&2; return 1;;
    esac
}
install_dependencies() { touch "$BASE/apt-called"; }
chown() { [[ "${*: -1}" == "$BASE"/* ]]; }
findmnt() { return 1; }
systemd-analyze() { case "$scenario" in *rollback) return 23;; *) return 0;; esac; }
bash() {
    # Parse actual manager syntax, but never execute the as-root manager.
    if [[ "$1" == -n ]]; then command bash "$@"
    elif [[ "$1" == "$BASE"* && ( "$2" == validate-config || "$2" == check ) ]]; then return 0
    else echo "Unexpected mock bash call" >&2; return 42; fi
}
trap finish EXIT
stage_payload
backup_state
TRANSACTION=1
apply_managed
COMMITTED=1
