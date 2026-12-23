#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n install.sh
bash tests/recovery.sh
bash tests/installer.sh
bash tests/key.sh
bash tests/apt-guard.sh
bash tests/online.sh
bash tests/firewall.sh
bash tests/firewall-health.sh

# Status labels are colored only in an interactive color-capable terminal.
for file in install.sh firewall.sh install-online.sh; do
    cmd="source ./$file; status_line OK ' ready'; status_line UNCHANGED ' same'; status_line UPDATED ' changed'; status_line PRESERVED ' kept'; status_line RESTORED ' fixed'; status_line REPAIR ' missing'; status_line REVIEW ' inspect'"
    plain=$(TERM=xterm bash -c "$cmd")
    [[ "$plain" == *'[OK] ready'* && "$plain" != *$'\033'* ]]
    colored=$(TERM=xterm NO_COLOR= script -qec "bash -c \"$cmd\"" /dev/null)
    for expected in $'\033[32m[OK]\033[0m' $'\033[37m[UNCHANGED]\033[0m' $'\033[36m[UPDATED]\033[0m' $'\033[94m[PRESERVED]\033[0m' $'\033[32m[RESTORED]\033[0m' $'\033[33m[REPAIR]\033[0m' $'\033[31m[REVIEW]\033[0m'; do
        [[ "$colored" == *"$expected"* ]]
    done
    no_color=$(TERM=xterm NO_COLOR=1 script -qec "bash -c \"$cmd\"" /dev/null)
    [[ "$no_color" == *'[UPDATED] changed'* && "$no_color" != *$'\033'* ]]
    dumb=$(TERM=dumb NO_COLOR= script -qec "bash -c \"$cmd\"" /dev/null)
    [[ "$dumb" == *'[UPDATED] changed'* && "$dumb" != *$'\033'* ]]
done
echo 'PASS: status colors, redirected output, NO_COLOR and dumb terminals'

(
    source ./install.sh
    paths=/etc/systemd/system/plexmediaserver.service.d/plex-nas.conf
    pre='{ path=/usr/local/sbin/plex-nas ; argv[]=/usr/local/sbin/plex-nas check ; ignore_errors=no ; }'
    systemctl() {
        case "$*" in
            *DropInPaths*) echo "$fixture_paths";;
            *ExecStartPre*) echo "$pre";;
            *) return 1;;
        esac
    }
    fixture_paths=$paths
    startup_guard_effective
    fixture_paths="$paths /etc/systemd/system/plexmediaserver.service.d/override.conf"
    if startup_guard_effective; then exit 1; fi
    fixture_paths=$paths
    pre=
    if startup_guard_effective; then exit 1; fi
)
echo 'PASS: missing effective gate and unexpected systemd overrides refused'
