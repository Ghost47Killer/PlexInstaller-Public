# Installation

## Before installation

Sign in to Debian with a **normal administrative user that has sudo permission**, not directly as root. Stay in your normal shell; use `sudo` only for commands that change system packages or services.

Check your account and sudo access:

```bash
whoami
sudo -v
```

The account name should not be `root`. If `sudo -v` fails, grant your administrator account sudo access before continuing. The installer itself needs elevated privileges for APT and systemd, but you do not need a root login or `sudo -i`.

## One-time installation

From your normal sudo-enabled user on a disposable Debian VM, copy and run this block. It installs download dependencies first and verifies the exact bootstrap before executing it:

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
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/eb0fffc4835f46e6ac5fe8e1e80f0f80dd05bd9d/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' '10cc74b757867e8ac597658b9f2c201d7924c7bd158d065b13f14a0f1e9ac459' "$work/install-online.sh" | sha256sum -c -
  sudo bash "$work/install-online.sh" --install
)
```

The script installs dependencies, verifies the Plex APT signing key, installs Plex and creates the NAS manager. It asks whether to include the optional firewall manager and whether to configure it now.

At the NAS wizard, supply the storage address and credentials or enter **S** to skip. NAS access defaults to read-only. If you skip, Plex remains stopped until the NAS is configured. To configure it later, follow the [NAS setup guide](NAS.md).

See the [firewall guide](FIREWALL.md) for the optional firewall.

[Back to documentation home](../README.md)
