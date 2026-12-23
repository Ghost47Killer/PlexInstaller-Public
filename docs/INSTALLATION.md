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
    https://raw.githubusercontent.com/Ghost47Killer/PlexInstaller-Public/a4ee8a9473db1699e60c72043b43e39d51d700b3/install-online.sh \
    -o "$work/install-online.sh"
  printf '%s  %s\n' 'ed6c77d4058bb4d6129151e1d01a860eb53419f9e62efb6307d4ae4cd670b0d2' "$work/install-online.sh" | sha256sum -c -
  sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" bash "$work/install-online.sh"
)
```

Menu and confirmation choices are case-insensitive. Text entry supports normal terminal editing keys; credentials and share names preserve their capitalization.

On a clean VM, the script automatically refreshes and fully upgrades Debian packages (including dependency-related removals), installs dependencies, verifies the Plex APT signing key, installs the current public Plex APT candidate and creates the NAS manager. The package change report shows what was added, updated or removed and whether a reboot is requested. No automatic reboot.

At the NAS wizard, supply the storage address and credentials or enter **S** to skip. NAS access defaults to read-only. After a failed authentication or mount, answer Y (default) to retry or N to skip storage setup. If you skip, Plex remains stopped until the NAS is configured. To configure it later, follow the [NAS setup guide](NAS.md).

**At the end**, after Plex and the NAS wizard finish, the installer asks whether to install the optional firewall manager. The initial firewall prompt defaults to Yes when interactive. If you choose Yes, it detects your current SSH client, automatically uses the detected SSH server port, and lists the VM's active IPv4 interface networks, shows all detected addresses and asks whether to approve the entire list (Yes by default) or choose addresses individually (each address approval also defaults to Yes). An approved address gets access to Plex and the configured SSH port only. The proposed rules still require explicit apply confirmation. No text editor is required. See the [firewall guide](FIREWALL.md). When setup finishes, the installer lists the VM’s detected IPv4 web addresses (`http://IP:32400/web/`) and indicates whether Plex is running.

## Claim the Plex server from another network

After a fresh installation or Reset Plex, Plex Web may let you sign in without showing the new-server setup wizard. In that case, use a local SSH tunnel for the initial claim. Plex must be running and your client IP must be permitted to reach the VM over SSH.

1. From the client computer (for Windows, use PowerShell), run the following command. Replace `USERNAME` and `PLEX_VM_IP` with the VM's SSH account and IP address.

   ```bash
   ssh -N -L 127.0.0.1:8888:127.0.0.1:32400 USERNAME@PLEX_VM_IP
   ```

   If SSH uses a nonstandard port, add `-p SSH_PORT` to the command. Leave this terminal open.
2. In the client browser, open [http://127.0.0.1:8888/web/](http://127.0.0.1:8888/web/).
3. Sign in to your Plex account, claim the server and finish setup.
4. Stop the tunnel with Ctrl+C. Use the VM's normal Plex web address afterward.

The tunnel is bound to the client loopback interface. No router port forwarding or firewall changes are required. This is a setup-only workaround, not a permanent access method.

See [Plex's official installation guide](https://support.plex.tv/articles/200288586-installation/) for remote initial setup.

## Existing installation

Run the same installer command above again. The installer detects its managed configuration, performs a read-only health check grouped into Plex/system, NAS/recovery, firewall, and overall status, then offers:

1. **Update / Repair:** the health check selects the appropriate operation automatically. Missing known components and confirmed firewall drift are repaired without applying unconfirmed settings or enabling a disabled firewall, and Debian's APT full upgrade updates the guest packages and Plex. Selecting Update / Repair automatically approves the ordinary APT transaction, including dependency-related removals. Package holds are respected. The script checks the public Plex candidate origin and its archive checksum, verifies the actual APT package actions under the package manager lock, reports new, updated and removed packages, then restores managed services and rechecks health. No automatic reboot. Unsafe files require manual review; package operations cannot be rolled back by the installer. See [Maintenance](MAINTENANCE.md).
2. **Reconfigure:** view saved NAS settings and current mount/recovery status (never the password), or view current live firewall access, then choose whether to modify each (both default Yes when prompted), without reinstalling Plex.
3. **Uninstall Plex:** stop Plex and managed recovery, disconnect the SMB mount, remove the Plex package without purging, remove managed local NAS configuration and services, and optionally remove the managed firewall (default Yes after the uninstall confirmation). The local Plex library database and server settings are retained by default. For a clean reinstall, answer Yes to the optional local data removal question (default No). This permanently removes the default server data directory, including the server identity and library metadata, but does not touch your remote NAS. Back up your library first. Confirm uninstall by typing `UNINSTALL` (case-insensitive).
4. **Reset Plex:** stop Plex and remove only local server identity, settings, database and metadata after one explicit Yes confirmation (default No). Keep Plex installed, preserve NAS settings and firewall, and restart Plex when the configured storage is accessible.
0. **Exit:** make no changes.

Unmanaged Plex installations are not automatically replaced or removed. The health check distinguishes missing components ([REPAIR]) from unsafe paths or missing configuration ([REVIEW]). Use Update / Repair for missing components; restore lost settings from a trusted backup first. The check does not mount storage, test playback, or activate firewall rules.

[Back to documentation home](../README.md)
