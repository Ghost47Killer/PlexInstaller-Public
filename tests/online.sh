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
# With the optional firewall selected, verify BOTH files before execution.
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$RESULT_FILE"' > "$fixture_path"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$FIREWALL_RESULT"' > "$work/firewall-fixture"
firewall_fixture="$work/firewall-fixture"
export FIREWALL_RESULT="$work/firewall-result"
INSTALL_SHA256=$(sha256sum "$fixture_path" | cut -d ' ' -f1)
FIREWALL_SHA256=$(sha256sum "$firewall_fixture" | cut -d ' ' -f1)
FIREWALL_URL=https://example.invalid/firewall
WITH_FIREWALL=1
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
test ! -e "$RESULT_FILE"
test ! -e "$FIREWALL_RESULT"
echo "PASS: dependency-first bootstrap and optional firewall verified before either executes"
online_interactive() { return 0; }
FIREWALL_CHOICE=ask
select_firewall <<< y
test "$WITH_FIREWALL" = 1
select_firewall <<< n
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
