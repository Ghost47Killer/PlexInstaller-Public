#!/usr/bin/env bash
# Real APT protocol, disposable package/database, fake dpkg. The hook must
# reject the unapproved Plex archive before any package operation is attempted.
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
STAGE="$tmp/stage"
mkdir -p "$STAGE" "$tmp"/{pkg/DEBIAN,empty,lists/partial,archives/partial,log,root}
PLEX_APPROVED_VERSION= PLEX_APPROVED_DIGEST=
dependency_present() { return 1; }
write_apt_guard
chmod 755 "$tmp/pkg" "$tmp/pkg/DEBIAN"
printf 'Package: plexmediaserver\nVersion: 1.0\nArchitecture: all\nMaintainer: Fixture <fixture@example.invalid>\nDescription: disposable audit package\n' > "$tmp/pkg/DEBIAN/control"
dpkg-deb --root-owner-group --build "$tmp/pkg" "$tmp/fixture.deb" >/dev/null
: > "$tmp/status"
cat > "$tmp/dpkg" <<'SCRIPT'
#!/bin/sh
case "$1" in
    --print-architecture) echo amd64; exit 0;;
    --print-foreign-architectures|--assert-multi-arch) exit 0;;
esac
echo "Unexpected attempted dpkg operation" >&2
exit 97
SCRIPT
chmod 700 "$tmp/dpkg"
cat > "$tmp/apt.conf" <<CONFIG
Dir::Etc::main "/dev/null";
Dir::Etc::parts "$tmp/empty";
Dir::Etc::sourcelist "/dev/null";
Dir::Etc::sourceparts "$tmp/empty";
Dir::State::status "$tmp/status";
Dir::State::lists "$tmp/lists";
Dir::Cache::archives "$tmp/archives";
Dir::Log "$tmp/log";
Dir::Bin::dpkg "$tmp/dpkg";
Debug::NoLocking "true";
CONFIG
rc=0
APT_CONFIG="$tmp/apt.conf" apt-get -y \
    -o "DPkg::Pre-Install-Pkgs::=$STAGE/apt-guard" \
    -o "DPkg::Tools::Options::$STAGE/apt-guard::Version=2" \
    install "$tmp/fixture.deb" > "$tmp/result" 2>&1 || rc=$?
[[ "$rc" != 0 ]]
grep -Fq 'PlexInstaller: unapproved Plex archive or version; refusing.' "$tmp/result"
! grep -Fq 'Unexpected attempted dpkg operation' "$tmp/result"
[[ ! -s "$tmp/status" ]]
echo "PASS: real APT version-2 hook blocks an unapproved Plex archive before dpkg in an isolated package database"

MODE=uninstall
write_apt_guard
printf 'VERSION 2\n\nplexmediaserver 1.0 > - **REMOVE**\n' | "$STAGE/apt-guard"
if printf 'VERSION 2\n\nplexmediaserver 1.0 > - **REMOVE**\nopenssh-server 1.0 > - **REMOVE**\n' | "$STAGE/apt-guard"; then
    echo "Unexpected additional removal accepted"; exit 1
fi
echo 'PASS: uninstall hook limits the actual transaction to Plex removal'
