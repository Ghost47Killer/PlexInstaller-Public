# PlexInstaller

A one-time installer for native Plex Media Server on Debian with optional NAS recovery and a host firewall. Uses the official signed Plex APT repository and does not change router, hypervisor, or network-interface configuration.

**v1.5 candidate** — initial Debian installation reported working. NAS recovery and firewall acceptance remain pending.

## Install

Run this command from a normal sudo-enabled user (not a root login) on a disposable Debian VM. The script installs dependencies first and verifies the downloaded installer.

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
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/ba7c6ed893ac9a583a8f3681171c1037e20f969b/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' 'd00a1d4a03c9d414b9a6739c25cd67311616d4e1c4f59da63f2e5caeefed4e7d' "$work/install-online.sh" | sha256sum -c -
  sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" bash "$work/install-online.sh"
)
```

On a new VM, the script automatically updates Debian, then installs the current public Plex release and its dependencies. If PlexInstaller is already installed, it checks installed components and offers **Update / Repair**, **Reconfigure**, **Uninstall**, **Reset Plex**, or **Exit**. Update / Repair automatically upgrades the Debian guest and Plex, then returns to the menu. Reconfigure and Reset Plex also return to the menu. Reset Plex erases the local server data without uninstalling the application or changing NAS and firewall settings. Uninstall retains local data by default. NAS configuration can be skipped. Optional firewall setup is offered at the end (default Yes). The wizard shows your SSH client and active IPv4 networks together for bulk or individual approval.

## Documentation

| Section | What's inside |
| --- | --- |
| [Installation](docs/INSTALLATION.md) | Prerequisites and setup prompts. |
| [NAS setup and recovery](docs/NAS.md) | Configure storage later, edit settings, and manage recovery. |
| [Firewall](docs/FIREWALL.md) | Allowed IPs, preview, apply, and rollback. |
| [Maintenance](docs/MAINTENANCE.md) | Plex package updates and security recommendations. |
| [Verification](docs/VERIFICATION.md) | Local tests and live acceptance checklist. |

