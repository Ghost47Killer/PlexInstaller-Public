#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install-online.sh
ip() { return 1; }
systemctl() { return 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$RESULT_FILE"' > "$work/fixture"
export RESULT_FILE="$work/result"
INSTALL_SHA256=$(sha256sum "$work/fixture" | cut -d ' ' -f 1)
INSTALL_URL=https://example.invalid/fake
fixture_path="$work/fixture"
curl() { cp "$fixture_path" "${@: -1}"; }
download_and_run --install --no-configure
test "$(cat "$RESULT_FILE")" = $'--install\n--no-configure'
rm "$RESULT_FILE"
printf '%s\n' 'echo tampered' >> "$work/fixture"
set +e
( download_and_run --install )
result=$?
set -e
test "$result" != 0
test ! -e "$RESULT_FILE"
echo "PASS: pinned download and checksum mismatch refusal"
# The bootstrap installs prerequisites before trying to download.
export ORDER_FILE="$work/order"
dpkg-query() { printf 'not-installed'; }
apt-get() { printf '%s\n' "$*" >> "$ORDER_FILE"; }
download_dependencies
test "$(sed -n '1p' "$ORDER_FILE")" = update
grep -Fxq 'install -y --no-install-recommends ca-certificates curl' "$ORDER_FILE"
# The optional firewall is selected and verified only after core installation.
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$RESULT_FILE"' > "$fixture_path"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$FIREWALL_RESULT"' > "$work/firewall-fixture"
firewall_fixture="$work/firewall-fixture"
export FIREWALL_RESULT="$work/firewall-result"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
FIREWALL_SHA256=$(sha256sum "$firewall_fixture" | cut -d ' ' -f1)
FIREWALL_URL=https://example.invalid/firewall
FIREWALL_CHOICE=yes
curl() { case "$*" in *example.invalid/firewall*) cp "$firewall_fixture" "${@: -1}";; *) cp "$fixture_path" "${@: -1}";; esac; }
download_and_run --install
test "$(cat "$FIREWALL_RESULT")" = setup
rm "$RESULT_FILE" "$FIREWALL_RESULT"
echo '# tampered' >> "$firewall_fixture"
set +e
( download_and_run --install )
result=$?
set -e
test "$result" != 0
test "$(cat "$RESULT_FILE")" = --install
test ! -e "$FIREWALL_RESULT"
echo "PASS: dependency-first bootstrap; tampered firewall rejected after successful core install"
online_interactive() { return 0; }
FIREWALL_CHOICE=ask
select_firewall <<< YeS
test "$WITH_FIREWALL" = 1
select_firewall <<< No
test "$WITH_FIREWALL" = 0
select_firewall <<< ""
test "$WITH_FIREWALL" = 1
select_firewall "Remove firewall? [Y/n] " yes <<< ""
test "$WITH_FIREWALL" = 1
select_firewall </dev/null
test "$WITH_FIREWALL" = 0
FIREWALL_CHOICE=yes
select_firewall
test "$WITH_FIREWALL" = 1
FIREWALL_CHOICE=no
select_firewall
test "$WITH_FIREWALL" = 0
FIREWALL_CHOICE=ask
online_interactive() { return 1; }
select_firewall
test "$WITH_FIREWALL" = 0
echo "PASS: firewall install choice, explicit flags and unattended default"
# Exercise the normal prompted path: selection happens after install returns.
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$RESULT_FILE"' > "$fixture_path"
printf '%s\n' '#!/bin/bash' 'test -s "$RESULT_FILE"' 'printf "%s\n" "$@" > "$FIREWALL_RESULT"' > "$firewall_fixture"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
FIREWALL_SHA256=$(sha256sum "$firewall_fixture" | cut -d ' ' -f1)
rm -f "$RESULT_FILE" "$FIREWALL_RESULT"
FIREWALL_CHOICE=ask
online_interactive() { test -s "$RESULT_FILE" || { echo 'Firewall selected before Plex install' >&2; return 1; }; }
download_and_run --install <<< y
test "$(cat "$RESULT_FILE")" = --install
test "$(cat "$FIREWALL_RESULT")" = setup
rm -f "$RESULT_FILE" "$FIREWALL_RESULT"
download_and_run --install <<< n
test -s "$RESULT_FILE"
test ! -e "$FIREWALL_RESULT"
# A failed core installer must not enter the firewall step, even with an explicit yes.
printf '%s\n' '#!/bin/bash' 'exit 42' > "$fixture_path"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
FIREWALL_CHOICE=yes
rm -f "$RESULT_FILE" "$FIREWALL_RESULT"
set +e
( download_and_run --install )
result=$?
set -e
test "$result" = 42
test ! -e "$FIREWALL_RESULT"
echo "PASS: firewall prompt at end; skip and failed install paths"


installation_health() { return 0; }
managed_installation() { return 0; }
partial_installation() { return 1; }
plex_package_present() { return 1; }
online_interactive() { return 0; }
select_mode auto <<< 1 > "$work/menu-preview"; test "$SELECTED_MODE" = --upgrade
grep -Fxq "MANAGE PLEXINSTALLER" "$work/menu-preview"
grep -Eq "^  1\) Update / Repair[[:space:]]+Update Debian, Plex and installer" "$work/menu-preview"
! grep -q "4) Repair" "$work/menu-preview"
grep -Eq "^  3\) Uninstall[[:space:]]+Remove Plex; optionally erase local data" "$work/menu-preview"
select_mode auto <<< 2; test "$SELECTED_MODE" = --reconfigure
select_mode auto <<< 3; test "$SELECTED_MODE" = --uninstall
select_mode auto <<< ReSeT; test "$SELECTED_MODE" = --reset
installation_health() { return 4; }
select_mode auto <<< 1; test "$SELECTED_MODE" = --repair
select_mode --upgrade; test "$SELECTED_MODE" = --repair
installation_health() { return 5; }
select_mode --repair; test "$SELECTED_MODE" = --repair
select_mode --upgrade; test "$SELECTED_MODE" = --repair
select_mode auto <<< 1; test "$SELECTED_MODE" = --repair
installation_health() { return 0; }
rc=0
select_mode auto <<< 0 || rc=$?
test "$rc" = 3
if select_mode --install; then exit 1; fi
managed_installation() { return 1; }
select_mode auto; test "$SELECTED_MODE" = --install
plex_package_present() { return 0; }
if select_mode auto; then exit 1; fi
echo "PASS: existing installation menu, cancellation, and unmanaged Plex refusal"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$RESULT_FILE"' > "$fixture_path"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$FIREWALL_RESULT"' > "$firewall_fixture"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
FIREWALL_SHA256=$(sha256sum "$firewall_fixture" | cut -d ' ' -f1)
firewall_present() { return 0; }
FIREWALL_CHOICE=ask
download_and_run --upgrade
test "$(cat "$RESULT_FILE")" = --upgrade
test "$(cat "$FIREWALL_RESULT")" = $'setup\n--no-configure'
show_nas_summary() { echo "NAS settings shown" > "$RESULT_FILE-summary"; }
rm -f "$FIREWALL_RESULT"
download_and_run --reset
test "$(cat "$RESULT_FILE")" = --reset
test ! -e "$FIREWALL_RESULT"
download_and_run --reconfigure <<< n
test "$(cat "$RESULT_FILE-summary")" = "NAS settings shown"
test "$(cat "$RESULT_FILE")" = $'--reconfigure\n--no-configure'
test "$(cat "$FIREWALL_RESULT")" = $'setup\n--reconfigure'
download_and_run --reconfigure <<< ""
test "$(cat "$RESULT_FILE")" = --reconfigure
test "$(cat "$FIREWALL_RESULT")" = $'setup\n--reconfigure'
rm -f "$FIREWALL_RESULT"
download_and_run --uninstall <<< ""
test "$(cat "$RESULT_FILE")" = --uninstall
test "$(cat "$FIREWALL_RESULT")" = uninstall
rm -f "$FIREWALL_RESULT"
download_and_run --uninstall <<< n
test ! -e "$FIREWALL_RESULT"
firewall_footprint() { return 0; }
firewall_health() { return 4; }
RECHECK_RESULT="$work/rechecked"
installation_health() { echo "Health rechecked" > "$RECHECK_RESULT"; return 0; }
download_and_run --repair
test "$(cat "$RESULT_FILE")" = --repair
test "$(cat "$FIREWALL_RESULT")" = repair
test -f "$work/rechecked"
rm -f "$FIREWALL_RESULT"
printf '%s\n' '#!/bin/bash' 'exit 3' > "$fixture_path"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
download_and_run --uninstall <<< y
test ! -e "$FIREWALL_RESULT"
echo "PASS: update preserves firewall, separate reconfigure choices, optional uninstall and cancelled uninstall"

# Exercise the real management session, with only machine effects mocked.
managed_installation() { return 0; }
online_interactive() { return 0; }
installation_health() { printf 'health\n' >> "$work/session-health"; return "${FIXTURE_HEALTH:-0}"; }
download_and_run() {
    printf '%s\n' "$1" >> "$work/session-operations"
    if [[ "$1" == --upgrade || "$1" == --repair ]]; then
        printf 'Post-operation health check\n'
        printf 'health\n' >> "$work/session-health"
    fi
    return "${FIXTURE_RESULT:-0}"
}
run_session_fixture() {
    : > "$work/session-operations"; : > "$work/session-health"
    manage_session "$1" <<< "$2" > "$work/session-menu"
}
run_session_fixture auto $'1\n2\n0'
test "$(cat "$work/session-operations")" = $'--upgrade\n--reconfigure'
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 3
test "$(grep -c '^health$' "$work/session-health")" = 3
FIXTURE_HEALTH=4 run_session_fixture auto $'1\n0'
test "$(cat "$work/session-operations")" = --repair
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 2
FIXTURE_HEALTH=5 FIXTURE_RESULT=5 run_session_fixture auto $'1\n0'
test "$(cat "$work/session-operations")" = --repair
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 2
grep -Fq 'Repair cannot safely resolve every review item' "$work/session-menu"
run_session_fixture --upgrade $'1\n0'
test "$(cat "$work/session-operations")" = --upgrade
! grep -q 'MANAGE PLEXINSTALLER' "$work/session-menu"
run_session_fixture auto $'4\n0'
test "$(cat "$work/session-operations")" = --reset
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 2
run_session_fixture auto $'3\n1'
test "$(cat "$work/session-operations")" = --uninstall
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 1
run_session_fixture auto $'1'
test "$(cat "$work/session-operations")" = --upgrade
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 2
: > "$work/session-operations"; : > "$work/session-health"
set +e
( FIXTURE_RESULT=42 manage_session auto <<< $'1\n2\n0' > "$work/session-menu" )
session_rc=$?
set -e
test "$session_rc" = 42
test "$(cat "$work/session-operations")" = --upgrade
test "$(grep -c '^MANAGE PLEXINSTALLER$' "$work/session-menu")" = 1
echo "PASS: Update / Repair returns to menu, reconfigure returns, explicit modes and uninstall are one-shot, EOF exits, failures stop"

# Completion uses current IPv4 addresses, ranks the SSH-server address first,
# avoids duplicates, and does not claim readiness when Plex is stopped.
(
    ip() {
        test "$*" = '-o -4 addr show up scope global'
        printf '%s\n' '2: ens18    inet 192.0.2.15/27 brd 192.0.2.31 scope global ens18' \
            '3: ens19    inet 198.51.100.12/28 scope global ens19' \
            '4: ens20    inet 192.0.2.15/27 scope global ens20'
    }
    systemctl() { test "$*" = 'is-active --quiet plexmediaserver.service'; }
    SSH_CONNECTION='198.51.100.25 50000 198.51.100.12 2222'
    show_install_complete > "$work/web-links"
    grep -Fq 'INSTALLATION COMPLETE' "$work/web-links"
    test "$(grep 'http://' "$work/web-links" | head -n 1)" = '  http://198.51.100.12:32400/web/'
    test "$(grep -c 'http://' "$work/web-links")" = 2
    systemctl() { return 1; }
    show_install_complete > "$work/web-links"
    grep -Fq 'When Plex is running, open:' "$work/web-links"
    ip() { return 1; }
    show_install_complete > "$work/web-links"
    grep -Fq 'No active IPv4 address detected.' "$work/web-links"
    ! grep -q 'http://' "$work/web-links"
)
echo "PASS: final Plex web URLs use detected addresses, prefer SSH server IP and respect service status"
