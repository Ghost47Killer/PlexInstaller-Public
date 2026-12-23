#!/usr/bin/env bash
# Optional host-only nftables firewall. Setup activates rules only after interactive confirmation.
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
            REPAIR) color=33;;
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

CONF=/etc/plex-firewall.conf
CMD=/usr/local/sbin/plex-firewall
DIR=/etc/plexinstaller
RULES=$DIR/firewall.nft
SERVICE=plexinstaller-firewall.service
UNIT=/etc/systemd/system/$SERVICE
TABLE=plexinstaller
BACKUP_ROOT=/root/plex-nas-backups
UNINSTALL_LOCK=/run/lock/plexinstaller-firewall.lock

die() { echo "ERROR: $*" >&2; return 1; }
usage() {
    cat <<'HELP'
Plex firewall manager
  sudo bash firewall.sh setup            Install manager and open configuration in an interactive terminal
  sudo plex-firewall configure           Guided IP setup, review and apply with rollback
  sudo bash firewall.sh setup --no-configure  Update manager without changing active rules
  sudo bash firewall.sh uninstall        Remove managed firewall and retain a backup
  sudo plex-firewall edit                Open advanced configuration editor
  sudo plex-firewall preview             Validate and display the rules
  sudo plex-firewall apply               Apply with timed rollback and confirmation
  sudo plex-firewall repair              Restore confirmed policy (never enable a disabled firewall)
  sudo plex-firewall status              Display active managed rules
  sudo plex-firewall recover             Restore an interrupted firewall transaction
  sudo plex-firewall disable             Disable only the managed firewall
  Configuration: /etc/plex-firewall.conf
HELP
}
require_host() {
    [[ $EUID == 0 ]] || { die "Run using sudo."; return 1; }
    grep -qx 'ID=debian' /etc/os-release || { die "Debian is required."; return 1; }
    [[ "$(ps -p 1 -o comm=)" == systemd ]] || { die "Run on a booted systemd VM."; return 1; }
}
dependencies() {
    local pkg cmd
    local -a missing=() damaged=()
    local -A commands=([nftables]=nft [python3]=python3 [nano]=nano [iproute2]=ip)
    for pkg in nftables python3 nano iproute2; do
        cmd="${commands[$pkg]}"
        if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || true)" != installed ]]; then missing+=("$pkg")
        elif ! command -v "$cmd" >/dev/null; then damaged+=("$pkg"); fi
    done
    if (( ${#missing[@]} || ${#damaged[@]} )); then
        apt-get update
        if (( ${#missing[@]} )); then apt-get install -y --no-install-recommends "${missing[@]}"; for pkg in "${missing[@]}"; do status_line RESTORED " Firewall dependency: $pkg"; done; fi
        if (( ${#damaged[@]} )); then apt-get install -y --reinstall --no-install-recommends "${damaged[@]}"; for pkg in "${damaged[@]}"; do status_line RESTORED " Firewall dependency files: $pkg"; done; fi
    fi
    command -v nft >/dev/null && command -v python3 >/dev/null && command -v nano >/dev/null && command -v ip >/dev/null
}
safe_config() {
    [[ -f "$CONF" && ! -L "$CONF" && "$(stat -c %u "$CONF")" = 0 ]] || { die "Expected a regular root-owned $CONF."; return 1; }
    [[ -z "$(find "$CONF" -maxdepth 0 -perm /022 -print)" ]] || { die "$CONF must not be writable by other users."; return 1; }
}
render_rules() {
    python3 - "$1" "${SSH_CONNECTION:-}" "${2:-render}" <<'PY'
import ipaddress, sys
from pathlib import Path
try:
    shared, plex, ssh, port = [], [], [], 22
    extra = []
    port_seen = False
    for no, raw in enumerate(Path(sys.argv[1]).read_text().splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        key, sep, value = line.partition("=")
        key, value = key.strip(), value.strip()
        if not sep:
            raise ValueError(f"line {no}: expected KEY=value")
        if key == "SSH_PORT":
            if port_seen or not value.isdecimal() or not 0 <= int(value) <= 65535:
                raise ValueError(f"line {no}: one SSH_PORT from 0 to 65535 required")
            port, port_seen = int(value), True
        elif key in ("ALLOW", "PLEX_ALLOW", "SSH_ALLOW"):
            net = ipaddress.ip_network(value, strict=False)
            if net.prefixlen == 0:
                raise ValueError(f"line {no}: unrestricted /0 allowlists are not permitted")
            {"ALLOW": shared, "PLEX_ALLOW": plex, "SSH_ALLOW": ssh}[key].append(net)
        elif key in ("ALLOW_TCP", "ALLOW_UDP"):
            fields = value.split()
            if len(fields) != 2 or not fields[1].isdecimal() or not 1 <= int(fields[1]) <= 65535:
                raise ValueError(f"line {no}: expected IP/CIDR and one port (1-65535)")
            net = ipaddress.ip_network(fields[0], strict=False)
            if net.prefixlen == 0:
                raise ValueError(f"line {no}: unrestricted /0 allowlists are not permitted")
            extra.append((key[6:].lower(), net, int(fields[1])))
        else:
            raise ValueError(f"line {no}: unknown setting {key}")
    if not port and ssh:
        raise ValueError("Remove legacy SSH_ALLOW entries when SSH_PORT=0")
    # Shared ALLOW entries grant only Plex and the configured SSH listener.
    # Legacy service-specific entries retain their existing narrower scope.
    plex += shared
    if port:
        ssh += shared
    empty_standard = not (plex or ssh)
    if not plex and not (sys.argv[3] == "validate" and empty_standard):
        raise ValueError("Add at least one ALLOW or PLEX_ALLOW address or CIDR")
    if port and not ssh and not (sys.argv[3] == "validate" and empty_standard):
        raise ValueError("Add ALLOW or SSH_ALLOW addresses, or set SSH_PORT=0 for console-only use")
    if port == 32400:
        raise ValueError("The SSH port must differ from the Plex port")
    if sys.argv[3] == "validate":
        sys.exit(0)
    if sys.argv[2]:
        fields = sys.argv[2].split()
        if len(fields) != 4:
            raise ValueError("Cannot validate current SSH session")
        peer = ipaddress.ip_address(fields[0])
        if not (port == int(fields[3]) and any(peer.version == n.version and peer in n for n in ssh)) and not any(proto == "tcp" and listener == int(fields[3]) and peer.version == net.version and peer in net for proto, net, listener in extra):
            raise ValueError("Current SSH connection is not covered by the allowlist and SSH port")
    print("""table inet plexinstaller {
    chain input {
        type filter hook input priority filter; policy drop;
        iifname "lo" accept
        ct state invalid drop
        ct state established,related accept
        ip protocol icmp accept
        meta l4proto ipv6-icmp accept
        udp sport 67 udp dport 68 accept
        ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept""")
    for nets, listener in ((plex, 32400), (ssh, port)):
        for family, label in ((4, "ip"), (6, "ip6")):
            normalized = sorted({str(n) for n in nets if n.version == family})
            if normalized:
                print(f"        {label} saddr {{ {', '.join(normalized)} }} tcp dport {listener} accept")
    for proto, listener in sorted({(proto, listener) for proto, _, listener in extra}):
        for family, label in ((4, "ip"), (6, "ip6")):
            normalized = sorted({str(n) for p, n, l in extra if p == proto and l == listener and n.version == family})
            if normalized:
                print(f"        {label} saddr {{ {', '.join(normalized)} }} {proto} dport {listener} accept")
    print("    }\n}")
except (ValueError, OSError) as exc:
    print(f"Invalid firewall configuration: {exc}", file=sys.stderr)
    sys.exit(1)
PY
}
# Only recognize the exact managed table/chain grammar. The live mode allows
# drift among recognized rules (including missing essential rules), never
# an unknown expression or additional table/chain. Normalize nft numeric
# and symbolic presentation without treating an actual policy change as equal.
firewall_rule_fingerprint() {
    python3 - "$1" "${2:-strict}" "${SSH_CONNECTION:-}" <<'PYRULES'
import ipaddress, json, re, sys
from pathlib import Path
BASE = ['iifname "lo" accept', 'ct state invalid drop', 'ct state established,related accept',
        'ip protocol icmp accept', 'meta l4proto ipv6-icmp accept',
        'udp sport 67 udp dport 68 accept', 'ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept']
def canonical(line):
    return " ".join(line.split()).rstrip(";")
def essential(row):
    row = row.replace("iifname lo ", 'iifname "lo" ')
    state = re.fullmatch(r"ct state ([\w{},\s]+) (drop|accept)", row)
    if state:
        values, verdict = state.groups()
        mask = 0
        for value in values.strip("{} ").split(","):
            value = value.strip().lower()
            names = {"invalid":1, "established":2, "related":4, "new":8, "untracked":64}
            try: mask |= names[value] if value in names else int(value, 0)
            except ValueError: return row
        if mask == 1 and verdict == "drop": return BASE[1]
        if mask == 6 and verdict == "accept": return BASE[2]
    row = re.sub(r"^ip protocol (?:1|icmp) accept$", BASE[3], row)
    row = re.sub(r"^meta l4proto (?:58|ipv6-icmp|icmpv6|icmp6) accept$", BASE[4], row)
    for named, numeric in (("bootps", "67"), ("bootpc", "68"), ("dhcpv6-client", "546"), ("dhcpv6-server", "547")):
        row = re.sub(r"(?<=port )"+named+r"(?= )", numeric, row)
    return row
try:
    strict = sys.argv[2] != "live"
    rows = [canonical(x) for x in Path(sys.argv[1]).read_text().splitlines() if x.strip()]
    if len(rows) < 5 or rows[:2] != ["table inet plexinstaller {", "chain input {"] or rows[-2:] != ["}", "}"]:
        raise ValueError("unexpected table or chain")
    policy = re.fullmatch(r"type filter hook input priority (?:filter|0); policy (drop|accept)", rows[2])
    if not policy:
        raise ValueError("unexpected input chain hook or priority")
    policy = policy.group(1)
    access, base, sequence = {}, [], []
    for original in rows[3:-2]:
        row = essential(original)
        if row in BASE:
            base.append(row)
            sequence.append(row)
            continue
        m = re.fullmatch(r"(ip6?) saddr (\{[^}]+\}|\S+) (tcp|udp) dport ([0-9]+) accept", row)
        if not m:
            raise ValueError("unexpected managed rule")
        sequence.append("access")
        family, source, proto, port = m.groups()
        port = int(port)
        if not 1 <= port <= 65535:
            raise ValueError("invalid destination port")
        nets = access.setdefault((family, proto, port), [])
        for value in source.strip("{} ").split(","):
            value = value.strip()
            if "-" in value:
                first, last = (ipaddress.ip_address(x) for x in value.split("-",1))
                incoming = list(ipaddress.summarize_address_range(first,last))
            else:
                incoming = [ipaddress.ip_network(value, strict=False)]
            for net in incoming:
                if net.version != (6 if family=="ip6" else 4) or net.prefixlen == 0:
                    raise ValueError("invalid source network")
                nets.append(net)
    essential_order = sequence[:len(BASE)] == BASE and base == BASE
    if strict and (not essential_order or policy != "drop"):
        raise ValueError("missing or changed essential rules")
    if strict and not any(proto=="tcp" and port==32400 for _,proto,port in access):
        raise ValueError("no confirmed Plex access")
    if sys.argv[2] == "check-ssh" and sys.argv[3]:
        fields = sys.argv[3].split()
        if len(fields) != 4:
            raise ValueError("Cannot validate current SSH session")
        peer, listener = ipaddress.ip_address(fields[0]), int(fields[3])
        nets = access.get(("ip6" if peer.version == 6 else "ip", "tcp", listener), [])
        if not any(peer in n for n in nets):
            raise ValueError("Current SSH connection is not covered by confirmed rules")
    print(json.dumps([policy, essential_order, [[list(k), [str(n) for n in ipaddress.collapse_addresses(v)]] for k,v in sorted(access.items())]]))
except (OSError, ValueError, TypeError) as exc:
    print(f"Firewall rules failed policy validation: {exc}", file=sys.stderr)
    sys.exit(1)
PYRULES
}
check_other_firewall() {
    local svc state tool
    for svc in nftables.service ufw.service firewalld.service; do
        if systemctl is-active --quiet "$svc"; then die "$svc is active; integrate rules with the existing firewall instead."; return 1; fi
        state=$(systemctl is-enabled "$svc" 2>/dev/null || true)
        if [[ "$state" == enabled* ]]; then die "$svc is enabled; review it before using this manager."; return 1; fi
    done
    nft -j list ruleset | python3 -c 'import json,sys; data=json.load(sys.stdin); bad=[x["table"] for x in data["nftables"] if "table" in x and (x["table"]["family"],x["table"]["name"]) != ("inet","plexinstaller")]; sys.exit("Existing nftables tables detected; no rules changed.") if bad else None' || return 1
    for tool in iptables-legacy-save ip6tables-legacy-save; do
        if command -v "$tool" >/dev/null; then
            local legacy
            legacy=$("$tool") || return 1
            if grep -Eq '^-A |^:[^ ]+ (DROP|REJECT) ' <<<"$legacy"; then die "Existing legacy firewall rules detected."; return 1; fi
        fi
    done
}
interactive_session() { [[ -t 0 && -t 1 ]]; }
suggest_allowlist() {
    # Keep the Python program on stdin and the operator's responses on fd 3.
    python3 - "$CONF" "${SSH_CONNECTION:-}" "${1:-append}" 3<&0 <<'PY'
import ipaddress, json, os, subprocess, sys, tempfile
from pathlib import Path

conf = Path(sys.argv[1])
original = conf.read_text()
lines = original.splitlines()
allowed = {"ALLOW": [], "PLEX_ALLOW": [], "SSH_ALLOW": []}
port, port_index = 22, None
try:
    for index, line in enumerate(lines):
        key, sep, value = line.split("#", 1)[0].partition("=")
        if not sep:
            continue
        key, value = key.strip(), value.strip()
        if key in allowed:
            allowed[key].append(ipaddress.ip_network(value, strict=False))
        elif key == "SSH_PORT":
            if port_index is not None or not value.isdecimal() or not 0 <= int(value) <= 65535:
                raise ValueError("Invalid SSH_PORT")
            port, port_index = int(value), index
except ValueError:
    print("Existing configuration needs manual correction. Run: sudo plex-firewall edit")
    sys.exit(1)

replace_mode = sys.argv[3] == "replace"
saved = {key: list(nets) for key, nets in allowed.items()}
saved_ipv4 = set()
if replace_mode:
    # Rebuild the standard IPv4 allowlist from explicitly selected entries.
    # Preserve the SSH port, comments, IPv6/manual custom-port rules.
    retained = []
    for line in lines:
        key, sep, value = line.split("#", 1)[0].partition("=")
        if sep and key.strip() in allowed:
            net = ipaddress.ip_network(value.strip(), strict=False)
            if net.version == 4:
                saved_ipv4.add(net)
                continue
        retained.append(line)
    lines = retained
    allowed = {key: [n for n in nets if n.version != 4] for key, nets in allowed.items()}
    port_index = next((i for i, line in enumerate(lines) if line.split("#",1)[0].partition("=")[0].strip()=="SSH_PORT"), None)

def read_response(prompt):
    if responses.isatty():
        # Python's program uses stdin for its source; its tty responses are on
        # fd 3. Bash Readline handles both erase keys and cursor editing.
        sys.stdout.flush()
        result = subprocess.run(
            ["bash", "-c", 'IFS= read -e -r -p "$1" value || exit 1; printf "%s\\n" "$value"', "firewall-prompt", prompt],
            stdin=responses, stdout=subprocess.PIPE, text=True,
        )
        if result.returncode != 0:
            raise EOFError
        return result.stdout.rstrip("\n")
    print(prompt, end="", flush=True)
    answer = responses.readline()
    if answer == "":
        raise EOFError
    return answer.rstrip("\n")

def ask(question, default=False):
    prompt = question + (" [Y/n] " if default else " [y/N] ")
    while True:
        answer = read_response(prompt).strip().casefold()
        if answer in {"y", "yes"}:
            return True
        if answer in {"n", "no"}:
            return False
        if answer == "":
            return default
        print("Please enter Y or N.")

def covered(key, net):
    # Existing per-service entries are respected; adding a shared entry
    # requires approval if either necessary service is not already covered.
    return any(net.version == n.version and net.subnet_of(n) for n in allowed[key] + allowed["ALLOW"])

def shared_covered(net):
    return covered("PLEX_ALLOW", net) and (not port or covered("SSH_ALLOW", net))

def add_address(net):
    if shared_covered(net):
        print(f"{net} already allowed.")
        return
    lines.append(f"ALLOW={net}")
    allowed["ALLOW"].append(net)
    print(f"Added {net}.")

def set_ssh_port(detected):
    global port, port_index
    if detected != port:
        print(f"Automatically using detected SSH TCP port {detected} (previous firewall port {port}).")
        print("Only the firewall rule is updated; SSH server settings are unchanged.")
        port = detected
        if port_index is None:
            port_index = len(lines)
            lines.append(f"SSH_PORT={port}")
        else:
            lines[port_index] = f"SSH_PORT={port}"
    else:
        print(f"Using detected SSH TCP port {port}.")

def local_ssh_port():
    # On a local console, use a single actual sshd listener if unambiguous.
    try:
        output = subprocess.check_output(["ss", "-H", "-ltnp"], text=True, timeout=5, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        return None
    ports = set()
    for line in output.splitlines():
        fields = line.split(None, 5)
        if len(fields) < 6 or '"sshd"' not in fields[5]:
            continue
        value = fields[3].rsplit(":", 1)[-1]
        if value.isdecimal() and 1 <= int(value) <= 65535 and int(value) != 32400:
            ports.add(int(value))
    return next(iter(ports)) if len(ports) == 1 else None

def offer(net, default=False):
    if shared_covered(net):
        print(f"{net} already allowed.")
    else:
        label = "IP" if net.prefixlen == net.max_prefixlen else "network"
        if ask(f"Allow access from this {label} ({net})?", default):
            add_address(net)

try:
    with os.fdopen(3) as responses:
        ssh = sys.argv[2].split()
        candidates = []
        print("\nFIREWALL SETUP")
        print("==================================================")
        print("Approved IPs and networks can access Plex TCP 32400 and the configured SSH port only.")
        print("SSH remains enabled for approved addresses unless SSH_PORT=0 was deliberately set in advanced configuration from the VM console.")
        print("If no address is approved, the firewall will not apply incomplete access rules.")
        if replace_mode:
            print("Rebuilding the IPv4 allowlist: approve the addresses you want to keep.")
            print("A broader approved network also permits every IP inside it.")
            print("Existing IPv6 and advanced custom-port rules are preserved. Approved legacy IPv4 entries use shared Plex/SSH access.")
        if ssh:
            try:
                if len(ssh) != 4:
                    raise ValueError("Invalid SSH_CONNECTION")
                peer = ipaddress.ip_address(ssh[0])
                ssh_port = int(ssh[3])
                if not 1 <= ssh_port <= 65535 or ssh_port == 32400:
                    raise ValueError("Invalid SSH listener port")
                net = ipaddress.ip_network(str(peer), strict=False)
                print(f"Detected SSH client: {peer} (server port {ssh_port})")
                set_ssh_port(ssh_port)
                candidates.append(("Current SSH client", net, True))
            except ValueError:
                print("Could not validate the SSH client; enter the address manually.")
        else:
            print("No SSH client IP detected (console or missing SSH metadata).")
            if port:
                detected = local_ssh_port()
                if detected is not None:
                    set_ssh_port(detected)
                else:
                    print(f"No single SSH listener could be verified; retaining configured SSH port {port}.")
            else:
                print("Console-only configuration retained; SSH allowance remains disabled.")
        print(f"Allowed service ports: Plex TCP 32400" + (f", SSH TCP {port}" if port else "; SSH disabled"))

        try:
            raw = subprocess.check_output(["ip", "-j", "address", "show", "up", "scope", "global"], text=True, timeout=10)
            interfaces = json.loads(raw)
        except (OSError, ValueError, subprocess.SubprocessError):
            interfaces = []
            print("Could not detect IPv4 interface networks; enter them manually.")
        seen = {net for _, net, _ in candidates}
        for interface in interfaces:
            name = interface.get("ifname", "")
            if name == "lo":
                continue
            for addr in interface.get("addr_info", []):
                if addr.get("scope") != "global":
                    continue
                try:
                    local = ipaddress.ip_interface(f"{addr['local']}/{addr['prefixlen']}")
                except (KeyError, ValueError):
                    continue
                net = local.network
                if local.version != 4 or net.prefixlen == 0 or local.ip.is_loopback or local.ip.is_link_local or local.ip.is_multicast or local.ip.is_unspecified or net in seen:
                    continue
                seen.add(net)
                candidates.append((f"{name} ({local})", net, True))
        if replace_mode:
            for net in sorted(saved_ipv4, key=lambda n: (int(n.network_address),n.prefixlen)):
                if net not in seen:
                    candidates.append(("Previously saved address", net, True))
                    seen.add(net)
        print("\nDETECTED & SAVED IP ADDRESSES / NETWORKS" if replace_mode else "\nDETECTED IP ADDRESSES & NETWORKS")
        print("--------------------------------------------------")
        pending = []
        for label, net, default in candidates:
            if replace_mode:
                state = "previously allowed" if any(net.version == old.version and net.subnet_of(old) for old in saved_ipv4) else "new"
                pending.append((label, net, default))
            else:
                state = "already allowed" if shared_covered(net) else "new"
                if not shared_covered(net):
                    pending.append((label, net, default))
            print(f"  {label:<26} {str(net):<18} [{state}]")
        if not candidates:
            print("  No automatic suggestions. Add your IPs manually below.")
        elif pending:
            print("Only approve IPs and networks you trust.")
            prompt = "Allow all IPs and networks listed above?" if replace_mode else "Allow all new IPs and networks listed above?"
            if ask(prompt, True):
                for _, net, _ in pending:
                    add_address(net)
            else:
                for _, net, default in pending:
                    offer(net, default)
        while ask("Add another allowed IP or CIDR?"):
            value = read_response("IP/CIDR: ")
            try:
                net = ipaddress.ip_network(value.strip(), strict=False)
                if net.prefixlen == 0:
                    raise ValueError
            except ValueError:
                print("Invalid or unrestricted network; try again.")
                continue
            add_address(net)
        if replace_mode and not any(n.version == 4 for n in allowed["ALLOW"]) and not any(n.version == 6 for n in allowed["ALLOW"] + allowed["PLEX_ALLOW"]):
            print("No standard addresses approved. Existing saved configuration and live rules remain unchanged.")
            sys.exit(3)
        if ssh and len(ssh) == 4:
            try:
                peer_net = ipaddress.ip_network(ssh[0], strict=False)
                if port != int(ssh[3]) or not covered("SSH_ALLOW", peer_net):
                    print("Warning: current SSH connection is not included. Correct the allowlist before applying.")
            except ValueError:
                pass
except EOFError:
    print("\nInput ended; no suggested changes saved.")
    sys.exit(1)

updated = "\n".join(lines) + "\n"
if updated != original:
    if conf.read_text() != original:
        print("Configuration changed during wizard; no suggested changes saved.", file=sys.stderr)
        sys.exit(1)
    fd, tmp = tempfile.mkstemp(prefix=".plex-firewall-", dir=conf.parent)
    try:
        with os.fdopen(fd, "w") as output:
            output.write(updated)
        os.replace(tmp, conf)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
PY
}

summarize_firewall_access() {
    python3 -c '
import re, sys
raw=sys.stdin.read()
entries={}
rx=re.compile(r"^\s*(?:ip|ip6)\s+saddr\s+(\{[^}]+\}|\S+)\s+(tcp|udp)\s+dport\s+(\{[^}]+\}|\S+)(?:\s+counter\s+packets\s+\d+\s+bytes\s+\d+)?\s+accept\s*$")
for line in raw.splitlines():
    m=rx.match(line)
    if not m:
        continue
    sources=[s.strip() for s in m.group(1).strip("{} ").split(",")]
    ports=[p.strip() for p in m.group(3).strip("{} ").split(",")]
    for source in sources:
        entries.setdefault(source,set()).update(f"{m.group(2).upper()} {p}" for p in ports)
if entries:
    print("  {:<28} {}".format("IP / NETWORK", "ALLOWED PORTS"))
    for source, ports in sorted(entries.items()):
        port_text=", ".join(sorted(ports))
        print(f"  {source:<28} {port_text}")
    print("\n  Essential DHCP, ICMP and established connections are allowed.")
    if any("saddr" in line and "dport" in line and "accept" in line and not rx.match(line) and "udp sport" not in line for line in raw.splitlines()):
        print("  Additional live rule detail:\n"+raw)
else:
    print("  Rule detail:\n"+raw)
'
}
show_active_access() {
    require_host || return 1
    local live
    printf '\n%s\n%s\n' 'CURRENT ACTIVE FIREWALL ACCESS' '=================================================='
    if live=$(nft -n list table inet "$TABLE" 2>/dev/null); then
        status_line ON " Managed firewall is active."
        printf '%s\n' "$live" | summarize_firewall_access
    elif nft -n list ruleset >/dev/null 2>&1; then
        status_line OFF " No managed firewall rules are active."
    else
        die "Could not inspect the live firewall; no modification attempted."
        return 1
    fi
    if [[ -f "$CONF" && ! -L "$CONF" ]]; then
        printf '\n%s\n%s\n' 'SAVED ACCESS LIST (may include unapplied changes)' '--------------------------------------------------'
        awk -F= '
            {
                key=$1; sub(/^[[:space:]]+/, "", key); sub(/[[:space:]]+$/, "", key)
                value=substr($0,index($0,"=")+1); sub(/#.*/, "", value)
                sub(/^[[:space:]]+/, "", value); sub(/[[:space:]]+$/, "", value)
                if (key=="ALLOW" && value!="") print "  " value
                else if (key=="PLEX_ALLOW" && value!="") print "  " value " (Plex only; advanced)"
                else if (key=="SSH_ALLOW" && value!="") print "  " value " (SSH only; advanced)"
                else if (key=="ALLOW_TCP" && value!="") print "  " value " (additional TCP access)"
                else if (key=="ALLOW_UDP" && value!="") print "  " value " (additional UDP access)"
            }
        ' "$CONF"
    fi
    echo
}
confirm_modify_firewall() {
    local answer
    read -e -r -p 'Modify existing firewall rules? [Y/n] ' answer || return 1
    [[ -z "$answer" || "${answer,,}" == y || "${answer,,}" == yes ]]
}

prepare_allowlist() {
    require_host || return 1
    safe_config || return 1
    interactive_session || { die "Configure requires an interactive terminal."; return 1; }
    suggest_allowlist "${1:-append}" || return $?
    safe_config || return 1
    if ! render_rules "$CONF" >/dev/null; then
        echo "No firewall rules changed. Run configure again or use sudo plex-firewall edit." >&2
        return 1
    fi
}
retry_firewall_choice() {
    local answer
    while read -e -r -p 'Retry firewall configuration? [Y/n] ' answer; do
        case "${answer,,}" in
            ''|y|yes) return 0;;
            n|no) return 1;;
            *) echo "Please enter Y or N.";;
        esac
    done
    return 1
}
apply_once() {
    # Run in a separate shell to preserve fail-fast behavior when status is captured.
    bash "${BASH_SOURCE[0]}" apply-once "$@"
}
apply_with_retry() {
    local mode="$1" rc proposal="${2:-}" baseline="${3:-}"
    while true; do
        if apply_once "$proposal" "$baseline"; then return 0; else rc=$?; fi
        (( rc == 4 )) || return "$rc"
        if ! retry_firewall_choice; then
            echo "Firewall setup skipped. Previous live rules remain in place."
            return 3
        fi
        if [[ "$mode" == configure ]]; then
            cp -p "$CONF" "$baseline" || return 1
            cp -p "$baseline" "$proposal" || return 1
            ( CONF="$proposal"; prepare_allowlist replace ) || return $?
        fi
    done
}
configure_rules() (
    local mode=append stage
    require_host
    safe_config
    [[ -d "$DIR" && ! -L "$DIR" ]] || { die "Run firewall.sh setup first."; return 1; }
    # Recover any interrupted transaction before showing the saved/active state.
    (
        exec 9>"$UNINSTALL_LOCK"
        flock -n 9 || { die "Another firewall change is running."; return 1; }
        recover_transaction
    )
    # A guided proposal is never written to the confirmed configuration before KEEP.
    stage=$(mktemp -d "$DIR/.firewall-proposal-XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    if [[ "${1:-}" == --reviewed ]]; then
        mode=replace
    elif [[ "${1:-}" == --review || -f "$RULES" ]]; then
        show_active_access
        confirm_modify_firewall || { echo "Firewall rules unchanged."; return 3; }
        mode=replace
    fi
    cp -p "$CONF" "$stage/baseline"
    cp -p "$stage/baseline" "$stage/proposal"
    ( CONF="$stage/proposal"; prepare_allowlist "$mode" ) || return $?
    apply_with_retry configure "$stage/proposal" "$stage/baseline"
)
edit_config() (
    require_host
    safe_config
    interactive_session || { die "Editing requires an interactive terminal."; return 1; }
    exec 9>"$UNINSTALL_LOCK"
    flock -n 9 || { die "Another firewall change is running."; return 1; }
    recover_transaction || return $?
    nano "$CONF"
    safe_config
)
configure_after_setup() {
    if interactive_session; then
        echo "Opening firewall allowlist configuration."
        # A separate invocation retains fail-fast semantics inside the applying
        # command; an optional firewall failure must not undo Plex installation.
        local rc=0
        if [[ "${1:-}" == --reconfigure ]]; then "$CMD" configure --reviewed || rc=$?
        else "$CMD" configure || rc=$?; fi
        case "$rc" in
            0) echo "Firewall configuration finished.";;
            3) echo "Firewall configuration skipped; previous live rules retained.";;
            *) echo "Firewall configuration did not complete. Review the output; configure later: sudo plex-firewall configure" >&2; return "$rc";;
        esac
    else
        echo "Configure later: sudo plex-firewall configure"
    fi
}

setup() (
    require_host
    exec 9>"$UNINSTALL_LOCK"
    flock -n 9 || { die "Another firewall change is running."; return 1; }
    recover_transaction
    local manager_result=RESTORED unit_result=RESTORED config_result=CREATED
    if [[ "${1:-}" == --reconfigure ]]; then
        interactive_session || { echo "Interactive reconfiguration skipped."; return 0; }
        show_active_access || return $?
        confirm_modify_firewall || { echo "Firewall rules unchanged."; return 0; }
    fi
    dependencies
    [[ ! -L "$CONF" && ! -L "$DIR" && ! -L "$CMD" && ! -L "$UNIT" ]] || { die "Unexpected symlink in firewall installation path."; return 1; }
    if [[ -e "$CMD" ]] && ! grep -Fq "Optional host-only nftables firewall" "$CMD"; then die "An unrelated command exists at $CMD."; return 1; fi
    if [[ -e "$UNIT" ]] && ! grep -Fxq "ExecStart=/usr/local/sbin/plex-firewall boot" "$UNIT"; then die "Unrelated unit already exists."; return 1; fi
    if [[ -f "$CMD" ]]; then
        if cmp -s "${BASH_SOURCE[0]}" "$CMD" && [[ -x "$CMD" ]]; then manager_result=UNCHANGED; else manager_result=UPDATED; fi
    fi
    if [[ -f "$UNIT" ]]; then unit_result=UNCHANGED; fi
    if [[ -f "$CONF" ]]; then config_result=PRESERVED; fi
    install -d -m 700 "$DIR"
    if [[ ! -e "$CONF" ]]; then
        cat > "$CONF" <<'CONFIG'
# PlexInstaller firewall — edit with sudo nano /etc/plex-firewall.conf
# One IP address or CIDR per line. Remove # and replace the examples.
# Allowed IPs/networks: Plex TCP 32400 and SSH on SSH_PORT.
# Repeat ALLOW for each approved address or network.
# ALLOW=192.0.2.0/24
# ALLOW=198.51.100.25/32

SSH_PORT=22
# SSH_PORT=0 disables the built-in SSH allowance (console-only).

# Optional additional ports (one IP/CIDR and one port per line):
# ALLOW_TCP=192.0.2.10/32 443
# ALLOW_UDP=192.0.2.10/32 123
CONFIG
        chmod 600 "$CONF"
    fi
    safe_config
    if [[ "$(readlink -f "${BASH_SOURCE[0]}")" != "$CMD" ]]; then install -m 755 "${BASH_SOURCE[0]}" "$CMD"; fi
    if [[ ! -e "$UNIT" ]]; then
        cat > "$UNIT" <<'UNIT'
[Unit]
Description=PlexInstaller managed host firewall
Wants=network-pre.target
Before=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/plex-firewall boot
ExecStop=/usr/local/sbin/plex-firewall deactivate

[Install]
WantedBy=multi-user.target
UNIT
        chmod 644 "$UNIT"
    elif ! grep -Fxq 'ExecStart=/usr/local/sbin/plex-firewall boot' "$UNIT"; then
        die "Existing unrelated $SERVICE; not replacing it."; return 1
    fi
    systemctl daemon-reload
    if [[ "${1:-}" == --no-configure ]]; then
        printf '\n%s\n%s\n' "FIREWALL CHANGE REPORT" "--------------------------------------------------"
        status_line "$manager_result" ' Firewall manager'
        status_line "$unit_result" ' Firewall service'
        status_line "$config_result" ' Firewall allowlist'
        status_line PRESERVED " Existing live and saved firewall rules"
    fi
    echo "Firewall manager installed; existing rules are unchanged."
    if [[ "${1:-}" == --no-configure ]]; then echo "Advanced controls: sudo plex-firewall edit | preview | apply"; fi
    flock -u 9
    if [[ "${1:-}" != --no-configure ]]; then configure_after_setup "${1:-}"; fi
)
deactivate() {
    [[ -f "$RULES" && -f "$UNIT" ]] || { die "No managed firewall configuration."; return 1; }
    if nft list table inet "$TABLE" >/dev/null 2>&1; then nft delete table inet "$TABLE"; fi
}
# Caller holds the change lock. Never discard restoration evidence on failure.
safe_firewall_directory() {
    [[ ! -e "$DIR" && ! -L "$DIR" ]] && return 0
    [[ -d "$DIR" && ! -L "$DIR" && "$(stat -c '%u:%a' -- "$DIR")" == 0:700 ]] ||
        { die "Unsafe firewall state directory; expected root-owned mode 700: $DIR"; return 1; }
}
safe_confirmed_rules() {
    [[ ! -e "$RULES" && ! -L "$RULES" ]] && return 0
    [[ -f "$RULES" && ! -L "$RULES" && "$(stat -c '%u:%a' -- "$RULES")" == 0:600 ]] ||
        { die "Unsafe confirmed firewall rules file: $RULES"; return 1; }
}
safe_firewall_journal() {
    local work="$1" file
    [[ -d "$work" && ! -L "$work" && "$(stat -c '%u:%a' -- "$work")" == 0:700 ]] || return 1
    for file in rollback.sh paths timer; do
        [[ -f "$work/$file" && ! -L "$work/$file" && "$(stat -c '%u:%a' -- "$work/$file")" == 0:600 ]] || return 1
    done
    local -a metadata=()
    mapfile -t metadata < "$work/paths"
    [[ "${#metadata[@]}" == 5 && "${metadata[0]}" == "$CONF" &&
       "${metadata[1]}" == "$RULES" && "${metadata[2]}" == "$SERVICE" &&
       ( "${metadata[3]}" == yes || "${metadata[3]}" == no ) &&
       ( "${metadata[4]}" == yes || "${metadata[4]}" == no ) ]]
}
recover_transaction() {
    local work="$DIR/.firewall-transaction" timer retired
    safe_firewall_directory || return 1
    [[ -e "$work" || -L "$work" ]] || return 0
    [[ -d "$work" && ! -L "$work" && "$(stat -c '%u:%a' -- "$work")" == 0:700 ]] || { die "Invalid firewall transaction journal: $work"; return 1; }
    if [[ -e "$work/armed" ]]; then
        safe_firewall_journal "$work" || { die "Unsafe rollback metadata; restoration evidence retained: $work"; return 1; }
        if ! bash "$work/rollback.sh" "$work" "${1:-}"; then
            die "Firewall recovery failed. Restoration evidence retained: $work"
            return 1
        fi
    fi
    if [[ -e "$work/timer" || -L "$work/timer" ]]; then
        [[ -f "$work/timer" && ! -L "$work/timer" && "$(stat -c '%u:%a' -- "$work/timer")" == 0:600 ]] || return 1
        timer=$(cat "$work/timer")
        [[ "$timer" =~ ^plexinstaller-firewall-rollback-[0-9a-f-]+$ ]] || return 1
        systemctl stop "$timer.timer" "$timer.service" >/dev/null 2>&1 || true
    fi
    # Retire the journal atomically before deleting its evidence, so a crash
    # during deletion cannot produce an incomplete active journal.
    retired="$DIR/.firewall-retired-$(cat /proc/sys/kernel/random/uuid)"
    mv -T "$work" "$retired" || return 1
    sync -f "$DIR" || return 1
    rm -rf -- "$retired"
}
boot() (
    require_host
    exec 9>"$UNINSTALL_LOCK"
    # During enable --now the applying process owns the lock and has already
    # loaded the temporary table. Do not recover its in-flight transaction.
    if ! flock -n 9; then
        nft list table inet "$TABLE" >/dev/null 2>&1
        return $?
    fi
    local work="$DIR/.firewall-transaction" previously_enabled=yes
    if [[ -e "$work/armed" && ! -e "$work/confirmed" ]]; then
        # A pending first install may have enabled the service just before a
        # crash. Restore the prior state; never boot the unconfirmed rules.
        previously_enabled=$(sed -n '4p' "$work/paths")
        recover_transaction --boot || return $?
        [[ "$previously_enabled" == yes ]] || return 0
    else
        recover_transaction || return $?
    fi
    safe_confirmed_rules || return 1
    [[ -f "$RULES" && ! -L "$RULES" ]] || { die "No confirmed firewall rules."; return 1; }
    check_other_firewall
    firewall_rule_fingerprint "$RULES" check-ssh >/dev/null || return 1
    # On a real boot/restart (not enable --now during a locked apply), reload
    # the confirmed file atomically. Do not mistake an existing drifted table
    # for the approved persisted policy.
    local boot_tx
    boot_tx=$(mktemp "$DIR/.firewall-boot.XXXXXXXX") || return 1
    trap 'rm -f -- "$boot_tx"' EXIT
    if nft list table inet "$TABLE" >/dev/null 2>&1; then
        printf 'delete table inet %s\n' "$TABLE" > "$boot_tx"
    fi
    cat "$RULES" >> "$boot_tx"
    nft --check -f "$boot_tx"
    nft -f "$boot_tx"
)
confirm_firewall_apply() {
    local answer
    read -e -r -p 'Apply these rules with a 120-second rollback timer? [Y/n] ' answer || return 1
    [[ -z "$answer" || "${answer,,}" == y || "${answer,,}" == yes ]]
}
apply_rules() (
    require_host
    safe_config
    [[ -f "$UNIT" && -x "$CMD" && -d "$DIR" && ! -L "$DIR" ]] || { die "Run firewall.sh setup first."; return 1; }
    exec 9>"$UNINSTALL_LOCK"
    flock -n 9 || { die "Another firewall change is running."; return 1; }
    recover_transaction
    safe_confirmed_rules
    check_other_firewall
    local work="$DIR/.firewall-transaction" timer armed=0 enabled_before=no active_before=no answer read_rc=0 rollback_reason=
    local proposal="${1:-}" baseline="${2:-}" repair="${3:-}" saved_fp live_fp
    if [[ "$repair" == confirmed ]]; then
        [[ -f "$RULES" ]] || { die "No confirmed firewall rules to repair."; return 1; }
        saved_fp=$(firewall_rule_fingerprint "$RULES" check-ssh) || return 1
        systemctl is-enabled --quiet "$SERVICE" || { echo "Firewall is disabled for startup; repair will not enable it."; return 3; }
    fi
    if [[ -n "$proposal" ]]; then
        [[ "$proposal" == "$DIR"/.firewall-proposal-*/proposal && "$baseline" == "${proposal%/proposal}/baseline" && -f "$proposal" && ! -L "$proposal" && -f "$baseline" && ! -L "$baseline" ]] ||
            { die "Invalid guided firewall proposal."; return 1; }
        cmp -s "$baseline" "$CONF" || { die "Firewall settings changed during review; configure again."; return 1; }
    fi
    mkdir -m 700 "$work"
    timer="plexinstaller-firewall-rollback-$(cat /proc/sys/kernel/random/uuid)"
    printf '%s
' "$timer" > "$work/timer"
    if systemctl is-enabled --quiet "$SERVICE"; then enabled_before=yes; fi
    if systemctl is-active --quiet "$SERVICE"; then active_before=yes; fi
    cleanup() {
        local rc=$?
        trap - EXIT INT TERM
        set +e
        flock -u 8 2>/dev/null || true
        if ! recover_transaction; then
            echo "ERROR: Firewall rollback failed. Use the VM console; restoration evidence is retained at $work." >&2
            rc=1
        elif (( armed )) && [[ -n "$rollback_reason" ]]; then
            printf '
%s
%s
' "$rollback_reason" "Previous firewall settings restored. No permanent firewall rules were saved."
        fi
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ "$repair" == confirmed ]]; then cp -p "$RULES" "$work/new.nft"; else render_rules "${proposal:-$CONF}" > "$work/new.nft"; fi
    printf '
%s
%s
' "PROPOSED FIREWALL ACCESS" "=================================================="
    summarize_firewall_access < "$work/new.nft"
    echo "  Other inbound connections are blocked. Outbound traffic remains available."
    if nft list table inet "$TABLE" > "$work/previous-live" 2>/dev/null; then
        [[ -f "$RULES" ]] || { die "An unrecognized table named $TABLE exists."; return 1; }
        if [[ "$repair" == confirmed ]]; then
            live_fp=$(firewall_rule_fingerprint "$work/previous-live" live) || { die "Unknown live firewall structure; manual review required."; return 1; }
            if [[ "$saved_fp" == "$live_fp" ]]; then
                if [[ "$active_before" == yes ]]; then
                    status_line UNCHANGED " Confirmed firewall is active and persistent."
                else
                    # No live policy change: boot observes the identical table
                    # under this lock, so just restore the already-enabled service.
                    systemctl start "$SERVICE" || return 1
                    status_line RESTORED " Firewall service; confirmed live rules unchanged."
                fi
                return 0
            fi
        fi
        printf 'delete table inet %s
' "$TABLE" > "$work/transaction.nft"
    else
        rm -f "$work/previous-live"
        : > "$work/transaction.nft"
    fi
    [[ ! -e "$RULES" ]] || cp -p "$RULES" "$work/previous-persistent"
    if [[ -n "$proposal" ]]; then cp -p "$CONF" "$work/previous-config"; cp -p "$proposal" "$work/proposed-config"; fi
    printf '%s
' "$CONF" "$RULES" "$SERVICE" "$enabled_before" "$active_before" > "$work/paths"
    cat "$work/new.nft" >> "$work/transaction.nft"
    nft --check -f "$work/transaction.nft"
    interactive_session || { die "Restoring live firewall rules requires an interactive console or SSH session."; return 1; }
    echo "Only incoming traffic is filtered. Open a second SSH session and test Plex after applying."
    confirm_firewall_apply || { echo "Firewall configuration declined; previous settings retained."; return 3; }
    cat > "$work/rollback.sh" <<'ROLLBACK'
#!/usr/bin/env bash
set -euo pipefail
w=$1
# Anchor operations to this directory even if it is retired. A stale timer
# must never act on a subsequent transaction that reuses the canonical path.
if ! cd "$w"; then [[ -n "${3:-}" ]] && exit 0; exit 1; fi
w=.
exec 8>"$w/lock"
flock 8
if [[ -n "${3:-}" ]] && [[ "$(cat "$w/timer" 2>/dev/null || true)" != "$3" ]]; then exit 0; fi
[[ ! -e "$w/confirmed" && ! -e "$w/rolled-back" ]] || exit 0
failed=0
record_failure() { echo "Rollback could not restore $1." >&2; failed=1; }
restore_file() {
    local backup="$1" destination="$2"
    if [[ -f "$backup" ]]; then
        install -m 600 "$backup" "$destination.rollback-new" &&
            mv -fT "$destination.rollback-new" "$destination" || return 1
    else
        rm -f -- "$destination" || return 1
    fi
    sync -f "$(dirname "$destination")"
}
if [[ -e "$w/persisting" ]]; then
    mapfile -t meta < "$w/paths"
    conf=${meta[0]}
    rules=${meta[1]}
    service=${meta[2]}
    # Restore each component even if another one fails. In particular, failure
    # to restore service state or a file must not prevent live-rule restoration.
    if [[ "${meta[3]}" == no ]]; then systemctl disable "$service" || record_failure "service enablement"; fi
    if [[ "${meta[4]}" == no && "${2:-}" != --boot ]] && systemctl is-active --quiet "$service"; then systemctl stop "$service" || record_failure "service activity"; fi
    restore_file "$w/previous-persistent" "$rules" || record_failure "saved rules"
    if [[ -f "$w/previous-config" ]]; then
        restore_file "$w/previous-config" "$conf" || record_failure "saved allowlist"
    fi
    rm -f -- "$rules.transaction-new" "$conf.transaction-new" || record_failure "temporary files"
fi
: > "$w/restore.nft"
if nft list table inet plexinstaller >/dev/null 2>&1; then echo 'delete table inet plexinstaller' > "$w/restore.nft"; fi
if [[ -f "$w/previous-live" ]]; then cat "$w/previous-live" >> "$w/restore.nft"; fi
if [[ -s "$w/restore.nft" ]]; then nft -f "$w/restore.nft" || record_failure "live rules"; fi
(( failed == 0 )) || exit 1
touch "$w/rolled-back"
sync -f "$w"
ROLLBACK
    sync -f "$work"
    touch "$work/armed"
    sync -f "$work"
    armed=1
    systemd-run --quiet --unit="$timer" --on-active=120s --timer-property=AccuracySec=1s /bin/bash "$work/rollback.sh" "$work" "" "$timer"
    exec 8>"$work/lock"
    flock 8
    [[ ! -e "$work/rolled-back" ]] || { die "Rollback already occurred; retry from console."; return 1; }
    nft -f "$work/transaction.nft"
    flock -u 8
    printf '
%s
%s
' "TEMPORARY FIREWALL ACTIVE" "=================================================="
    status_line ON " Rules applied immediately; rollback timer armed (120 seconds)."
    echo "  Test a NEW SSH connection and Plex access now."
    echo "  Do not confirm if either fails. Type KEEP within 90 seconds."
    read -e -r -t 90 -p 'Type KEEP to save the rules: ' answer || read_rc=$?
    if (( read_rc != 0 )) || [[ "${answer^^}" != KEEP ]]; then
        if (( read_rc > 128 )); then rollback_reason="No confirmation received before the timeout."
        else rollback_reason="No valid confirmation received."; fi
        return 4
    fi
    flock 8
    if [[ -e "$work/rolled-back" ]] || ! nft list table inet "$TABLE" >/dev/null 2>&1; then flock -u 8; die "Rollback already occurred; retry from console."; return 1; fi
    if [[ -n "$proposal" ]] && ! cmp -s "$baseline" "$CONF"; then
        die "Firewall settings changed during review; configure again."
        return 1
    fi
    touch "$work/persisting"
    sync -f "$work"
    if [[ "$repair" != confirmed ]]; then
        install -m 600 "$work/new.nft" "$RULES.transaction-new"
        mv -fT "$RULES.transaction-new" "$RULES"
    fi
    if [[ -n "$proposal" ]]; then
        install -m 600 "$work/proposed-config" "$CONF.transaction-new"
        mv -fT "$CONF.transaction-new" "$CONF"
        sync -f "$(dirname "$CONF")"
    fi
    # The unit recognizes the live table and does not duplicate rules.
    if ! systemctl enable --now "$SERVICE"; then flock -u 8; die "Could not persist the firewall."; return 1; fi
    sync -f "$DIR"
    touch "$work/confirmed"
    sync -f "$work"
    armed=0
    flock -u 8
    printf '
%s
%s
' "FIREWALL CONFIGURATION COMPLETE" "=================================================="
    status_line ON " Rules are active and saved for reboot."
    status_line OK " Managed firewall service enabled."
    echo "  Advanced settings: sudo plex-firewall edit"
)
uninstall_firewall() (
    require_host
    local path backup
    [[ -f "$CMD" && ! -L "$CMD" && -f "$UNIT" && ! -L "$UNIT" ]] ||
        { die "No complete managed firewall installation; nothing removed."; return 1; }
    grep -Fq "Optional host-only nftables firewall" "$CMD" &&
        grep -Fxq "ExecStart=/usr/local/sbin/plex-firewall boot" "$UNIT" ||
        { die "Unexpected firewall manager or unit; nothing removed."; return 1; }
    for path in "$CONF" "$CMD" "$UNIT" "$RULES"; do
        [[ ! -L "$path" && ! -d "$path" ]] || { die "Unexpected path $path; nothing removed."; return 1; }
    done
    exec 9>"$UNINSTALL_LOCK"
    flock -n 9 || { die "Firewall changes are in progress; retry later."; return 1; }
    recover_transaction
    if nft list table inet "$TABLE" >/dev/null 2>&1 && [[ ! -f "$RULES" ]]; then
        die "Unrecognized firewall table; no changes made."; return 1
    fi
    mkdir -p "$BACKUP_ROOT"
    chmod 700 "$BACKUP_ROOT"
    backup=$(mktemp -d "$BACKUP_ROOT/firewall-uninstall-XXXXXXXX")
    for path in "$CONF" "$CMD" "$UNIT" "$RULES"; do
        [[ ! -f "$path" ]] || cp -p -- "$path" "$backup/"
    done
    systemctl disable --now "$SERVICE"
    if nft list table inet "$TABLE" >/dev/null 2>&1; then nft delete table inet "$TABLE"; fi
    rm -f -- "$CONF" "$CMD" "$UNIT" "$RULES"
    systemctl daemon-reload
    echo "Managed firewall removed. Backup: $backup. No other firewall rules or packages removed."
)

main() {
    case "${1:-help}" in
        setup) [[ $# -le 2 && ( $# -eq 1 || "$2" == --no-configure || "$2" == --reconfigure ) ]] || { usage; return 2; }; setup "${2:-}";;
        uninstall) uninstall_firewall;;
        configure) configure_rules "${2:-}";;
        edit) edit_config;;
        preview) require_host; safe_config; render_rules "$CONF";;
        apply) apply_with_retry direct;;
        apply-once) apply_rules "${2:-}" "${3:-}" "${4:-}";;
        repair) apply_rules "" "" confirmed;;
        status) require_host; nft list table inet "$TABLE";;
        recover) ( require_host; exec 9>"$UNINSTALL_LOCK"; flock -n 9 || { die "Another firewall change is running."; return 1; }; recover_transaction; echo "Any interrupted firewall transaction has been restored." );;
        disable) ( require_host; exec 9>"$UNINSTALL_LOCK"; flock -n 9 || { die "Another firewall change is running."; return 1; }; recover_transaction; systemctl disable --now "$SERVICE"; deactivate; echo "Managed rules disabled; configuration retained." );;
        boot) boot;;
        deactivate) require_host; deactivate;;
        -h|--help|help) usage;;
        *) usage; return 2;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
