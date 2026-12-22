# Installation

## Before installation

Sign in to Debian with a **normal administrative user that has sudo permission**, not directly as root. Stay in your normal shell; use `sudo` only for commands that change system packages or services.

Check your account and sudo access:

```bash
whoami
sudo -v
```

The account name should not be `root`. If `sudo -v` fails, grant your administrator account sudo access before continuing. The installer itself needs elevated privileges for APT and systemd, but you do not need a root login or `sudo -i`.

## Install or manage your existing installation

From your normal sudo-enabled user on a disposable Debian VM, copy and run the whole command below. It installs download dependencies first and verifies the exact bootstrap before executing it.

<!-- Keep this installer command identical to README.md. -->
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
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/bb00656291af5a2edb4fe118715003fd4f8f52cc/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' '77c0f330d1ac21edcc6050a2d703277bf19a29e8044643677ee752dd17f7e091' "$work/install-online.sh" | sha256sum -c -
  sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" bash "$work/install-online.sh"
)
```

On a clean VM, the script installs dependencies, verifies the Plex APT signing key, installs Plex and creates the NAS manager.

At the NAS wizard, supply the storage address and credentials or enter **S** to skip. NAS access defaults to read-only. After a failed authentication or mount, answer Y (default) to retry or N to skip storage setup. If you skip, Plex remains stopped until the NAS is configured. To configure it later, follow the [NAS setup guide](NAS.md).

**At the end**, after Plex and the NAS wizard finish, the installer asks whether to install the optional firewall manager. The initial firewall prompt defaults to Yes when interactive. If you choose Yes, it detects your current SSH client, automatically uses the detected SSH server port, and lists the VM's active IPv4 interface networks, shows all detected addresses and asks whether to approve the entire list (Yes by default) or choose addresses individually (each address approval also defaults to Yes). An approved address gets access to Plex and the configured SSH port only. The proposed rules still require explicit apply confirmation. No text editor is required. See the [firewall guide](FIREWALL.md). When setup finishes, the installer lists the VM’s detected IPv4 web addresses (`http://IP:32400/web/`) and indicates whether Plex is running.

## Existing installation

Run the same installer command above again. The installer detects its managed configuration, performs a read-only health check grouped into Plex/system, NAS/recovery, firewall, and overall status, then offers:

1. **Update / Repair:** the health check selects the appropriate operation automatically. Healthy components are updated; missing known dependencies, Plex package/executable, installer-managed services and signing key, and existing firewall manager components are restored while preserving saved settings. Services may restart. A change report lists restored, updated, unchanged and preserved items; health is rechecked afterward. Unsafe or unknown files require manual review. Routine Plex package updates use [APT](MAINTENANCE.md).
2. **Reconfigure:** view saved NAS settings and current mount/recovery status (never the password), or view current live firewall access, then choose whether to modify each (both default Yes when prompted), without reinstalling Plex.
3. **Uninstall Plex:** stop Plex and managed recovery, disconnect the SMB mount, remove the Plex package without purging, remove managed local NAS configuration and services, and optionally remove the managed firewall (default Yes after the uninstall confirmation). The local Plex library database is retained; the remote NAS is not modified. Back up your library before proceeding. Confirm by typing `UNINSTALL`.
0. **Exit:** make no changes.

Unmanaged Plex installations are not automatically replaced or removed. The health check distinguishes missing components ([REPAIR]) from unsafe paths or missing configuration ([REVIEW]). Use Update / Repair for missing components; restore lost settings from a trusted backup first. The check does not mount storage, test playback, or activate firewall rules.

[Back to documentation home](../README.md)
