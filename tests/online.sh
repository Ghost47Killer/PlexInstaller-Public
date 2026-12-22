#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install-online.sh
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
select_firewall <<< y
test "$WITH_FIREWALL" = 1
select_firewall <<< n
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
grep -Eq "^  1\) Update / Repair[[:space:]]+Update components" "$work/menu-preview"
! grep -q "4) Repair" "$work/menu-preview"
grep -Eq "^  3\) Uninstall[[:space:]]+Remove Plex; keep local library data" "$work/menu-preview"
select_mode auto <<< 2; test "$SELECTED_MODE" = --reconfigure
select_mode auto <<< 3; test "$SELECTED_MODE" = --uninstall
installation_health() { return 4; }
select_mode auto <<< 1; test "$SELECTED_MODE" = --repair
select_mode --upgrade; test "$SELECTED_MODE" = --repair
installation_health() { return 5; }
if select_mode --repair; then exit 1; fi
if select_mode --upgrade; then exit 1; fi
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
test "$(cat "$FIREWALL_RESULT")" = $'setup\n--no-configure'
test -f "$work/rechecked"
rm -f "$FIREWALL_RESULT"
printf '%s\n' '#!/bin/bash' 'exit 3' > "$fixture_path"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
download_and_run --uninstall <<< y
test ! -e "$FIREWALL_RESULT"
echo "PASS: update preserves firewall, separate reconfigure choices, optional uninstall and cancelled uninstall"
