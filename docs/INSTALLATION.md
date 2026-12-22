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

From your normal sudo-enabled user on a disposable Debian VM, run the [one-time installation command on the main page](../README.md#install). It installs download dependencies first and verifies the exact bootstrap before executing it.

The script installs dependencies, verifies the Plex APT signing key, installs Plex and creates the NAS manager.

At the NAS wizard, supply the storage address and credentials or enter **S** to skip. NAS access defaults to read-only. If you skip, Plex remains stopped until the NAS is configured. To configure it later, follow the [NAS setup guide](NAS.md).

**At the end**, after Plex and the NAS wizard finish, the installer asks whether to install the optional firewall manager. The prompt defaults to No. If you choose Yes, it detects your current SSH client and the VM's active interface networks, asks which IPs should access Plex or SSH, and opens the allowlist editor; rules are applied only after you review and confirm them. See the [firewall guide](FIREWALL.md).

[Back to documentation home](../README.md)
