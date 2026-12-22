# PlexInstaller

Standalone installer for native Plex Media Server on a Debian VM with SMB/CIFS storage at `/mnt/Plex`. Installs Plex using the official signed APT repository and manages the NAS connection with systemd. No network interfaces, routes, MTU, router or Proxmox firewall settings are changed.

**Version 1.5 candidate** — local regression passed; real Debian/NAS acceptance is pending. See [verification](docs/VERIFICATION.md).

## Before installation

Sign in to Debian with a **normal administrative user that has sudo permission**, not directly as root. Stay in your normal shell; use `sudo` only for commands that change system packages or services.

Check your account and sudo access:

```bash
whoami
sudo -v
```

The account name should not be `root`. If `sudo -v` fails, grant your administrator account sudo access before continuing. The installer itself needs elevated privileges for APT and systemd, but you do not need a root login or `sudo -i`.

## Install directly from the internet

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
  sudo bash "$work/install-online.sh" --install --with-firewall
)
```

The online installer downloads and checks the pinned PlexInstaller and optional firewall manager before executing either. The core installer installs Plex dependencies and verifies the vendor APT key. `--with-firewall` installs the optional manager; `--no-firewall` skips it. Without either flag, an interactive installation asks whether to include it (unattended defaults to skip). Add `--no-configure` to configure the NAS later, or use `--upgrade` instead of `--install` for an existing managed installation. At the end of firewall setup, answer Yes to open the allowlist and review/apply rules now, or No to configure later. Rules are activated only after explicit confirmation.

A previous candidate temporarily masked the Plex service. Plex's package installer rejected that full service override. The current script uses a transient systemd condition instead and keeps it until the permanent storage gate is installed. If the prior attempt reported successful rollback, retry using the updated command above; do not manually remove other service overrides.

## Fresh install (no older version required)

From your normal sudo-enabled user on a fresh Debian VM, download and extract the repository or release archive, then run:

```bash
sudo bash install.sh --install
```

The installer installs missing dependencies, verifies the Plex APT signing key, installs Plex, creates the storage manager and opens the NAS setup wizard. Supply the NAS address, username and password directly in the wizard. Storage defaults to read-only; Plex starts after the configured CIFS share has passed its checks.

For an unattended installation without NAS configuration:

```bash
sudo bash install.sh --install --no-configure
sudo plex-nas configure
```

The second command is interactive and can be run later. The installer will not take over an existing `/mnt/Plex` mount or fstab entry.

## Upgrade an existing managed installation

```bash
sudo bash install.sh --upgrade
```

This path preserves the existing `/etc/plex-nas.conf` byte-for-byte, does not run APT or reopen the NAS wizard, and retains existing Plex data. Without a mode flag the installer detects an existing managed installation and selects upgrade. Schedule a maintenance window: Plex may stop briefly. Existing playback remains stopped if the mount is unsafe or unavailable.

The installer backs up its managed files and prior service state before replacing them. On a handled installation failure it attempts rollback and reports whether restoration succeeded. Backups are root-only in `/root/plex-nas-backups/`. Package-manager changes and sudden power loss are outside automatic rollback; see [verification](docs/VERIFICATION.md).

## Management

```bash
sudo plex-nas status
sudo plex-nas configure
sudo plex-nas edit
sudo plex-nas restart
sudo plex-nas test
sudo plex-nas logs
sudo plex-nas live
sudo plex-nas plexlogs
sudo plex-nas start
sudo plex-nas stop
sudo plex-nas version
```

Healthy storage checks default to 60 seconds, retries to 15 seconds, and transient failures on a correctly mounted, safe share require three consecutive failures before stopping Plex. Missing or unsafe mounts stop Plex on the next due check; the recovery manager retries storage and resumes Plex when safe. The CIFS echo interval defaults to 10 seconds, and authentication failures are backed off up to 15 minutes. These are configured intervals, not guaranteed recovery times.

## Firewall (optional)

The optional manager is for a dedicated Debian Plex VM without an existing firewall. It does not modify router or hypervisor rules. If you downloaded the source ZIP rather than using the online installer with `--with-firewall`, run:

```bash
sudo bash firewall.sh setup
```

### Add, remove or change allowed IPs

The file is deliberately simple: one IP address or CIDR per line. Open it with `sudo nano /etc/plex-firewall.conf`. Replace these **documentation-only example addresses** with your actual client and management IPs:

```ini
# Devices that can connect to Plex
PLEX_ALLOW=192.0.2.0/24
PLEX_ALLOW=2001:db8:1::/64

# Admin devices that can connect via SSH
SSH_PORT=22
SSH_ALLOW=198.51.100.25/32
SSH_ALLOW=2001:db8:2::25/128
```

IPv4 and IPv6 are supported. A single IP without a prefix is treated as a single host. Add another `PLEX_ALLOW=` or `SSH_ALLOW=` line for each device or subnet. To remove access, delete that line or start it with `#`. Keep only one `SSH_PORT=` line. Changes are not active until applied. Unrestricted /0 networks are rejected. If SSH is intentionally disabled, set `SSH_PORT=0`, remove SSH_ALLOW lines and perform setup from the VM console. The default file leaves addresses commented out; rules cannot be applied until configured. See [configuration example](config/plex-firewall.conf.example).

### Edit and apply (copy-ready)

If you chose to skip the configure-now prompt, run `sudo plex-firewall configure` to open the file editor and then review/apply. Alternatively, run this every time you want to add, remove or change an allowed IP:

```bash
sudo nano /etc/plex-firewall.conf &&
sudo plex-firewall preview &&
sudo plex-firewall apply
```

In Nano, save with Ctrl+O, Enter, then exit with Ctrl+X. Review the preview and answer the apply prompt. Apply validates the rules and starts a two-minute rollback timer. Keep the existing connection open and test a **new SSH connection** and Plex access before typing `KEEP`. If you do not confirm, the previous rules are restored.

Check the active rules:

```bash
sudo plex-firewall status
```

Only if you want to turn off the managed firewall:

```bash
sudo plex-firewall disable
```

Disable removes only the managed rules and keeps your allowlist file. Reapply with the same edit-and-apply procedure.

The inbound policy allows loopback, established connections, essential ICMP/DHCP, TCP 32400 from the Plex allowlist, and the configured SSH port only from its management allowlist. Other inbound traffic is dropped, including optional DLNA and discovery ports. Outbound traffic (NAS SMB, DNS, Plex and APT) is unchanged. [Plex port documentation](https://support.plex.tv/articles/201543147-what-network-ports-do-i-need-to-allow-through-my-firewall/). Existing nftables/legacy firewall rules or active/enabled firewall services cause the manager to refuse changes. Always test from a VM console or with a reliable Proxmox console available.

## Maintenance

Keep automatic remote access, Relay, GDM, DLNA and unauthenticated networks disabled unless needed. Disable automatic emptying of library trash. Use a NAS account with minimum permissions.

Plex package updates use the official APT repository:

```bash
sudo apt update
sudo apt upgrade
```

No software updates are scheduled automatically.

## Local regression

Run `bash tests/run.sh` on Linux. Tests use temporary files and mocked network, package and systemd operations; no production service or NAS is touched. No GitHub-hosted runner minutes are required.
