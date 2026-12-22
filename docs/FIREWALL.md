# Firewall

## Optional host firewall

The optional manager is included when you select it at the end of the one-time installation, after Plex and NAS setup. Choosing Yes (the interactive default) starts the allowlist wizard directly. It detects the SSH client and actual server port when connected over SSH. The detected server port is used automatically; this changes only the proposed firewall rule, not SSH server settings. On a VM console, a single actual SSH listener is used when it can be verified; otherwise the configured port is retained. Explicit console-only mode is preserved. It then lists active IPv4 interface IPs and their connected CIDRs. The wizard shows all detected IPs and networks together. Approve the list with Yes (the default), or choose No to approve each address individually. The individual approvals also default to Yes. Only approve addresses you trust. Each approved address gets access to Plex TCP 32400 and the configured SSH port only. Add more addresses when prompted, then review and confirm the proposed rules. No manual file editing is required. No network is granted unrestricted access. Guided settings are staged separately. The saved allowlist and confirmed rules remain unchanged until you type KEEP after testing the temporary rules. It manages only the dedicated Debian VM's local firewall, not router or hypervisor rules.

### Advanced: manually add, remove or change allowed IPs

The file is deliberately simple: one IP address or CIDR per line. Open it with `sudo plex-firewall edit` (or `sudo nano /etc/plex-firewall.conf`). Replace these **documentation-only example addresses** with your actual client and management IPs:

```ini
# Each approved IP/network may use Plex and SSH.
ALLOW=192.0.2.0/24
ALLOW=198.51.100.25/32
SSH_PORT=22

# Optional additional specific ports (IP/CIDR followed by one port)
ALLOW_TCP=192.0.2.10/32 443
ALLOW_UDP=192.0.2.10/32 123
```

The wizard suggests IPv4 networks only; manually entered IPv6 rules are supported. An IPv6 SSH session must still be covered before applying. A single IP without a prefix is treated as a single host. Add another `ALLOW=` line for each device or subnet. Older `PLEX_ALLOW=` and `SSH_ALLOW=` entries remain supported with their original service-specific scope; the wizard does not silently expand them. To remove access, delete that line or start it with `#`. Keep only one `SSH_PORT=` line. Optional `ALLOW_TCP=` and `ALLOW_UDP=` entries allow only the specified port for that source; repeat a line for each additional port. Do not add ports you do not need. Changes are not active until applied. Unrestricted /0 networks are rejected. SSH is not disabled by the wizard; it explains this first. If SSH access is intentionally disabled, set `SSH_PORT=0` using advanced editing from the VM console and remove any legacy SSH_ALLOW lines. Shared ALLOW lines will then grant Plex access only. The default file leaves addresses commented out; rules cannot be applied until configured. See [configuration example](../config/plex-firewall.conf.example).

### Reconfigure or apply changes (copy-ready)

When reconfiguring, the manager first shows the **live access list** and saved configuration separately and asks `Modify existing firewall rules? [Y/n]`. Yes rescans active IPv4 interfaces and reoffers all detected and saved IPv4 entries. Approve all or decline the bulk choice and select entries individually; previously approved entries may be removed. An approved subnet also grants access to its member IPs. Explicit additional ports and manually configured IPv6 entries are preserved. If no addresses are approved, existing settings and live rules remain unchanged.

To finish configuration later or change existing rules, run `sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" plex-firewall configure` to detect the current SSH client and interface networks, answer the guided prompts, then review/apply. Console-only mode is an advanced setting: set SSH_PORT=0 from the VM console if you deliberately want to disable SSH. Passing this variable through sudo preserves the SSH client information. For advanced manual changes, run:

```bash
sudo nano /etc/plex-firewall.conf &&
sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" plex-firewall preview &&
sudo env "SSH_CONNECTION=${SSH_CONNECTION:-}" plex-firewall apply
```

In Nano, save with Ctrl+O, Enter, then exit with Ctrl+X. Review the preview and answer `Apply these rules with a 120-second rollback timer? [Y/n]`. Pressing Enter temporarily applies the rules, but they will revert unless you explicitly type `KEEP` (case-insensitive) after testing. Apply validates the rules and starts a two-minute rollback timer. Keep the existing connection open and test a **new SSH connection** and Plex access before typing `KEEP` (case-insensitive). If you decline or do not confirm, the previous live rules and confirmed rules are restored; guided proposals never replace the saved allowlist before KEEP. Explicit manual edits remain in the editable allowlist, pending Apply. After a successful rollback, `Retry firewall configuration? [Y/n]` defaults to Yes; No skips. If restoration fails, the manager retains its root-only recovery journal instead of offering an unsafe retry. From the VM console, run `sudo plex-firewall recover` to retry restoration before making changes. The journal also permits recovery on boot after an interruption. Do not remove it manually.

The installer’s health check validates allowlist syntax, confirmed rule structure and kernel syntax, compares live access to the confirmed configuration, and reports whether persistence is enabled. Update / Repair restores known drift or missing live rules from the last confirmed policy, not unapplied edits. An already-enabled but inactive service is restored without changing matching live rules; live policy repairs use the same timed rollback and KEEP confirmation as Apply. A disabled firewall is never enabled by repair. Unknown custom rules, an incompatible SSH connection or competing firewall require manual review. You can also run `sudo plex-firewall repair` directly from an interactive SSH session or VM console when the firewall is already enabled. Check the active rules:

```bash
sudo plex-firewall status
```

Only if you want to turn off the managed firewall:

```bash
sudo plex-firewall disable
```

Disable removes only the managed rules and keeps your allowlist file. Reapply with the same edit-and-apply procedure.

The inbound policy allows loopback, established connections, essential ICMP/DHCP, TCP 32400 and the configured SSH port from approved ALLOW addresses (legacy service-specific allowlists retain their old scope). The normal review shows a readable IP/network and port list; `sudo plex-firewall preview` shows raw nftables rules. Other inbound traffic is dropped unless explicitly permitted by an additional source-specific TCP/UDP rule, including optional DLNA and discovery ports. Outbound traffic (NAS SMB, DNS, Plex and APT) is unchanged. [Plex port documentation](https://support.plex.tv/articles/201543147-what-network-ports-do-i-need-to-allow-through-my-firewall/). Existing nftables/legacy firewall rules or active/enabled firewall services cause the manager to refuse changes. Always test from a VM console or with a reliable Proxmox console available.

## Required and optional traffic

The firewall filters **incoming connections only**. Replies to connections initiated by the VM are accepted. No inbound SMB, DNS, HTTP or HTTPS server port is opened for client operations or updates.

| Direction | Protocol/port | Purpose |
| --- | --- | --- |
| Inbound | TCP 32400 | Plex web and streaming, from approved clients only. |
| Inbound | TCP SSH_PORT | Remote administration, from approved management IPs only. |
| Inbound | UDP 67 → 68; UDP 547 → 546 from IPv6 link-local | DHCP and DHCPv6 client replies. |
| Inbound | ICMP / ICMPv6 | Network diagnostics, path MTU, IPv6 neighbor/router discovery. |
| Outbound | TCP 445 | SMB/CIFS connection to NAS (legacy SMB may use TCP 139). |
| Outbound | TCP 80/443 | Debian and Plex APT updates, downloads, authentication and metadata. |
| Outbound | UDP/TCP 53 | DNS resolution. |
| Outbound | UDP 123 | NTP/time synchronization if configured. |

The Proxmox console and standard QEMU Guest Agent communicate through the hypervisor or a virtio-serial device. No Proxmox management ports are required inside the guest. The guest firewall does not modify the Proxmox host firewall.

Optional Plex services are **not opened automatically**: UDP 32410/32412/32413/32414 for local GDM discovery, UDP 1900 and TCP 32469 for DLNA, UDP 5353 for older Bonjour/Avahi discovery, and TCP 8324 for Plex Companion on Roku. Add only the needed ports for trusted LAN sources using the explicit TCP/UDP entries above. Never forward these optional ports publicly.

References: [Plex firewall ports](https://support.plex.tv/articles/201543147-what-network-ports-do-i-need-to-allow-through-my-firewall/), [Debian APT](https://www.debian.org/doc/manuals/debian-reference/ch02.en.html), [CIFS client](https://manpages.debian.org/bookworm/cifs-utils/mount.cifs.8.en.html), [QEMU Guest Agent](https://manpages.debian.org/testing/qemu-guest-agent/qemu-ga.8.en.html).

[Back to documentation home](../README.md)
