# PlexInstaller

A one-time installer for native Plex Media Server on Debian with optional NAS recovery and a host firewall. Uses the official signed Plex APT repository and does not change router, hypervisor, or network-interface configuration.

The command below installs the pinned build. Candidate changes require separate distribution approval.

## Install

Run this command from a normal sudo-enabled user on a disposable Debian VM running systemd. The script installs dependencies first and verifies the downloaded installer.

<!-- Keep this installer command identical to docs/INSTALLATION.md. -->
```bash
(
  set -e
  if [ "$(id -u)" -eq 0 ]; then
    echo 'Sign in as a normal sudo-enabled user instead of root.' >&2
    exit 1
  fi
  sudo -v
  if ! command -v curl >/dev/null || [ "$(dpkg-query -W -f='${db:Status-Status}' ca-certificates 2>/dev/null || true)" != installed ]; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends ca-certificates curl
  fi
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 \
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/a75fa390e341f762d956aa4dd4e39c330f624b85/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' '890cab4b5a9962ca37abec691d2181922af4b4ec1876e8719a67be6fd96b6459' "$work/install-online.sh" | sha256sum -c -
  sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" bash "$work/install-online.sh"
)
```

On a new VM, setup upgrades Debian packages and installs Plex. NAS and firewall setup are optional. Rerun the command for **Update / Repair**, **Reconfigure**, **Uninstall** or **Reset Plex**. Update / Repair includes a Debian package upgrade. Uninstall retains local data by default. Reset permanently removes the local Plex library database and server settings.

## Documentation

| Section | What's inside |
| --- | --- |
| [Installation](docs/INSTALLATION.md) | Prerequisites and setup prompts. |
| [NAS setup and recovery](docs/NAS.md) | Configure storage later, edit settings, and manage recovery. |
| [Firewall](docs/FIREWALL.md) | Allowed IPs, preview, apply, and rollback. |
| [Maintenance](docs/MAINTENANCE.md) | Plex package updates and security recommendations. |
| [Verification](docs/VERIFICATION.md) | Local tests and live acceptance checklist. |

| [Recovery and troubleshooting](docs/RECOVERY.md) | Failed checks, interrupted setup and data protection. |
