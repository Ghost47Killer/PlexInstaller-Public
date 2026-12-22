#!/bin/bash
# Non-destructive mocked recovery tests. No NAS or systemd writes.
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n install.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '/^[[:space:]]*cat > "\$STAGE\/manager" <<.MANAGER./ {on=1;next} /^MANAGER$/ {on=0} on' install.sh > "$tmp/manager"
bash -n "$tmp/manager"
sed '/^case "${1:-help}" in/,$d' "$tmp/manager" > "$tmp/functions"
# Override root check without executing real management commands.
id() { echo 0; }
source "$tmp/functions"
# Retain the real verifier for separate tests before replacing it with mocks.
eval "$(declare -f verify_mount | sed '1s/verify_mount/real_verify_mount/')"
trap 'rm -rf "$tmp"' EXIT
STATE_DIR="$tmp/state"; STATE_FILE="$STATE_DIR/state"
mock_clock=1000; healthy=1; mounted=1; running=1; stops=0; starts=0; connects=0; authfail=0; connection_fails=0; mount_options=ro,nosuid,nodev,noexec; access_mode=ro
load_config() { ENABLED=yes; NAS_IP=storage; SOURCE=//storage/media; CONNECT_TIMEOUT=5; HEALTHY_INTERVAL=60; RETRY_INTERVAL=15; FAILURE_THRESHOLD=3; AUTH_BACKOFF_MAX=900; ACCESS_MODE="$access_mode"; READ_TIMEOUT=1; }
validate_config() { return 0; }
date() { echo "$mock_clock"; }
nc() { (( healthy )); }
verify_mount() { (( healthy && mounted )); }
findmnt() { if (( mounted )); then case "$*" in *OPTIONS*) echo "$mount_options";; *) echo //storage/media;; esac; else return 1; fi; }
timeout() { return 0; }
systemctl() {
    case "$1" in
        is-active) (( running ));;
        stop) stops=$((stops+1)); running=0;;
        start) starts=$((starts+1)); running=1;;
        *) return 1;;
    esac
}
connect_storage() { connects=$((connects+1)); if (( authfail )); then return_auth=1; return 1; fi; (( healthy && ! connection_fails )) || return 1; mounted=1; mount_options="$access_mode,nosuid,nodev,noexec"; }
assert() { if ! "$@"; then echo "FAIL: $*"; exit 1; fi; }
retry_or_skip_nas <<< R
retry_or_skip_nas <<< retry
retry_or_skip_nas <<< $'invalid\nR'
if retry_or_skip_nas <<< S; then exit 1; fi
if retry_or_skip_nas <<< skip; then exit 1; fi
if retry_or_skip_nas </dev/null; then exit 1; fi
echo "PASS: NAS failure Retry/Skip choice"
recover
read -r next failures auth phase outage < "$STATE_FILE"
assert test "$next" = 1060
assert test "$phase" = healthy
healthy=0; mock_clock=1015; recover
assert test "$stops" = 0
mock_clock=1060; recover
assert test "$stops" = 0
mock_clock=1075; recover
assert test "$stops" = 0
mock_clock=1090; recover
assert test "$stops" = 1
assert test "$connects" = 1
healthy=1; mock_clock=1105; recover
assert test "$starts" = 1
read -r next failures auth phase outage < "$STATE_FILE"
assert test "$phase" = healthy
assert test "$failures" = 0
# Missing mount: no grace period; exponential authentication backoff.
mock_clock=1165; mounted=0; authfail=1; recover
read -r next failures auth phase outage < "$STATE_FILE"
assert test "$next" = 1195
assert test "$auth" = 1
mock_clock=1195; recover
read -r next failures auth phase outage < "$STATE_FILE"
assert test "$next" = 1255
assert test "$auth" = 2
# New verification checks the actual access mode and security flags.
mounted=1; load_config
assert real_verify_mount
mount_options=rw,nosuid,nodev,noexec
assert test "$access_mode" = ro
if real_verify_mount; then echo "Read/write mount wrongly accepted"; exit 1; fi
mount_options=ro,nodev,noexec
if real_verify_mount; then echo "Unsafe mount wrongly accepted"; exit 1; fi
mount_options=ro,nosuid,nodev,noexec
assert real_verify_mount
# Unsafe mount bypasses grace: no Plex playback until a secure mount is present.
mock_clock=1300; healthy=1; running=1; mounted=1; authfail=0; mount_options=rw,nosuid,nodev,noexec
verify_mount() { real_verify_mount; }
old_stops=$stops; connection_fails=1
recover
assert test "$stops" = "$((old_stops + 1))"
assert test "$running" = 0
echo "Recovery policy and mount safety tests passed."

