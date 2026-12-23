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
MOUNT="$tmp/mock-mount"
# Simulate root ownership of disposable fixture paths.
stat() { if [[ "$2" == %u ]]; then echo 0; else command stat "$@"; fi; }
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
retry_or_skip_nas <<< Y
retry_or_skip_nas <<< yes
retry_or_skip_nas <<< ""
retry_or_skip_nas <<< $'invalid\ny'
if retry_or_skip_nas <<< N; then exit 1; fi
if retry_or_skip_nas <<< no; then exit 1; fi
if retry_or_skip_nas </dev/null; then exit 1; fi
echo "PASS: NAS retry Y/n; Enter retries, No and EOF skip"
for answer in '' Y y YeS; do keep_current_storage_ip <<< "$answer"; done
for answer in N n No; do rc=0; keep_current_storage_ip <<< "$answer" || rc=$?; test "$rc" = 1; done
rc=0; keep_current_storage_ip </dev/null || rc=$?; test "$rc" = 3
rc=0; keep_current_storage_ip <<< S || rc=$?; test "$rc" = 2
echo "PASS: keep current NAS IP defaults to Yes; accepts both cases, No changes IP and EOF cancels"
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
if (timeout() { return 1; }; real_verify_mount); then echo "Unreadable mount accepted"; exit 1; fi
# Unsafe mount bypasses grace: no Plex playback until a secure mount is present.
mock_clock=1300; healthy=1; running=1; mounted=1; authfail=0; mount_options=rw,nosuid,nodev,noexec
verify_mount() { real_verify_mount; }
old_stops=$stops; connection_fails=1
recover
assert test "$stops" = "$((old_stops + 1))"
assert test "$running" = 0
echo "Recovery policy and mount safety tests passed."

# Test the actual NAS prompt helper on a controlling terminal, not piped input.
# Password edits must work without showing any portion of the entered text.
python3 - "$tmp/functions" <<'PY'
import errno, os, pty, select, sys, time
source = sys.argv[1]
for secret in (False, True):
    for erase in (b"\x08", b"\x7f"):
        pid, fd = pty.fork()
        if pid == 0:
            os.environ["TERM"] = "xterm"
            prompt = "Password: " if secret else "Username: "
            command = 'id(){ echo 0; }; source "$1"; read_nas_field "$2" VALUE "$3"; [[ "$VALUE" == FixtureName ]] && echo FIELD_ACCEPTED'
            os.execlp("bash", "bash", "-c", command, "fixture", source, prompt, "secret" if secret else "visible")
        out = b""
        sent = False
        end = time.monotonic() + 5
        try:
            while time.monotonic() < end:
                if not select.select([fd], [], [], .15)[0]:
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
                if not sent and (b"Password: " in out or b"Username: " in out):
                    os.write(fd, b"FixturX" + erase + b"eName\n")
                    sent = True
        finally:
            os.close(fd)
            try: os.kill(pid, 15)
            except ProcessLookupError: pass
            os.waitpid(pid, 0)
        assert sent and b"FIELD_ACCEPTED" in out, repr(out)
        if secret:
            assert b"Fixtur" not in out and b"eName" not in out, repr(out)
print("PASS: NAS username and masked password accept Backspace and DEL, and preserve case")
PY


# Prove cancellation rolls back via the real signal/EXIT handlers, not a mock
# rollback routine. All mount, service, and config effects use disposable files.
(
    source "$tmp/functions"
    trap 'rm -rf "$tmp/transaction"' EXIT
    fx="$tmp/transaction"; mkdir -p "$fx"
    CONF="$fx/config"; MOUNT="$fx/mount"
    STATE_DIR="$fx/state"; STATE_FILE="$STATE_DIR/state"
    # Test as an unprivileged user, simulate uid 0 but keep actual mode checks.
    stat() {
        if [[ "$2" == '%u:%a' ]]; then printf '0:%s\n' "$(command stat -c %a -- "${*: -1}")"; 
        elif [[ "$2" == '%u' ]]; then echo 0; else command stat "$@"; fi
    }
    chown() { return 0; }
    mkdir -p "$MOUNT"
    original=$'ENABLED=yes\nNAS_IP=old.example\nNAS_SHARE=media\nNAS_USER=fixture\nNAS_PASSWORD=fixture\nACCESS_MODE=ro'
    printf '%s\n' "$original" > "$fx/original"
    chmod 600 "$fx/original"
    reset_fixture() {
        cp "$fx/original" "$CONF"
        chmod 600 "$CONF"
        printf '%s\n' //old.example/media > "$fx/mounted"
        printf 'yes\n' > "$fx/plexmediaserver.service.active"
        printf 'yes\n' > "$fx/plex-nas.timer.active"
        printf 'no\n' > "$fx/plex-nas.service.active"
        printf 'enabled\n' > "$fx/timer-enabled"
        : > "$fx/actions"
    }
    systemctl() {
        local action="$1" unit="${*: -1}"
        case "$action" in
            is-enabled) cat "$fx/timer-enabled";;
            is-active) [[ "$(cat "$fx/$unit.active")" == yes ]];;
            stop) echo no > "$fx/$unit.active"; echo "stop $unit" >> "$fx/actions";;
            start) echo yes > "$fx/$unit.active"; echo "start $unit" >> "$fx/actions";;
            enable) echo enabled > "$fx/timer-enabled"; if [[ "$*" == *--now* ]]; then echo yes > "$fx/$unit.active"; fi;;
            disable) echo disabled > "$fx/timer-enabled";;
            *) return 1;;
        esac
    }
    mountpoint() { [[ -f "$fx/mounted" ]]; }
    findmnt() { cat "$fx/mounted"; }
    timeout() { [[ "$*" == *umount* ]] && rm -f "$fx/mounted"; }
    pause_recovery() { systemctl stop plex-nas.timer && systemctl stop plex-nas.service && systemctl stop plexmediaserver.service; }
    verify_mount() { [[ -f "$fx/mounted" && "$(cat "$fx/mounted")" == "$SOURCE" && "$ENABLED" == yes ]]; }
    connect_storage() { load_config "${1:-$CONF}" && printf '%s\n' "$SOURCE" > "$fx/mounted"; }
    verify_original() {
        cmp "$fx/original" "$CONF"
        test "$(cat "$fx/mounted")" = //old.example/media
        test "$(cat "$fx/plexmediaserver.service.active")" = yes
        test "$(cat "$fx/plex-nas.timer.active")" = yes
        test "$(cat "$fx/timer-enabled")" = enabled
        test ! -e "$(journal_path)"
    }
    reset_fixture
    configure_storage_wizard() { kill -INT "$BASHPID"; return 99; }
    rc=0; configure_storage || rc=$?
    test "$rc" = 130
    verify_original
    test ! -s "$fx/actions"
    echo "PASS: Ctrl+C during NAS prompts leaves config, mount and services untouched"
    for interruption in INT TERM skip error crash success; do
        reset_fixture
        configure_storage_wizard() {
            CONFIG_CANDIDATE_SOURCE=//new.example/media
            NAS_IP=new.example; SOURCE="$CONFIG_CANDIDATE_SOURCE"
            prepare_nas_change || return 1
            cmp "$fx/original" "$CONF"
            printf '%s\n' //new.example/media > "$fx/mounted"
            case "$interruption" in
                INT) kill -INT "$BASHPID";;
                TERM) kill -TERM "$BASHPID";;
                skip) skip_config;;
                error) return 7;;
                crash) kill -KILL "$BASHPID" ;;
                success) publish_config "$(journal_path)/candidate.conf" && clear_journal && CONFIG_COMMITTED=1;;
            esac
        }
        rc=0; configure_storage || rc=$?
        case "$interruption" in
            INT) test "$rc" = 130;;
            TERM) test "$rc" = 143;;
            skip|success) test "$rc" = 0;;
            error) test "$rc" = 7;;
            crash) test "$rc" = 137; cmp "$fx/original" "$CONF"; rollback_nas_change recover;;
        esac
        if [[ "$interruption" == success ]]; then
            grep -qx NAS_IP=new.example "$CONF"
            test "$(cat "$fx/mounted")" = //new.example/media
            test ! -e "$(journal_path)"
        else
            verify_original
        fi
    done
    echo "PASS: SIGINT/SIGTERM, skip and failure during NAS application restore prior settings; successful change commits"
)

# Filesystem safety: the real helpers refuse symlinks, populated paths, and
# configs with insufficient protection. No kernel mount calls.
(
    source "$tmp/functions"
    fx="$tmp/safety"; mkdir -p "$fx/local"
    CONF="$fx/config"; MOUNT="$fx/mount"
    printf 'ENABLED=no\n' > "$CONF"
    stat() {
        if [[ "$2" == '%u:%a' ]]; then printf '0:%s\n' "$(command stat -c %a -- "${*: -1}")";
        elif [[ "$2" == '%u' ]]; then echo 0; else command stat "$@"; fi
    }
    mountpoint() { return 1; }
    chmod 600 "$CONF"; load_config
    chmod 644 "$CONF"; if load_config; then exit 1; fi
    ln -s "$CONF" "$fx/config-link"; if load_config "$fx/config-link"; then exit 1; fi
    ln -s "$fx/local" "$MOUNT"; if ensure_mount_target; then exit 1; fi
    test "$(command stat -c %a "$fx/local")" != 0
    rm "$MOUNT"; mkdir "$MOUNT"; touch "$MOUNT/local-file"
    if ensure_mount_target; then exit 1; fi
    test -f "$MOUNT/local-file"
    rm "$MOUNT/local-file"; ensure_mount_target
    test "$(command stat -c %a "$MOUNT")" = 0
    chmod 700 "$MOUNT"
    printf 'ENABLED=yes\nNAS_IP=storage.example\nNAS_SHARE=media\nNAS_USER=fixture\nACCESS_MODE=ro\n' > "$CONF"
    chmod 600 "$CONF"
    mountpoint() { return 0; }
    findmnt() { echo //foreign.example/media; }
    nc() { return 0; }
    systemctl() { echo "unexpected service operation: $*" >&2; touch "$fx/unexpected"; return 1; }
    timeout() { echo "unexpected command: $*" >&2; touch "$fx/unexpected"; return 1; }
    if connect_storage; then exit 1; fi
    if restart_storage; then exit 1; fi
    test ! -e "$fx/unexpected"
    echo "PASS: foreign mounts are not unmounted by recovery or restart"
    echo "PASS: symlink, local nonempty mountpoint and insecure config refused"
)
