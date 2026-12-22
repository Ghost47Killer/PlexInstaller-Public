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
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/a096adf827b727730b17217d0428c8029bda9924/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' '51ec7c2c67f1334fb2d30f84162a330b6cd5b505727918c8c987a99283668763' "$work/install-online.sh" | sha256sum -c -
  sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" bash "$work/install-online.sh" --install
)
```

NAS configuration can be skipped. Optional firewall setup is offered at the end; choosing Yes detects your SSH client and active interface networks, then asks which should be allowed.

## Documentation

| Section | What's inside |
| --- | --- |
| [Installation](docs/INSTALLATION.md) | Prerequisites and setup prompts. |
| [NAS setup and recovery](docs/NAS.md) | Configure storage later, edit settings, and manage recovery. |
| [Firewall](docs/FIREWALL.md) | Allowed IPs, preview, apply, and rollback. |
| [Maintenance](docs/MAINTENANCE.md) | Plex package updates and security recommendations. |
| [Verification](docs/VERIFICATION.md) | Local tests and live acceptance checklist. |

