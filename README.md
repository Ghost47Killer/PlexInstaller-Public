# PlexInstaller

Standalone installer for native Plex Media Server on a Debian VM with SMB/CIFS storage at `/mnt/Plex`. Installs Plex using the official signed APT repository and manages the NAS connection with systemd. No network interfaces, routes, MTU, router or Proxmox firewall settings are changed.

**Version 1.5 candidate** — initial Debian installation has been reported working; NAS recovery and firewall acceptance are pending. See [verification](docs/VERIFICATION.md).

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

At the NAS wizard, supply the storage address and credentials or enter **S** to skip. NAS access defaults to read-only. If you skip, Plex remains stopped until the NAS is configured. To configure it later, run:

```bash
sudo plex-nas configure
```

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

The optional manager is included when you select it during the one-time installation. Choose No at the configure-now prompt to leave the firewall disabled until you are ready. It manages only the dedicated Debian VM's local firewall, not router or hypervisor rules.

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
