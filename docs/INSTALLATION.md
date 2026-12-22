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

From your normal sudo-enabled user on a disposable Debian VM, run the [installation command on the main page](../README.md#install). It installs download dependencies first and verifies the exact bootstrap before executing it.

On a clean VM, the script installs dependencies, verifies the Plex APT signing key, installs Plex and creates the NAS manager.

At the NAS wizard, supply the storage address and credentials or enter **S** to skip. NAS access defaults to read-only. If you skip, Plex remains stopped until the NAS is configured. To configure it later, follow the [NAS setup guide](NAS.md).

**At the end**, after Plex and the NAS wizard finish, the installer asks whether to install the optional firewall manager. The prompt defaults to No. If you choose Yes, it detects your current SSH client and the VM's active IPv4 interface networks, asks which IPs should access Plex or SSH, and shows the proposed rules for confirmation. No text editor is required. See the [firewall guide](FIREWALL.md).

## Existing installation

Run the same command from the main page again. The installer detects its managed configuration and offers:

1. **Update:** refresh the installer-managed NAS services and existing firewall manager without changing saved configuration or active firewall rules. The Plex package itself uses [APT updates](MAINTENANCE.md).
2. **Reconfigure:** choose NAS storage and/or firewall configuration separately, without reinstalling Plex.
3. **Uninstall:** stop Plex and managed recovery, remove the Plex package without purging, remove managed NAS files, and optionally remove the managed firewall. A private backup of managed settings is retained. Back up your Plex library before proceeding; NAS media is never removed. Confirm by typing `UNINSTALL`.
0. **Exit:** make no changes.

Unmanaged Plex installations or incomplete managed files are not automatically replaced or removed. Review them separately.

[Back to documentation home](../README.md)
