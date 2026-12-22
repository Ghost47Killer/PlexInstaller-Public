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
    apply_with_retry configure <<< ""
    test "$attempts" = 2
    attempts=0
    rc=0
    apply_with_retry configure <<< n || rc=$?
    test "$rc" = 3
    test "$attempts" = 1
    apply_once() { return 1; }
    rc=0
    apply_with_retry configure <<< R || rc=$?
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
