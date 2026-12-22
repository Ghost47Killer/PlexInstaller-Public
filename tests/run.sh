#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n install.sh
bash tests/recovery.sh
bash tests/installer.sh
bash tests/key.sh
bash tests/online.sh
bash tests/firewall.sh
