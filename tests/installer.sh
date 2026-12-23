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
    # Exercise the exact confirmation routine used by the interactive entry point.
    (
        source "$script"
        for answer in UNINSTALL uninstall UnInStAlL $'  UNINSTALL\r' $'\tuninstall\t' $'\e[200~uninstall\e[201~\r'; do
            confirm_uninstall <<< "$answer"
        done
        for answer in '' Y 'uninstall now' 'no uninstall' 'uninstall; echo wrong'; do
            rc=0
            confirm_uninstall <<< "$answer" > "$root/cancel" || rc=$?
            test "$rc" = 3
            grep -Fq 'Uninstall cancelled; nothing removed.' "$root/cancel"
        done
        rc=0
        confirm_uninstall </dev/null || rc=$?
        test "$rc" = 3
    )
    echo "PASS: exact uninstall confirmation accepts case, whitespace and pasted CR; ambiguous input and EOF cancel"
    # A true controlling PTY, with stdin deliberately disconnected in the
    # child, reproduces the sudo/SSH input boundary without touching the host.
    for answer in UNINSTALL uninstall $'mistyped\nuninstall' $'\nuninstall'; do
        result=$(printf '%s\n' "$answer" | script -qec "bash -c 'source \"$script\"; confirm_uninstall </dev/tty && echo CONFIRMATION_ACCEPTED' </dev/null" /dev/null)
        grep -q CONFIRMATION_ACCEPTED <<< "$result"
    done
    result=$(printf 'cancel\n' | script -qec "bash -c 'source \"$script\"; confirm_uninstall </dev/tty || exit \$?' </dev/null" /dev/null) && exit 1 || test "$?" = 3
    grep -q 'Uninstall cancelled' <<< "$result"
    echo "PASS: interactive terminal confirmation via /dev/tty with redirected stdin, invalid or blank input retries and explicit cancel exits"
    # Wait for the real Readline prompt before sending editing keys. This
    # catches terminal erase mismatches that pre-fed stdin cannot reproduce.
    python3 - "$script" <<'PY'
import errno, os, pty, select, sys, time
script = sys.argv[1]
for keys in (b"uninstalX\x08l\n", b"uninstalX\x7fl\n", b"uninstalX\x1b[D\x1b[3~l\n"):
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["TERM"] = "xterm"
        os.execlp("bash", "bash", "-c", 'source "$1"; confirm_uninstall </dev/tty && echo CONFIRMATION_ACCEPTED', "fixture", script)
    out = b""
    sent = False
    end = time.monotonic() + 5
    try:
        while time.monotonic() < end:
            if not select.select([fd], [], [], 0.15)[0]:
                continue
            try:
                data = os.read(fd, 4096)
            except OSError as exc:
                if exc.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            out += data
            if not sent and b"Type UNINSTALL" in out:
                os.write(fd, keys)
                sent = True
    finally:
        os.close(fd)
        try:
            os.kill(pid, 15)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)
    assert sent and b"CONFIRMATION_ACCEPTED" in out, repr(out)
print("PASS: real terminal Backspace, DEL and cursor Delete corrections accepted")
PY

    (
        source "$script"
        confirm_plex_data_reset <<< Y
        confirm_plex_data_reset reset <<< yes
        confirm_plex_data_reset reset <<< $'wrong\ny'
        if confirm_plex_data_reset <<< ""; then exit 1; fi
        if confirm_plex_data_reset <<< N; then exit 1; fi
        if confirm_plex_data_reset </dev/null; then exit 1; fi
    )
    echo "PASS: single explicit Yes confirms local Plex reset; default and EOF keep data"

    for scenario in fresh upgrade upgrade-removals upgrade-removals-unattended upgrade-protect-plex upgrade-foreign-origin upgrade-race-protected upgrade-race-archive upgrade-apt-failure upgrade-refresh-failure rollback fresh-rollback package-failure reset reset-cancel reset-symlink reset-custom-env uninstall uninstall-reset uninstall-reset-symlink uninstall-reset-mounted uninstall-reset-ancestor uninstall-reset-network uninstall-busy uninstall-foreign uninstall-dependency uninstall-apt-failure health-good repair-missing repair-payload repair-enabled repair-rollback repair-unknown repair-no-config; do
        fixture="$root/$scenario"
        mkdir -p "$fixture"
        rc=0
        if [[ "$scenario" == upgrade-removals ]]; then
            script -qec "bash '$0' worker '$fixture' '$scenario'" /dev/null || rc=$?
        else bash "$0" worker "$fixture" "$scenario" || rc=$?; fi
        case "$scenario" in
            fresh)
                test "$rc" = 0
                test -f "$fixture/usr/local/sbin/plex-nas"
                grep -qx 'ENABLED=no' "$fixture/etc/plex-nas.conf"
                test -f "$fixture/apt-called"
                test -f "$fixture/apt-upgraded"
                test -f "$fixture/upgrade-before-plex"
                test -f "$fixture/etc/systemd/system/plex-nas.timer"
                test -f "$fixture/package-guard-checked"
                test ! -e "$fixture/run/systemd/system/plexmediaserver.service.d/00-plexinstaller-install-guard.conf"
                test ! -e "$fixture/etc/systemd/system/plexmediaserver.service"
                grep -qx 'active=0' "$fixture/state/plexmediaserver.service"
                ;;
            upgrade|upgrade-removals|upgrade-removals-unattended)
                test "$rc" = 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                grep -qx 'VERSION=1.6' "$fixture/usr/local/sbin/plex-nas"
                test -e "$fixture/apt-called"
                test -e "$fixture/apt-upgraded"
                grep -Fq '[UPDATED] plexmediaserver (1.0 -> 2.0)' "$fixture/change-report"
                if [[ "$scenario" == upgrade-removals* ]]; then grep -Fq '[REMOVED] obsolete-package (1.0)' "$fixture/change-report"; fi
                grep -qx 'active=1' "$fixture/state/plexmediaserver.service"
                grep -qx 'active=1' "$fixture/state/plex-nas.timer"
                ;;
            rollback|upgrade-protect-plex|upgrade-foreign-origin|upgrade-race-protected|upgrade-race-archive|upgrade-apt-failure|upgrade-refresh-failure)
                test "$rc" != 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                grep -qx 'old manager' "$fixture/usr/local/sbin/plex-nas"
                grep -qx 'old service' "$fixture/etc/systemd/system/plex-nas.service"
                grep -qx 'active=1' "$fixture/state/plexmediaserver.service"
                grep -qx 'active=1' "$fixture/state/plex-nas.timer"
                grep -qx 'enabled=enabled' "$fixture/state/plex-nas.timer"
                test ! -e "$fixture/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf"
                ;;
            health-good)
                test "$rc" = 0
                test ! -e "$fixture/apt-called"
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                ;;
            repair-missing|repair-payload)
                test "$rc" = 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                test -x "$fixture/usr/local/sbin/plex-nas"
                test -f "$fixture/etc/systemd/system/plex-nas.service"
                test -f "$fixture/etc/systemd/system/plex-nas.timer"
                test -f "$fixture/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf"
                test -x "$fixture/usr/lib/plexmediaserver/Plex Media Server"
                test -f "$fixture/package-installed"
                test -f "$fixture/package-guard-checked"
                test ! -e "$fixture/run/systemd/system/plexmediaserver.service.d/00-plexinstaller-install-guard.conf"
                test ! -e "$fixture/dependency-missing"
                test -f "$fixture/var/lib/plexmediaserver/library"
                grep -qx 'active=0' "$fixture/state/plexmediaserver.service"
                grep -qx 'active=0' "$fixture/state/plex-nas.timer"
                ;;
            repair-enabled)
                test "$rc" = 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                test -f "$fixture/package-installed"
                grep -qx 'active=1' "$fixture/state/plex-nas.timer"
                grep -qx 'enabled=enabled' "$fixture/state/plex-nas.timer"
                grep -qx 'active=0' "$fixture/state/plexmediaserver.service"
                ;;
            repair-rollback)
                test "$rc" != 0
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                test ! -e "$fixture/usr/local/sbin/plex-nas"
                test ! -e "$fixture/etc/systemd/system/plex-nas.timer"
                test ! -e "$fixture/mnt/Plex"
                test -f "$fixture/var/lib/plexmediaserver/library"
                ;;
            repair-unknown|repair-no-config)
                test "$rc" = 5
                test ! -e "$fixture/apt-called"
                test -f "$fixture/var/lib/plexmediaserver/library"
                ;;
            reset|reset-cancel|reset-symlink|reset-custom-env)
                if [[ "$scenario" == reset-symlink || "$scenario" == reset-custom-env ]]; then test "$rc" != 0; else test "$rc" = 0; fi
                test -f "$fixture/package-installed"
                test -f "$fixture/usr/local/sbin/plex-nas"
                cmp "$fixture/original-config" "$fixture/etc/plex-nas.conf"
                test -f "$fixture/mounted"
                test -f "$fixture/media-sentinel"
                test -f "$fixture/firewall-sentinel"
                test ! -e "$fixture/apt-called"
                grep -qx 'active=1' "$fixture/state/plexmediaserver.service"
                grep -qx 'active=1' "$fixture/state/plex-nas.timer"
                if [[ "$scenario" == reset ]]; then test ! -e "$fixture/var/lib/plexmediaserver/Library/Application Support/Plex Media Server"
                else test -f "$fixture/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Preferences.xml"; fi
                ;;
            uninstall|uninstall-reset)
                test "$rc" = 0
                test ! -e "$fixture/package-installed"
                test ! -e "$fixture/etc/plex-nas.conf"
                test ! -e "$fixture/usr/local/sbin/plex-nas"
                test ! -e "$fixture/etc/systemd/system/plex-nas.timer"
                test ! -e "$fixture/mounted"
                test -f "$fixture/var/lib/plexmediaserver/library"
                test -f "$fixture/media-sentinel"
                if [[ "$scenario" == uninstall-reset ]]; then
                    test ! -e "$fixture/var/lib/plexmediaserver/Library/Application Support/Plex Media Server"
                else test -f "$fixture/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Preferences.xml"; fi
                test -f "$fixture/apt-removed"
                test -n "$(find "$fixture/root/plex-nas-backups" -name plex-nas.conf -print -quit)"
                ;;
            uninstall-busy|uninstall-foreign|uninstall-dependency|uninstall-reset-symlink|uninstall-reset-mounted|uninstall-reset-ancestor|uninstall-reset-network)
                test "$rc" != 0
                test -e "$fixture/package-installed"
                test -f "$fixture/etc/plex-nas.conf"
                test -f "$fixture/usr/local/sbin/plex-nas"
                test -f "$fixture/mounted"
                test ! -e "$fixture/apt-removed"
                test -f "$fixture/var/lib/plexmediaserver/library"
                if [[ "$scenario" == uninstall-reset-* ]]; then
                    test -f "$fixture/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Preferences.xml"
                fi
                grep -qx 'active=1' "$fixture/state/plexmediaserver.service"
                ;;
            uninstall-apt-failure)
                test "$rc" != 0
                test -e "$fixture/package-installed"
                test -f "$fixture/etc/plex-nas.conf"
                test -f "$fixture/usr/local/sbin/plex-nas"
                test -f "$fixture/var/lib/plexmediaserver/library"
                grep -qx 'active=0' "$fixture/state/plexmediaserver.service"
                ;;
            fresh-rollback|package-failure)
                test "$rc" != 0
                test ! -e "$fixture/usr/local/sbin/plex-nas"
                test ! -e "$fixture/etc/plex-nas.conf"
                test ! -e "$fixture/etc/systemd/system/plex-nas.timer"
                test ! -e "$fixture/mnt/Plex"
                test -f "$fixture/package-guard-checked"
                test ! -e "$fixture/run/systemd/system/plexmediaserver.service.d/00-plexinstaller-install-guard.conf"
                test ! -e "$fixture/etc/systemd/system/plexmediaserver.service"
                test ! -e "$fixture/etc/apt/sources.list.d/plex.list"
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
    upgrade*|rollback)
        MODE=upgrade
        printf 'ENABLED=yes\nNAS_IP=fixture.invalid\nNAS_USER=fixture\nNAS_PASSWORD=fixture-secret\nNAS_SHARE=media\n' > "$BASE$CONF"
        cp "$BASE$CONF" "$BASE/original-config"
        printf 'old manager\n' > "$BASE$MANAGER"
        printf 'old service\n' > "$BASE/etc/systemd/system/plex-nas.service"
        printf 'old timer\n' > "$BASE/etc/systemd/system/plex-nas.timer"
        mkdir -p "$BASE/etc/apt/sources.list.d" "$BASE/etc/apt/keyrings" "$BASE/usr/lib/plexmediaserver" "$BASE/usr/lib/systemd/system"
        printf '%s\n' 'deb [signed-by=/etc/apt/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main' > "$BASE/etc/apt/sources.list.d/plex.list"
        touch "$BASE/etc/apt/keyrings/plexmediaserver.v2.gpg" "$BASE/package-installed" "$BASE/usr/lib/systemd/system/plexmediaserver.service" "$BASE/usr/lib/plexmediaserver/Plex Media Server"
        chmod 755 "$BASE/usr/lib/plexmediaserver/Plex Media Server"
        write_state plex-nas.timer 1 enabled
        write_state plexmediaserver.service 1 disabled
        ;;
    uninstall*) MODE=uninstall;;
    reset*) MODE=reset;;
    repair*) MODE=repair;;
    health-good) MODE=health;;
    *) MODE=install;;
esac
# All externally consequential commands are mocked; files are rooted at BASE.
systemctl() {
    local op=$1 unit arg active enabled file
    shift
    case "$op" in
        daemon-reload) return 0;;
        show)
            case "$*" in
                *--property=DropInPaths*) echo /etc/systemd/system/plexmediaserver.service.d/plex-nas.conf;;
                *--property=ExecStartPre*) echo '{ path=/usr/local/sbin/plex-nas ; argv[]=/usr/local/sbin/plex-nas check ; ignore_errors=no ; }';;
                *--property=EnvironmentFiles*) printf '/etc/default/plexmediaserver (ignore_errors=yes)\n';;
                *--property=Environment*) printf '"PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=/var/lib/plexmediaserver/Library/Application Support"\n';;
                *) return 1;;
            esac
            return 0;;
    esac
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
package_installed() { [[ -f "$BASE/package-installed" ]]; }
dependency_present() { [[ "$1" != cifs-utils || ! -e "$BASE/dependency-missing" ]]; }
dependency_healthy() { dependency_present "$1"; }
dpkg-query() {
    local version=1.0
    [[ ! -f "$BASE/apt-upgraded" ]] || version=2.0
    if [[ "$*" == *'${binary:Package}'* ]]; then
        if [[ -f "$BASE/package-installed" ]]; then printf '%s\t%s\tinstalled\n' plexmediaserver "$version"; fi
        printf '%s\t%s\tinstalled\n' curl "$version"
        if [[ "$scenario" == upgrade-removals* && ! -f "$BASE/apt-upgraded" ]]; then printf 'obsolete-package\t1.0\tinstalled\n'; fi
    elif [[ "${*: -1}" == plexmediaserver ]]; then printf '%s' "$version"
    else return 1; fi
}
printf 'official fixture archive\n' > "$BASE/plex-archive"
apt-cache() {
    case "$1" in
        policy)
            local origin=https://repo.plex.tv/deb/
            [[ "$scenario" != upgrade-foreign-origin ]] || origin=https://other.invalid/deb/
            printf 'plexmediaserver:\n  Installed: 1.0\n  Candidate: 2.0\n  Version table:\n     2.0 500\n        500 %s public/main amd64 Packages\n *** 1.0 100\n        100 /var/lib/dpkg/status\n' "$origin"
            ;;
        show) printf 'Package: plexmediaserver\nVersion: 2.0\nSHA256: %s\n' "$(sha256sum "$BASE/plex-archive" | cut -d' ' -f1)";;
        *) return 1;;
    esac
}
apt-get() {
    touch "$BASE/apt-called"
    local hook= archive="$BASE/plex-archive" actions=
    if [[ "$1" == -o && "$2" == DPkg::Pre-Install-Pkgs::* ]]; then
        hook="${2#*=}"
        [[ "$3" == -o && "$4" == "DPkg::Tools::Options::$hook::Version=2" ]] || return 105
        shift 4
        actions='unrelated-package 1.0 < 2.0 **CONFIGURE**'
        if [[ "$MODE" == uninstall ]]; then
            actions='plexmediaserver 1.0 > - **REMOVE**'
        elif [[ "${*: -1}" == dist-upgrade && "$MODE" != install ]]; then
            actions="$actions"$'\n'"plexmediaserver 1.0 < 2.0 $archive"
            if [[ "$scenario" == upgrade-removals* ]]; then actions="$actions"$'\n''obsolete-package 1.0 > - **REMOVE**'; fi
            if [[ "$scenario" == upgrade-race-protected ]]; then actions="$actions"$'\n''plexmediaserver 1.0 > - **REMOVE**'; fi
            if [[ "$scenario" == upgrade-race-archive ]]; then
                printf 'unapproved archive\n' > "$BASE/wrong-archive"
                actions="plexmediaserver 1.0 < 2.0 $BASE/wrong-archive"
            fi
        elif [[ "${*: -1}" == plexmediaserver=* ]]; then
            actions="plexmediaserver - < 2.0 $archive"
        fi
        printf 'VERSION 2\nAPT::Test=fixture\n\n%s\n' "$actions" | command bash "$hook" || return 106
    fi
    if [[ "$*" == 'update --error-on=any' && "$scenario" == upgrade-refresh-failure ]]; then
        return 100
    elif [[ "$*" == '-s dist-upgrade' ]]; then
        printf 'Inst plexmediaserver [1.0] (2.0)\n'
        case "$scenario" in
            upgrade-removals|upgrade-removals-unattended) printf 'Remv obsolete-package [1.0]\n';;
            upgrade-protect-plex) printf 'Remv plexmediaserver [1.0]\n';;
        esac
    elif [[ "${*: -1}" == dist-upgrade ]]; then
        if [[ "$MODE" == install ]]; then
            [[ ! -e "$BASE/package-installed" ]] || return 102
            touch "$BASE/upgrade-before-plex"
        else [[ -f "$BASE$INSTALL_GUARD" ]] || return 102; fi
        [[ "$*" == '-y -o Dpkg::Options::=--force-confold dist-upgrade' ]] || return 103
        [[ "$scenario" != upgrade-apt-failure ]] || return 100
        touch "$BASE/apt-upgraded"
    elif [[ "$*" == '-s -o APT::Get::AutomaticRemove=false remove plexmediaserver' ]]; then
        printf 'Remv plexmediaserver [1.0]\n'
        if [[ "$scenario" == uninstall-dependency ]]; then printf 'Remv unrelated-package [1.0]\n'; fi
        return 0
    elif [[ "$*" == '-y -o APT::Get::AutomaticRemove=false remove plexmediaserver' ]]; then
        if [[ "$scenario" == uninstall-apt-failure ]]; then return 100; fi
        touch "$BASE/apt-removed"
        rm -f "$BASE/package-installed"
    elif [[ "$*" == 'install -y cifs-utils' ]]; then
        rm -f "$BASE/dependency-missing"
    elif [[ "$*" == 'install -y plexmediaserver=2.0' || "$*" == 'install -y --reinstall plexmediaserver=2.0' ]]; then
        # Reproduce the real vendor pre-install validation: a complete override
        # or mask at /etc/systemd/system/plexmediaserver.service is rejected.
        [[ ! -e "$BASE/etc/systemd/system/plexmediaserver.service" && ! -L "$BASE/etc/systemd/system/plexmediaserver.service" ]] || return 100
        [[ -f "$BASE$INSTALL_GUARD" ]] || return 101
        condition=$(sed -n 's/^ConditionPathExists=//p' "$BASE$INSTALL_GUARD")
        [[ "$condition" == "$STAGE/allow-plex-start" && ! -e "$condition" ]] || return 102
        touch "$BASE/package-guard-checked"
        [[ "$scenario" != package-failure ]] || return 100
        if [[ "$MODE" == install ]]; then [[ -f "$BASE/upgrade-before-plex" ]] || return 104; fi
        touch "$BASE/package-installed"
        mkdir -p "$BASE/usr/lib/plexmediaserver" "$BASE/usr/lib/systemd/system"
        touch "$BASE/usr/lib/plexmediaserver/Plex Media Server" "$BASE/usr/lib/systemd/system/plexmediaserver.service"
        chmod 755 "$BASE/usr/lib/plexmediaserver/Plex Media Server"
        # Mimic the vendor asking systemd to enable/start the service, with the
        # unsatisfied condition preventing launch while the install is incomplete.
        write_state plexmediaserver.service 0 enabled
    fi
}
curl() { printf 'synthetic key fixture\n' > "${@: -1}"; }
gpg() {
    case "$*" in
        *--show-keys*) printf 'pub:::::::::\nfpr:::::::::6EFFEB478A6559D75C7C4FE706C521790B9CFFDE:\n';;
        *--dearmor*) printf 'synthetic key fixture\n' > "${@: -2:1}";;
        *) return 1;;
    esac
}
id() { [[ "$1" == plex ]]; }
chown() { [[ "${*: -1}" == "$BASE"/* ]]; }
findmnt() {
    if [[ "$*" == "-n -T $BASE$PLEX_DATA_PATH -o FSTYPE" ]]; then
        if [[ "$scenario" == uninstall-reset-network ]]; then echo cifs; else echo ext4; fi
        return 0
    fi
    [[ -f "$BASE/mounted" ]] || return 1
    if [[ "$*" == *'-o SOURCE'* ]]; then cat "$BASE/mounted"; fi
    return 0
}
timeout() {
    [[ "$*" == '-k 5 30 umount /mnt/Plex' ]] || return 1
    [[ "$scenario" != uninstall-busy ]] || return 1
    rm -f "$BASE/mounted"
}
find() {
    # Simulate root traversal of the intentionally mode-000 empty mount directory.
    if [[ "$1" == "$BASE/mnt/Plex" && "$(command stat -c %a "$1" 2>/dev/null)" == 0 ]]; then return 0; fi
    command find "$@"
}
stat() {
    if [[ "$*" == "-c %u $BASE"* ]]; then echo 0
    elif [[ "$*" == "-c %u:%a $BASE$CONF" ]]; then echo 0:600
    else command stat "$@"
    fi
}
systemd-analyze() { case "$scenario" in *rollback) return 23;; *) return 0;; esac; }
bash() {
    # Parse actual manager syntax, but never execute the as-root manager.
    if [[ "$1" == -n ]]; then command bash "$@"
    elif [[ "$1" == "$BASE"* && ( "$2" == validate-config || "$2" == check ) ]]; then return 0
    else echo "Unexpected mock bash call" >&2; return 42; fi
}
trap finish EXIT
stage_payload
if [[ "$scenario" == uninstall* || "$scenario" == reset* ]]; then
    mkdir -p "$BASE/etc/systemd/system/plexmediaserver.service.d" "$BASE/var/lib/plexmediaserver" "$BASE/etc/apt/sources.list.d" "$BASE/etc/apt/keyrings"
    install -m 600 "$STAGE/config" "$BASE$CONF"
    printf 'NAS_IP=fixture.invalid\nNAS_SHARE=media\n' >> "$BASE$CONF"
    if [[ "$scenario" == reset* ]]; then
        sed -i 's/^ENABLED=no/ENABLED=yes/' "$BASE$CONF"
        printf 'NAS_USER=fixture\n' >> "$BASE$CONF"
        cp "$BASE$CONF" "$BASE/original-config"
        if [[ "$scenario" == reset-custom-env ]]; then
            mkdir -p "$BASE/etc/default"
            printf 'PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=/custom/plex\n' > "$BASE/etc/default/plexmediaserver"
        fi
        mkdir -p "$BASE/usr/lib/plexmediaserver" "$BASE/usr/lib/systemd/system"
        touch "$BASE/usr/lib/plexmediaserver/Plex Media Server" "$BASE/usr/lib/systemd/system/plexmediaserver.service" "$BASE/firewall-sentinel"
        chmod 755 "$BASE/usr/lib/plexmediaserver/Plex Media Server"
    fi
    install -m 755 "$STAGE/manager" "$BASE$MANAGER"
    install -m 644 "$STAGE/service" "$BASE/etc/systemd/system/plex-nas.service"
    install -m 644 "$STAGE/timer" "$BASE/etc/systemd/system/plex-nas.timer"
    install -m 644 "$STAGE/dropin" "$BASE/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf"
    : > "$BASE/etc/fstab"
    : > "$BASE/etc/apt/sources.list"
    touch "$BASE/package-installed" "$BASE/var/lib/plexmediaserver/library" "$BASE/media-sentinel"
    mkdir -p "$BASE$PLEX_DATA_PATH"
    touch "$BASE$PLEX_DATA_PATH/Preferences.xml"
    if [[ "$scenario" == uninstall-reset* ]]; then REMOVE_PLEX_DATA=1; fi
    if [[ "$scenario" == uninstall-reset-symlink || "$scenario" == reset-symlink ]]; then
        mv "$BASE$PLEX_DATA_PATH" "$BASE/mock-nas"
        ln -s "$BASE/mock-nas" "$BASE$PLEX_DATA_PATH"
    fi
    plex_mountinfo() {
        if [[ "$scenario" == uninstall-reset-ancestor ]]; then
            printf '10 9 0:1 /other %s rw - ext4 /dev/test rw\n' "$BASE/var/lib"
        elif [[ "$scenario" == uninstall-reset-mounted ]]; then
            local escaped="${BASE}${PLEX_DATA_PATH}/nested"
            escaped="${escaped// /\\040}"
            printf '10 9 0:1 / %s rw - ext4 /dev/test rw\n' "$escaped"
        else printf '10 9 0:1 / / rw - ext4 /dev/test rw\n'; fi
    }
    printf '%s\n' '//fixture.invalid/media' > "$BASE/mounted"
    if [[ "$scenario" == uninstall-foreign ]]; then printf '%s\n' '//unrelated/share' > "$BASE/mounted"; fi
    write_state plex-nas.timer 1 enabled
    write_state plexmediaserver.service 1 disabled
    if [[ "$scenario" == reset* ]]; then
        if [[ "$scenario" == reset-cancel ]]; then
            if confirm_plex_data_reset reset <<< N; then exit 1; fi
        else
            confirm_plex_data_reset reset <<< Y
            reset_managed_plex
        fi
    else
        verify_managed_ownership
        confirm_uninstall <<< uninstall
        uninstall_managed
    fi
elif [[ "$scenario" == repair* || "$scenario" == health-good ]]; then
    mkdir -p "$BASE/etc/systemd/system/plexmediaserver.service.d" "$BASE/etc/apt/sources.list.d" "$BASE/etc/apt/keyrings" "$BASE/var/lib/plexmediaserver"
    install -m 600 "$STAGE/config" "$BASE$CONF"
    if [[ "$scenario" == repair-enabled ]]; then
        sed -i 's/^ENABLED=no/ENABLED=yes/;s/^NAS_IP=$/NAS_IP=fixture.invalid/;s/^NAS_SHARE=$/NAS_SHARE=media/;s/^NAS_USER=$/NAS_USER=fixture/' "$BASE$CONF"
    fi
    cp "$BASE$CONF" "$BASE/original-config"
    : > "$BASE/etc/fstab"
    touch "$BASE/var/lib/plexmediaserver/library"
    if [[ "$scenario" == health-good || "$scenario" == repair-payload ]]; then
        install -m 755 "$STAGE/manager" "$BASE$MANAGER"
        install -m 644 "$STAGE/service" "$BASE/etc/systemd/system/plex-nas.service"
        install -m 644 "$STAGE/timer" "$BASE/etc/systemd/system/plex-nas.timer"
        install -m 644 "$STAGE/dropin" "$BASE/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf"
        mkdir -p "$BASE/mnt/Plex" "$BASE/usr/lib/plexmediaserver" "$BASE/usr/lib/systemd/system"
        touch "$BASE/package-installed" "$BASE/usr/lib/systemd/system/plexmediaserver.service"
        printf '%s\n' 'deb [signed-by=/etc/apt/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main' > "$BASE/etc/apt/sources.list.d/plex.list"
        touch "$BASE/etc/apt/keyrings/plexmediaserver.v2.gpg"
        if [[ "$scenario" == health-good ]]; then
            touch "$BASE/usr/lib/plexmediaserver/Plex Media Server"
            chmod 755 "$BASE/usr/lib/plexmediaserver/Plex Media Server"
        fi
    else
        touch "$BASE/dependency-missing"
    fi
    if [[ "$scenario" == repair-unknown ]]; then printf 'unrelated program\n' > "$BASE$MANAGER"; fi
    if [[ "$scenario" == repair-no-config ]]; then rm -f "$BASE$CONF"; fi
    health_rc=0
    health_check || health_rc=$?
    if [[ "$scenario" == health-good ]]; then
        exit "$health_rc"
    fi
    (( health_rc == 0 || health_rc == 4 )) || exit "$health_rc"
    test "$health_rc" = 4
    backup_state
    TRANSACTION=1
    apply_managed
    report_managed_changes > "$BASE/change-report"
    grep -Fq "[PRESERVED] NAS settings (unchanged)" "$BASE/change-report"
    grep -Fq "[RESTORED]" "$BASE/change-report"
    COMMITTED=1
    if [[ "$scenario" == repair-enabled ]]; then
        health_check && exit 99 || [[ $? == 4 ]]
        exit 0
    fi
    health_check
else
    backup_state
    TRANSACTION=1
    apply_managed
    if [[ "$MODE" == upgrade ]]; then
        report_managed_changes > "$BASE/change-report"
        grep -Fq "[PRESERVED] NAS settings (unchanged)" "$BASE/change-report"
        grep -Fq "[UPDATED]  NAS management command" "$BASE/change-report"
    elif [[ "$MODE" == install ]]; then
        report_package_changes > "$BASE/change-report"
        grep -Fq "[CREATED] plexmediaserver" "$BASE/change-report"
        grep -Fq "[UPDATED] curl" "$BASE/change-report"
    fi
    COMMITTED=1
fi
