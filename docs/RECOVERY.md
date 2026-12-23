# Recovery and troubleshooting

Use the [installer](../README.md#install) to check an existing installation before repair. Back up the Plex library separately. A managed configuration backup does not restore erased library metadata.

- **Missing manager** — Preserve the root-owned `/etc/plex-nas.conf`. Choose Update / Repair when the saved configuration and remaining files are recognized. Restore missing settings from a known backup before retrying.
- **Storage unavailable** — Check [NAS settings](NAS.md), the mounted CIFS source, configured access mode, `nosuid,nodev,noexec` and read access as Plex. Leave Plex stopped if the configured share is unavailable. A disabled NAS does not require a mount.
- **Startup conflict** — Review `systemctl cat plexmediaserver.service` and `systemctl show -p DropInPaths -p ExecStartPre plexmediaserver.service`. Resolve unknown overrides before retrying.
- **Reset refused** — Review the local application-support directory and its ancestor mounts. Never bypass a refusal by deleting the directory manually.
- **Firewall error** — Keep console access available. Follow the [rollback guide](FIREWALL.md) before another change.

## Distribution

Keep the standalone entry points `install.sh`, `firewall.sh` and `install-online.sh` at their published paths. After approval, pin the installer and firewall commit URLs and SHA-256 values in the bootstrap. Verify both downloads, then pin that bootstrap commit and digest in the README and [installation guide](INSTALLATION.md). Check both commands match.
