# Firewall

## Optional host firewall

The optional manager is included when you select it at the end of the one-time installation, after Plex and NAS setup. Choosing Yes opens the allowlist editor directly; no additional setup prompt is needed. Rules remain unchanged until you review and confirm the apply step. It manages only the dedicated Debian VM's local firewall, not router or hypervisor rules.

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

IPv4 and IPv6 are supported. A single IP without a prefix is treated as a single host. Add another `PLEX_ALLOW=` or `SSH_ALLOW=` line for each device or subnet. To remove access, delete that line or start it with `#`. Keep only one `SSH_PORT=` line. Changes are not active until applied. Unrestricted /0 networks are rejected. If SSH is intentionally disabled, set `SSH_PORT=0`, remove SSH_ALLOW lines and perform setup from the VM console. The default file leaves addresses commented out; rules cannot be applied until configured. See [configuration example](../config/plex-firewall.conf.example).

### Edit and apply (copy-ready)

To finish configuration later or change existing rules, run `sudo plex-firewall configure` to open the file editor and then review/apply. Alternatively, run this every time you want to add, remove or change an allowed IP:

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

[Back to documentation home](../README.md)
