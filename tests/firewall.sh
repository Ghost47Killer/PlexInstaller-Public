#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source ./firewall.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/config" <<'CONFIG'
# Test-only addresses.
PLEX_ALLOW=192.0.2.0/24
PLEX_ALLOW=2001:db8:1::/64
SSH_PORT=2222
SSH_ALLOW=198.51.100.25
CONFIG
# Review should present addresses, not raw config keys or the SSH-port field.
(
    CONF="$work/display-config"
    cat > "$CONF" <<'CONFIG'
SSH_PORT=2222
ALLOW=192.0.2.0/24
ALLOW=198.51.100.25/32
ALLOW_TCP=203.0.113.10/32 443
PLEX_ALLOW=203.0.113.42/32
CONFIG
    require_host() { :; }
    nft() { [[ "$*" == '-n list ruleset' ]]; }
    show_active_access > "$work/display-summary"
    grep -Fxq '  192.0.2.0/24' "$work/display-summary"
    grep -Fxq '  198.51.100.25/32' "$work/display-summary"
    grep -Fxq '  203.0.113.10/32 443 (additional TCP access)' "$work/display-summary"
    grep -Fxq '  203.0.113.42/32 (Plex only; advanced)' "$work/display-summary"
    ! grep -qE 'SSH_PORT=|ALLOW=' "$work/display-summary"
)
echo "PASS: saved firewall access displayed as addresses without SSH_PORT or raw configuration keys"
SSH_CONNECTION='198.51.100.25 50000 192.0.2.5 2222' render_rules "$work/config" > "$work/rules"
grep -Fq 'policy drop;' "$work/rules"
grep -Fq 'ip saddr { 192.0.2.0/24 } tcp dport 32400 accept' "$work/rules"
grep -Fq 'ip6 saddr { 2001:db8:1::/64 } tcp dport 32400 accept' "$work/rules"
grep -Fq 'ip saddr { 198.51.100.25/32 } tcp dport 2222 accept' "$work/rules"
grep -Fq 'ct state established,related accept' "$work/rules"
! grep -q 'hook output' "$work/rules"
if SSH_CONNECTION='198.51.100.26 50000 192.0.2.5 2222' render_rules "$work/config" >/dev/null; then exit 1; fi
if SSH_CONNECTION='198.51.100.25 50000 192.0.2.5 22' render_rules "$work/config" >/dev/null; then exit 1; fi
printf '%s\n' 'PLEX_ALLOW=0.0.0.0/0' >> "$work/config"
if render_rules "$work/config" >/dev/null; then exit 1; fi
printf '%s\n' 'PLEX_ALLOW=192.0.2.0/24' 'SSH_PORT=22' > "$work/config"
if render_rules "$work/config" >/dev/null; then exit 1; fi
printf '%s\n' 'PLEX_ALLOW=192.0.2.1' 'SSH_PORT=0' > "$work/config"
SSH_CONNECTION= render_rules "$work/config" > "$work/rules"
! grep -q 'tcp dport 0 ' "$work/rules"
echo "PASS: rendered allowlist, deny policy, invalid input and SSH safety"
printf '%s\n' 'ALLOW=192.0.2.0/24' 'SSH_PORT=2222' > "$work/config"
SSH_CONNECTION='192.0.2.12 50000 192.0.2.5 2222' render_rules "$work/config" > "$work/rules"
grep -Fq 'ip saddr { 192.0.2.0/24 } tcp dport 32400 accept' "$work/rules"
grep -Fq 'ip saddr { 192.0.2.0/24 } tcp dport 2222 accept' "$work/rules"
! grep -Eq '^[[:space:]]+ip saddr .* } accept$' "$work/rules"
printf '%s\n' 'ALLOW=0.0.0.0/0' >> "$work/config"
if render_rules "$work/config" >/dev/null; then exit 1; fi
printf '%s\n' 'ALLOW=192.0.2.0/24' 'SSH_PORT=0' > "$work/config"
SSH_CONNECTION= render_rules "$work/config" > "$work/rules"
grep -Fq 'ip saddr { 192.0.2.0/24 } tcp dport 32400 accept' "$work/rules"
! grep -q 'tcp dport 22 accept' "$work/rules"
echo "PASS: one shared allowlist opens only Plex and configured SSH; console-only excludes SSH"
# Exercise the literal automatic rollback helper without touching the kernel.
awk "/^    cat > .*<<'ROLLBACK'/ {inside=1;next} /^ROLLBACK$/ {inside=0} inside" firewall.sh > "$work/rollback.sh"
mkdir "$work/bin" "$work/state"
export MOCK_STATE="$work/state"
cat > "$work/bin/nft" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
 list) test -f "$MOCK_STATE/live";;
 -f) cp "$2" "$MOCK_STATE/applied";;
 *) exit 1;;
esac
MOCK
chmod +x "$work/bin/nft"
export PATH="$work/bin:$PATH"
touch "$work/state/live"
printf 'table inet plexinstaller { }\n' > "$work/previous-live"
bash "$work/rollback.sh" "$work"
grep -Fxq 'delete table inet plexinstaller' "$work/state/applied"
grep -Fxq 'table inet plexinstaller { }' "$work/state/applied"
test -f "$work/rolled-back"
rm "$work/state/applied" "$work/rolled-back" "$work/previous-live"
touch "$work/confirmed"
bash "$work/rollback.sh" "$work"
test ! -e "$work/state/applied"
echo "PASS: previous rules restored by rollback, confirmed rules retained"
awk "/^        cat > .*<<'CONFIG'/ {inside=1;next} /^CONFIG$/ {inside=0} inside" firewall.sh > "$work/example"
cmp "$work/example" config/plex-firewall.conf.example
echo "PASS: documented example matches installed configuration"
# Only explicitly allowed destination ports may be opened.
printf '%s\n' 'PLEX_ALLOW=192.0.2.0/24' 'SSH_PORT=2222' 'SSH_ALLOW=198.51.100.25' 'ALLOW_TCP=192.0.2.10 443' 'ALLOW_UDP=2001:db8:1::/64 123' > "$work/config"
SSH_CONNECTION='198.51.100.25 50000 192.0.2.5 2222' render_rules "$work/config" > "$work/rules"
grep -Fq 'ip saddr { 192.0.2.10/32 } tcp dport 443 accept' "$work/rules"
grep -Fq 'ip6 saddr { 2001:db8:1::/64 } udp dport 123 accept' "$work/rules"
! grep -Eq '^[[:space:]]+ip6? saddr .* } accept$' "$work/rules"
printf '%s\n' 'ALLOW_TCP=0.0.0.0/0 443' >> "$work/config"
if render_rules "$work/config" >/dev/null; then exit 1; fi
sed -i '$d' "$work/config"
printf '%s\n' 'ALLOW_UDP=192.0.2.1 65536' >> "$work/config"
if render_rules "$work/config" >/dev/null; then exit 1; fi
echo "PASS: explicit TCP and UDP allowlists; unrestricted and invalid ports rejected"
cat > "$work/bin/ip" <<'MOCK'
#!/usr/bin/env bash
cat <<'JSON'
[{"ifname":"ens18","addr_info":[{"scope":"global","local":"192.0.2.12","prefixlen":27},{"scope":"global","local":"192.0.2.13","prefixlen":27},{"scope":"global","local":"2001:db8:1::2","prefixlen":64},{"scope":"link","local":"fe80::1","prefixlen":64}]},{"ifname":"lo","addr_info":[{"scope":"global","local":"127.0.0.1","prefixlen":8}]}]
JSON
MOCK
chmod +x "$work/bin/ip"
cat > "$work/bin/ss" <<'MOCK'
#!/usr/bin/env bash
if [[ -n "${SS_MOCK_PORT:-}" ]]; then
    printf 'LISTEN 0 128 0.0.0.0:%s 0.0.0.0:* users:(("sshd",pid=123,fd=3))\n' "$SS_MOCK_PORT"
fi
MOCK
chmod +x "$work/bin/ss"
(
    CONF="$work/wizard.conf"
    printf '%s\n' 'SSH_PORT=22' > "$CONF"
    # Accept all suggested addresses with Enter; then add another IP.
    SSH_CONNECTION='198.51.100.25 50000 192.0.2.12 2222' suggest_allowlist <<< $'\ny\n198.51.100.80\nn' > "$work/wizard-log"
    grep -Fxq 'SSH_PORT=2222' "$CONF"
    grep -Fq "Automatically using detected SSH TCP port 2222" "$work/wizard-log"
    ! grep -Fq "Use detected SSH port" "$work/wizard-log"
    grep -Fxq 'ALLOW=198.51.100.25/32' "$CONF"
    grep -Fxq 'ALLOW=192.0.2.0/27' "$CONF"
    grep -Fxq 'ALLOW=198.51.100.80/32' "$CONF"
    ! grep -q '2001:db8' "$work/wizard-log"
    ! grep -q 'PLEX_ALLOW=\|SSH_ALLOW=' "$CONF"
    test "$(grep -c 'ens18 (192.0.2.' "$work/wizard-log")" = 1
    grep -Fq 'Allow all new IPs and networks listed above? [Y/n]' "$work/wizard-log"
    SSH_CONNECTION='198.51.100.25 50000 192.0.2.12 2222' render_rules "$CONF" > "$work/wizard-rules"
    # Decline bulk approval and approve only the current SSH host.
    printf '%s\n' 'SSH_PORT=22' > "$CONF"
    SSH_CONNECTION='198.51.100.25 50000 192.0.2.12 2222' suggest_allowlist <<< $'n\ny\nn\nn'
    grep -Fxq 'ALLOW=198.51.100.25/32' "$CONF"
    ! grep -q 'ALLOW=192.0.2.0/27' "$CONF"
    # Decline bulk approval and accept each separate suggestion with Enter.
    printf '%s\n' 'SSH_PORT=22' > "$CONF"
    SSH_CONNECTION='198.51.100.25 50000 192.0.2.12 2222' suggest_allowlist <<< $'n\n\n\nn' > "$work/individual-log"
    grep -Fq 'Allow access from this network (192.0.2.0/27)? [Y/n]' "$work/individual-log"
    grep -Fxq 'ALLOW=198.51.100.25/32' "$CONF"
    grep -Fxq 'ALLOW=192.0.2.0/27' "$CONF"
    # Decline every suggestion on a console: nothing is changed.
    printf '%s\n' 'SSH_PORT=22' > "$CONF"
    cp "$CONF" "$work/before"
    SSH_CONNECTION= suggest_allowlist <<< $'n\nn\nn'
    cmp "$work/before" "$CONF"
    # A preconfigured console-only policy retains the disabled SSH port.
    printf '%s\n' 'SSH_PORT=0' > "$CONF"
    SSH_CONNECTION= suggest_allowlist <<< $'y\nn'
    grep -Fxq 'SSH_PORT=0' "$CONF"
    grep -Fxq 'ALLOW=192.0.2.0/27' "$CONF"
    printf '%s\n' 'SSH_PORT=22' > "$CONF"
    SS_MOCK_PORT=2200 SSH_CONNECTION= suggest_allowlist <<< $'y\nn' > "$work/console-port"
    grep -Fxq 'SSH_PORT=2200' "$CONF"
    grep -Fxq 'ALLOW=192.0.2.0/27' "$CONF"
    grep -Fq 'Automatically using detected SSH TCP port 2200' "$work/console-port"
    cp "$work/before" "$CONF"
    if SSH_CONNECTION= suggest_allowlist <<< y; then exit 1; fi
    cmp "$work/before" "$CONF"

)
echo "PASS: shared bulk-default approval, individual fallback, manual IP entry, IPv4 suggestions and EOF"

# Drive the actual Python allowlist wizard in a PTY. Verify editing a manual
# address rather than silently accepting the typo or dropping the edit.
printf '%s\n' 'SSH_PORT=22' > "$work/terminal.conf"
python3 - "$PWD/firewall.sh" "$work/terminal.conf" <<'PY'
import errno, os, pty, select, sys, time
script, config = sys.argv[1:]
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm"
    os.environ["SSH_CONNECTION"] = "198.51.100.25 50000 192.0.2.12 2222"
    os.execlp("bash", "bash", "-c", 'source "$1"; CONF="$2"; suggest_allowlist', "fixture", script, config)
prompts = [(b"Allow all new IPs", b"YeS\n"), (b"Add another allowed IP or CIDR?", b"Y\n"),
           (b"IP/CIDR: ", b"198.51.100.8X\x080\n"), (b"Add another allowed IP or CIDR?", b"No\n")]
out = b""
offset = 0
step = 0
end = time.monotonic() + 12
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
        if step < len(prompts) and prompts[step][0] in out[offset:]:
            # Wait for the end of the read prompt so Readline is ready.
            if step != 2 and b"] " not in out[offset:]:
                continue
            os.write(fd, prompts[step][1])
            offset = len(out)
            step += 1
finally:
    os.close(fd)
    try: os.kill(pid, 15)
    except ProcessLookupError: pass
    os.waitpid(pid, 0)
from pathlib import Path
assert step == len(prompts) and "ALLOW=198.51.100.80/32" in Path(config).read_text(), repr(out)
print("PASS: real firewall prompt accepts mixed-case selections and edited IP address")
PY

confirm_firewall_apply <<< ""
confirm_firewall_apply <<< y
if confirm_firewall_apply <<< n; then exit 1; fi
if confirm_firewall_apply </dev/null; then exit 1; fi
echo "PASS: Apply defaults Yes only on explicit Enter, No or EOF does not apply"

# Render the live/proposed summary from a real-format nftables rule fixture.
cat > "$work/review-rules" <<'RULES'
table inet plexinstaller {
 chain input {
  type filter hook input priority filter; policy drop;
  ip saddr { 192.0.2.0/27, 198.51.100.25/32 } tcp dport 32400 accept
  ip saddr { 192.0.2.0/27, 198.51.100.25/32 } tcp dport 2222 accept
  ip saddr 203.0.113.42 tcp dport 443 accept
  ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
 }
}
RULES
summarize_firewall_access < "$work/review-rules" > "$work/rules-summary"
grep -Eq '192\.0\.2\.0/27[[:space:]]+TCP 2222, TCP 32400' "$work/rules-summary"
grep -Eq '203\.0\.113\.42[[:space:]]+TCP 443' "$work/rules-summary"
! grep -q 'table inet' "$work/rules-summary"
echo "PASS: friendly live rules summary with exact allowed ports"
(
    CONF="$work/modify.conf"
    printf '%s\n' 'SSH_PORT=22' 'ALLOW=198.51.100.25/32' 'ALLOW=192.0.2.0/27' 'ALLOW=203.0.113.42' 'ALLOW_TCP=203.0.113.42 443' > "$CONF"
    SSH_CONNECTION='198.51.100.25 50000 192.0.2.12 2222' suggest_allowlist replace <<< $'n\ny\nn\ny\nn' > "$work/modify-log"
    grep -Fxq 'SSH_PORT=2222' "$CONF"
    grep -Fxq 'ALLOW=198.51.100.25/32' "$CONF"
    ! grep -Fxq 'ALLOW=192.0.2.0/27' "$CONF"
    grep -Fxq 'ALLOW=203.0.113.42/32' "$CONF"
    grep -Fxq 'ALLOW_TCP=203.0.113.42 443' "$CONF"
    grep -Fq 'Previously saved address' "$work/modify-log"
    cp "$CONF" "$work/modify-before"
    rc=0
    SSH_CONNECTION='198.51.100.25 50000 192.0.2.12 2222' suggest_allowlist replace <<< $'n\nn\nn\nn\nn' || rc=$?
    test "$rc" = 3
    cmp "$CONF" "$work/modify-before"
)
echo "PASS: rescan reoffers saved and detected addresses; removal retains custom ports; all declined leaves config unchanged"

# No host changes: mock editor/apply and the installed command.
interactive_session() { return 0; }
CMD="$work/manager"
export CONFIGURE_LOG="$work/configure-log"
printf '%s\n' '#!/bin/bash' 'echo "$*" >> "$CONFIGURE_LOG"' > "$CMD"
chmod +x "$CMD"
configure_after_setup </dev/null
# No second yes/no prompt: the guided setup is entered without reading a second confirmation.
test "$(cat "$CONFIGURE_LOG")" = configure
require_host() { :; }
safe_config() { :; }
stat() { if [[ "$*" == *'%u:%a'* ]]; then printf '0:%s\n' "$(command stat -c %a -- "${@: -1}")"; else command stat "$@"; fi; }
CONF="$work/test-config"; DIR="$work/guide-dir"; mkdir "$DIR"; touch "$CONF"
RULES="$DIR/firewall.nft"; UNINSTALL_LOCK="$work/fixture-lock"
suggest_allowlist() { echo wizard >> "$CONFIGURE_LOG"; printf '%s\n' "$1" > "$work/wizard-mode"; }
render_rules() { :; }
nano() { echo editor >> "$CONFIGURE_LOG"; }
apply_once() { echo apply >> "$CONFIGURE_LOG"; }
configure_rules
test "$(tail -n2 "$CONFIGURE_LOG")" = $'wizard\napply'
edit_config
test "$(tail -n1 "$CONFIGURE_LOG")" = editor
interactive_session() { return 1; }
configure_after_setup
test "$(wc -l < "$CONFIGURE_LOG")" = 4
echo "PASS: automatic guided setup, advanced editor only on request, and noninteractive skip"
(
    interactive_session() { return 0; }
    : > "$CONFIGURE_LOG"
    show_active_access() { echo active >> "$CONFIGURE_LOG"; }
    rc=0
    configure_rules --review <<< n || rc=$?
    test "$rc" = 3
    test "$(cat "$CONFIGURE_LOG")" = active
    : > "$CONFIGURE_LOG"
    configure_rules --review <<< ""
    test "$(cat "$CONFIGURE_LOG")" = $'active\nwizard\napply'
    test "$(cat "$work/wizard-mode")" = replace
)
echo "PASS: current access shown before modify; No skips scan and Yes rescans"

(
    attempts=0
    apply_once() { attempts=$((attempts+1)); if (( attempts == 1 )); then return 4; fi; }
    prepare_allowlist() { :; }
    apply_with_retry direct <<< ""
    test "$attempts" = 2
    attempts=0
    rc=0
    apply_with_retry direct <<< n || rc=$?
    test "$rc" = 3
    test "$attempts" = 1
    apply_once() { return 1; }
    rc=0
    apply_with_retry direct <<< R || rc=$?
    test "$rc" = 1
)
echo "PASS: only successful rollback offers retry or skip; rollback failures stop"

# Test the setup entry point itself without touching any host path.
CONF="$work/setup.conf"
DIR="$work/setup-dir"
UNIT="$work/setup.service"
CMD="$work/setup-manager"
dependencies() { :; }
systemctl() { test "$*" = daemon-reload; }
install() {
    if [[ "${@: -1}" == "$CMD" ]]; then
        printf '%s\n' '#!/bin/bash' '# Optional host-only nftables firewall' 'echo "$*" >> "$CONFIGURE_LOG"' > "$CMD"
        chmod 755 "$CMD"
    else
        command install "$@"
    fi
}
interactive_session() { return 0; }
: > "$CONFIGURE_LOG"
main setup </dev/null
test "$(cat "$CONFIGURE_LOG")" = configure
test -f "$CONF" && test -f "$UNIT"
interactive_session() { return 1; }
: > "$CONFIGURE_LOG"
main setup </dev/null
test ! -s "$CONFIGURE_LOG"
echo "PASS: actual setup entry point opens configuration once; unattended installation does not open editor"

: > "$CONFIGURE_LOG"
interactive_session() { return 0; }
main setup --no-configure
test ! -s "$CONFIGURE_LOG"
BACKUP_ROOT="$work/backups"
UNINSTALL_LOCK="$work/uninstall-lock"
RULES="$work/setup-rules"
printf 'table inet plexinstaller { }\n' > "$RULES"
touch "$work/unrelated" "$work/live-managed"
nft() {
    case "$*" in
        'list table inet plexinstaller') test -f "$work/live-managed";;
        'delete table inet plexinstaller') rm -f "$work/live-managed";;
        *) return 1;;
    esac
}
systemctl() { [[ "$*" == 'disable --now plexinstaller-firewall.service' || "$*" == daemon-reload ]]; }
main uninstall
test ! -e "$CMD" && test ! -e "$CONF" && test ! -e "$UNIT"
test ! -e "$RULES" && test ! -e "$work/live-managed"
test -f "$work/unrelated"
test -n "$(find "$BACKUP_ROOT" -name setup.conf -print -quit)"
echo "PASS: silent manager update and scoped firewall uninstall"

# Run the real configure/apply-once entrypoints against a disposable simulated
# nftables/systemd host. Override only machine discovery, paths, and the wizard
# input (the real wizard itself and its TTY are exercised above).
(
    root="$work/transaction-host"
    mkdir -p "$root/bin" "$root/etc"
    export MOCK_HOST="$root"
    export PATH="$root/bin:$PATH"
    python3 - "$root" <<'PY'
import sys
from pathlib import Path
r=Path(sys.argv[1])
s=Path("firewall.sh").read_text()
for a,b in {
    "CONF=/etc/plex-firewall.conf": f'CONF="{r}/config"',
    "CMD=/usr/local/sbin/plex-firewall": f'CMD="{r}/manager"',
    "DIR=/etc/plexinstaller": f'DIR="{r}/etc"',
    "UNIT=/etc/systemd/system/$SERVICE": f'UNIT="{r}/unit"',
    "UNINSTALL_LOCK=/run/lock/plexinstaller-firewall.lock": f'UNINSTALL_LOCK="{r}/change-lock"',
}.items():
    assert a in s
    s=s.replace(a,b,1)
shim="""
require_host() { :; }
safe_config() { [[ -f "$CONF" && ! -L "$CONF" ]]; }
stat() { if [[ "$*" == *'%u:%a'* ]]; then printf '0:%s\\n' "$(command stat -c %a -- "${@: -1}")"; else command stat "$@"; fi; }
interactive_session() { return 0; }
check_other_firewall() { return 0; }
suggest_allowlist() {
    printf 'ALLOW=203.0.113.0/24\\nSSH_PORT=22\\n' > "$CONF"
}
read() {
    if [[ "${MOCK_TIMEOUT:-}" == yes && "$*" == *"Type KEEP"* ]]; then return 142; fi
    builtin read "$@"
}
"""
s=s.replace('if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi',shim+'\nif [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi')
(r/"manager").write_text(s)
PY
    chmod +x "$root/manager"
    touch "$root/unit"
    cat > "$root/bin/nft" <<'MOCK'
#!/usr/bin/env bash
set -eu
case "$1" in
    list)
        test -f "$MOCK_HOST/live"
        cat "$MOCK_HOST/live";;
    --check) test -s "$3";;
    -f)
        if [[ "$2" == */restore.nft && -f "$MOCK_HOST/fail-rollback" ]]; then exit 42; fi
        sed '/^delete table inet plexinstaller$/d' "$2" > "$MOCK_HOST/live.next"
        if [[ -s "$MOCK_HOST/live.next" ]]; then mv "$MOCK_HOST/live.next" "$MOCK_HOST/live"
        else rm -f "$MOCK_HOST/live.next" "$MOCK_HOST/live"; fi;;
    *) exit 1;;
esac
MOCK
    cat > "$root/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
set -eu
case "$1" in
    is-enabled) test -f "$MOCK_HOST/enabled";;
    is-active) test -f "$MOCK_HOST/active";;
    enable)
        touch "$MOCK_HOST/enabled" "$MOCK_HOST/active"
        if [[ -f "$MOCK_HOST/crash-commit" ]]; then kill -9 "$PPID"; exit 77; fi
        test ! -f "$MOCK_HOST/fail-enable";;
    start) touch "$MOCK_HOST/active";;
    disable) rm -f "$MOCK_HOST/enabled";;
    stop) if [[ "$2" == plexinstaller-firewall.service ]]; then rm -f "$MOCK_HOST/active" "$MOCK_HOST/live"; fi;;
    *) exit 1;;
esac
MOCK
    cat > "$root/bin/install" <<'MOCK'
#!/usr/bin/env bash
if [[ "${@: -1}" == */firewall.nft.rollback-new && -f "$MOCK_HOST/fail-restore" ]]; then exit 43; fi
exec /usr/bin/install "$@"
MOCK
    printf '#!/bin/bash\nexit 0\n' > "$root/bin/systemd-run"
    chmod +x "$root/bin/"*
    # These fixture files model a confirmed running installation.
    printf 'ALLOW=192.0.2.0/24\nSSH_PORT=22\n' > "$root/original-config"
    SSH_CONNECTION= bash -c 'source "$1"; render_rules "$2"' fixture "$PWD/firewall.sh" "$root/original-config" > "$root/original-rules"
    journal="$root/etc/.firewall-transaction"
    reset_fixture() {
        cp "$root/original-config" "$root/config"
        cp "$root/original-rules" "$root/etc/firewall.nft"
        cp "$root/original-rules" "$root/live"
        touch "$root/enabled" "$root/active"
        rm -f "$root/fail-enable" "$root/fail-rollback" "$root/crash-commit" "$root/fail-restore"
    }
    unchanged() {
        cmp "$root/config" "$root/original-config"
        cmp "$root/etc/firewall.nft" "$root/original-rules"
        cmp "$root/live" "$root/original-rules"
        test -f "$root/active" && test -f "$root/enabled"
    }
    expect_rc() {
        local expected=$1 rc=0; shift
        "$@" > "$root/last-output" 2>&1 || rc=$?
        if [[ "$rc" != "$expected" ]]; then cat "$root/last-output"; echo "Expected exit $expected, got $rc" >&2; return 1; fi
    }
    reset_fixture
    expect_rc 3 "$root/manager" configure --reviewed <<< n
    unchanged
    test ! -e "$journal"
    expect_rc 3 "$root/manager" configure --reviewed <<< $'y\nWRONG\nn'
    unchanged
    test ! -e "$journal"
    grep -Fq 'Previous firewall settings restored.' "$root/last-output"
    MOCK_TIMEOUT=yes expect_rc 3 "$root/manager" configure --reviewed <<< $'y\nn'
    unchanged
    grep -Fq 'No confirmation received before the timeout.' "$root/last-output"
    expect_rc 0 "$root/manager" configure --reviewed <<< $'y\nkEeP'
    grep -Fxq 'ALLOW=203.0.113.0/24' "$root/config"
    grep -Fq '203.0.113.0/24' "$root/etc/firewall.nft"
    cmp "$root/etc/firewall.nft" "$root/live"
    test ! -e "$journal"
    echo "PASS: real guided transaction keeps saved configuration unchanged on decline/invalid confirmation/timeout; KEEP publishes all three states"
    reset_fixture
    touch "$root/fail-enable"
    expect_rc 1 "$root/manager" configure --reviewed <<< $'y\nKEEP'
    unchanged
    test ! -e "$journal"
    reset_fixture
    touch "$root/fail-rollback"
    expect_rc 1 "$root/manager" configure --reviewed <<< $'y\nWRONG\ny'
    test -f "$journal/previous-live" && test -f "$journal/previous-config" && test -f "$journal/previous-persistent"
    grep -Fq 'restoration evidence' "$root/last-output"
    rm "$root/fail-rollback"
    expect_rc 3 "$root/manager" apply <<< n
    unchanged
    test ! -e "$journal"
    echo "PASS: failed persistence restores saved and live data; failed rollback retains journal and next operation recovers"
    # Even a failed persistent-file restore must restore the previous live
    # access and retain evidence for a later recovery.
    reset_fixture
    touch "$root/fail-enable" "$root/fail-restore"
    expect_rc 1 "$root/manager" configure --reviewed <<< $'y\nKEEP'
    cmp "$root/config" "$root/original-config"
    cmp "$root/live" "$root/original-rules"
    test -f "$journal/previous-persistent"
    rm "$root/fail-restore" "$root/fail-enable"
    expect_rc 3 "$root/manager" apply <<< n
    unchanged
    # The manager may be installed but no prior firewall has been configured.
    rm "$root/etc/firewall.nft" "$root/live" "$root/enabled" "$root/active"
    touch "$root/fail-enable"
    expect_rc 1 "$root/manager" configure --reviewed <<< $'y\nKEEP'
    test ! -e "$root/etc/firewall.nft" && test ! -e "$root/live"
    test ! -e "$root/enabled" && test ! -e "$root/active"
    cmp "$root/config" "$root/original-config"
    test ! -e "$journal"
    echo "PASS: rollback of a failed saved-rules restore still restores live access; first activation failure leaves service disabled"
    reset_fixture
    touch "$root/crash-commit"
    expect_rc 137 "$root/manager" configure --reviewed <<< $'y\nKEEP'
    test -f "$journal/persisting" && test ! -e "$journal/confirmed"
    rm "$root/crash-commit"
    # A stale timer from a previous transaction must not roll back this one.
    bash "$journal/rollback.sh" "$journal" "" stale-timer
    test ! -e "$journal/rolled-back"
    grep -Fxq 'ALLOW=203.0.113.0/24' "$root/config"
    # Model the scheduled timer invoking the actual recovery helper after an abrupt kill.
    bash "$journal/rollback.sh" "$journal" "" "$(cat "$journal/timer")"
    unchanged
    test -f "$journal/rolled-back"
    expect_rc 3 "$root/manager" apply <<< n
    test ! -e "$journal"
    # A deliberately edited advanced configuration is not undone on decline.
    printf 'ALLOW=203.0.113.0/24\nSSH_PORT=22\n' > "$root/config"
    cp "$root/config" "$root/advanced-edited"
    expect_rc 3 "$root/manager" apply <<< $'y\nWRONG\nn'
    cmp "$root/config" "$root/advanced-edited"
    cmp "$root/etc/firewall.nft" "$root/original-rules"
    cmp "$root/live" "$root/original-rules"
    reset_fixture
    touch "$root/crash-commit"
    expect_rc 137 "$root/manager" configure --reviewed <<< $'y\nKEEP'
    rm "$root/crash-commit" "$root/live"
    expect_rc 0 "$root/manager" boot
    unchanged
    test ! -e "$journal"
    (
        exec 7>"$root/change-lock"
        flock -n 7
        expect_rc 1 "$root/manager" apply <<< y
    )
    unchanged
    sed -i 's/policy drop/policy accept/' "$root/etc/firewall.nft"
    expect_rc 1 "$root/manager" boot
    cmp "$root/live" "$root/original-rules"
    reset_fixture
    echo "PASS: abrupt commit death recovers by timed helper and on reboot; advanced edits retained and simultaneous changes refused"
    # Repair uses last confirmed rules, not manually edited/unapplied allowlist.
    reset_fixture
    printf 'ALLOW=203.0.113.0/24\nSSH_PORT=22\n' > "$root/config"
    cp "$root/config" "$root/advanced-pending"
    sed -i 's/192.0.2.0\/24/192.0.2.0\/25/g' "$root/live"
    cp "$root/live" "$root/drifted"
    SSH_CONNECTION='198.51.100.50 50000 192.0.2.5 22' expect_rc 1 "$root/manager" repair <<< $'y\nKEEP'
    cmp "$root/live" "$root/drifted"
    SSH_CONNECTION='192.0.2.50 50000 192.0.2.5 22' expect_rc 3 "$root/manager" repair <<< n
    cmp "$root/live" "$root/drifted"
    SSH_CONNECTION='192.0.2.50 50000 192.0.2.5 22' expect_rc 4 "$root/manager" repair <<< $'y\nWRONG'
    cmp "$root/live" "$root/drifted"
    SSH_CONNECTION='192.0.2.50 50000 192.0.2.5 22' expect_rc 0 "$root/manager" repair <<< $'y\nKEEP'
    cmp "$root/live" "$root/original-rules"
    cmp "$root/etc/firewall.nft" "$root/original-rules"
    cmp "$root/config" "$root/advanced-pending"
    rm "$root/active"
    expect_rc 0 "$root/manager" repair </dev/null
    test -f "$root/active"
    rm "$root/live"
    expect_rc 0 "$root/manager" repair <<< $'y\nKEEP'
    cmp "$root/live" "$root/original-rules"
    sed -i '/ct state invalid drop/a\        tcp dport 9999 accept' "$root/live"
    cp "$root/live" "$root/unknown-live"
    expect_rc 1 "$root/manager" repair <<< $'y\nKEEP'
    cmp "$root/live" "$root/unknown-live"
    rm "$root/enabled" "$root/live" "$root/active"
    expect_rc 3 "$root/manager" repair <<< $'y\nKEEP'
    test ! -e "$root/enabled" && test ! -e "$root/live"
    echo "PASS: confirmed-only repair restores known drift and active service; SSH refusal, rollback, unknown rules and disabled firewall remain safe"

    printf 'SSH_PORT=22\n' > "$root/empty"
    bash -c 'source "$1"; render_rules "$2" validate' fixture "$PWD/firewall.sh" "$root/empty"
    printf 'SSH_PORT=32400\n' > "$root/empty"
    if bash -c 'source "$1"; render_rules "$2" validate' fixture "$PWD/firewall.sh" "$root/empty"; then exit 1; fi
)
(
    CMD="$work/failing-setup-manager"
    printf '#!/bin/bash\nexit 42\n' > "$CMD"; chmod +x "$CMD"
    interactive_session() { return 0; }
    rc=0; configure_after_setup || rc=$?
    test "$rc" = 42
)
echo "PASS: actual setup propagates firewall failure; syntax validator permits an empty configuration but rejects malformed settings"
