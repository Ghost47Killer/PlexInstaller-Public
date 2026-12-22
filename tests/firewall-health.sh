#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install-online.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -m 700 "$tmp/state"
FIREWALL_CONF="$tmp/config"
FIREWALL_RULES="$tmp/state/firewall.nft"
FIREWALL_JOURNAL="$tmp/state/.firewall-transaction"
FIREWALL_MANAGER="$tmp/manager"
FIREWALL_UNIT="$tmp/plexinstaller-firewall.service"
cp firewall.sh "$FIREWALL_MANAGER"
chmod 755 "$FIREWALL_MANAGER"
printf 'ExecStart=/usr/local/sbin/plex-firewall boot\n' > "$FIREWALL_UNIT"
stat() {
    if [[ "$*" == *'%u:%a'* ]]; then printf '0:%s\n' "$(command stat -c %a -- "${@: -1}")"
    elif [[ "$*" == *'%u'* ]]; then echo 0
    else command stat "$@"; fi
}
dpkg-query() { printf 'installed'; }
ip() { :; }
nano() { :; }
download_verified() { cp firewall.sh "$3"; }
MOCK_CONFLICT=no
verified_firewall_repair_preflight() { [[ "$MOCK_CONFLICT" == no ]]; }
MOCK_LIVE=yes MOCK_ENABLED=yes MOCK_ACTIVE=yes MOCK_KERNEL_OK=yes
systemctl() {
    case "$1" in
        is-active) [[ "$MOCK_ACTIVE" == yes ]];;
        is-enabled) [[ "$MOCK_ENABLED" == yes ]];;
        *) return 1;;
    esac
}
nft() {
    case "$*" in
        'list table inet plexinstaller') [[ "$MOCK_LIVE" == yes ]] && cat "$tmp/live";;
        'list ruleset') [[ "$MOCK_LIVE" != inaccessible ]];;
        '--check -f '*) [[ "$MOCK_KERNEL_OK" == yes ]];;
        *) return 1;;
    esac
}
good_config() { printf 'SSH_PORT=22\nALLOW=192.0.2.0/27\nALLOW=198.51.100.25/32\n' > "$FIREWALL_CONF"; }
good_rules() { SSH_CONNECTION= bash -c 'source ./firewall.sh; render_rules "$1"' _ "$FIREWALL_CONF" > "$FIREWALL_RULES"; }
check() { local expected="$1" rc=0; firewall_health > "$tmp/status" || rc=$?; [[ "$rc" == "$expected" ]] || { cat "$tmp/status"; printf 'Expected %s, got %s\n' "$expected" "$rc"; exit 1; }; }
good_config; good_rules; cp "$FIREWALL_RULES" "$tmp/live"
# Kernel presentation of equivalent hosts and priorities is not a drift.
sed -i -e 's/priority filter;/priority 0;/' -e 's/198\.51\.100\.25\/32/198.51.100.25/g' -e 's/established,related/{ related, established }/' "$tmp/live"
check 0
grep -Fq 'Live rules match confirmed rules' "$tmp/status"
# nft --numeric output can represent bit masks, protocol numbers, and
# service names differently across distro versions.
cp "$FIREWALL_RULES" "$tmp/live"
sed -i -e 's/ct state invalid drop/ct state 0x00000001 drop/' -e 's/ct state established,related accept/ct state 0x00000006 accept/' -e 's/ip protocol icmp/ip protocol 1/' -e 's/meta l4proto ipv6-icmp/meta l4proto 58/' "$tmp/live"
check 0
cp "$FIREWALL_RULES" "$tmp/live"
sed -i -e 's/ct state invalid drop/ct state 1 drop/' -e 's/ct state established,related accept/ct state { 4, 2 } accept/' -e 's/meta l4proto ipv6-icmp/meta l4proto icmpv6/' -e 's/udp sport 67 udp dport 68/udp sport bootps udp dport bootpc/' "$tmp/live"
check 0
printf 'BOGUS=invalid\n' > "$FIREWALL_CONF"
check 5
grep -Fq 'Saved firewall allowlist is invalid' "$tmp/status"
good_config; good_rules
printf 'invalid nftables input\n' > "$FIREWALL_RULES"
check 5
grep -Fq 'Confirmed firewall rules are malformed or unsafe' "$tmp/status"
good_rules; cp "$FIREWALL_RULES" "$tmp/live"
sed -i 's/192\.0\.2\.0\/27/192.0.2.0\/24/g' "$tmp/live"
check 4
grep -Fq 'Active firewall differs from confirmed rules' "$tmp/status"
cp "$FIREWALL_RULES" "$tmp/live"
MOCK_ENABLED=no
check 0
grep -Fq 'startup intentionally disabled' "$tmp/status"
MOCK_ENABLED=yes
MOCK_ACTIVE=no; check 4
grep -Fq 'Firewall service inactive' "$tmp/status"
MOCK_ACTIVE=yes
MOCK_LIVE=no; check 4
grep -Fq 'Enabled firewall has no active managed table' "$tmp/status"
MOCK_CONFLICT=yes; check 5
MOCK_CONFLICT=no; MOCK_LIVE=yes
# Missing recognized essential rules are repairable drift; unknown custom expressions are not.
sed -i '/ct state invalid drop/d' "$tmp/live"
check 4
grep -Fq 'Active firewall differs from confirmed rules' "$tmp/status"
cp "$FIREWALL_RULES" "$tmp/live"
sed -i '/ct state invalid drop/a\        tcp dport 9999 accept' "$tmp/live"
check 5
grep -Fq 'Unknown live firewall structure' "$tmp/status"
cp "$FIREWALL_RULES" "$tmp/live"
MOCK_KERNEL_OK=no
check 5
grep -Fq 'failed nftables kernel validation' "$tmp/status"
MOCK_KERNEL_OK=yes
printf 'ALLOW=203.0.113.10/32\n' >> "$FIREWALL_CONF"
check 0
grep -Fq 'unapplied changes' "$tmp/status"
mkdir "$FIREWALL_JOURNAL"; check 5
grep -Fq 'Interrupted firewall transaction' "$tmp/status"
rmdir "$FIREWALL_JOURNAL"
rm "$FIREWALL_RULES"; MOCK_ENABLED=no; MOCK_ACTIVE=no; MOCK_LIVE=no; printf 'SSH_PORT=22\n' > "$FIREWALL_CONF"
check 0
grep -Fq 'No confirmed firewall rules' "$tmp/status"
MOCK_LIVE=yes; check 5
MOCK_LIVE=inaccessible; check 5
grep -Fq 'Cannot inspect live nftables rules' "$tmp/status"
echo "PASS: firewall health validates configuration, confirmed and live rules, boot persistence, kernel syntax and pending journal; allows intentionally inactive firewall"
