# PlexInstaller

A one-time installer for native Plex Media Server on Debian with optional NAS recovery and a host firewall. Uses the official signed Plex APT repository and does not change router, hypervisor, or network-interface configuration.

**v1.5 candidate** — initial Debian installation reported working. NAS recovery and firewall acceptance remain pending.

## Install

Run this once from a normal sudo-enabled user (not a root login) on a disposable Debian VM. The script installs dependencies first and verifies the downloaded installer.

```bash
(
  set -e
  if [ "$(id -u)" -eq 0 ]; then
    echo 'Sign in as a normal sudo-enabled user instead of root.' >&2
    exit 1
  fi
  sudo -v
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends ca-certificates curl
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 \
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/5630638a21a454b9d39ae2bc556cc32df4469114/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' '6f609c0949ac520096be469b6289628fcc266404c2c2b3db567976ca1f37c765' "$work/install-online.sh" | sha256sum -c -
  sudo bash "$work/install-online.sh" --install
)
```

NAS configuration can be skipped. Optional firewall setup is offered at the end; choosing Yes opens configuration directly.

## Documentation

| Section | What's inside |
| --- | --- |
| [Installation](docs/INSTALLATION.md) | Prerequisites and setup prompts. |
| [NAS setup and recovery](docs/NAS.md) | Configure storage later, edit settings, and manage recovery. |
| [Firewall](docs/FIREWALL.md) | Allowed IPs, preview, apply, and rollback. |
| [Maintenance](docs/MAINTENANCE.md) | Plex package updates and security recommendations. |
| [Verification](docs/VERIFICATION.md) | Local tests and live acceptance checklist. |

