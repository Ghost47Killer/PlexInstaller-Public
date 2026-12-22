# Maintenance and security

## Update or reconfigure PlexInstaller

Rerun the [main page command](../README.md#install). It checks the Plex package and executable, dependencies, NAS manager/services, APT source and signing key, mount directory, recovery state and any installed firewall manager. Choose Update / Repair. The health check automatically updates healthy components or repairs missing known components. The change report lists what was updated, restored or preserved, and health is checked again. Repair backs up managed files, retains your NAS and firewall configuration, and does not activate or alter firewall rules. Lost settings or unrecognized files require manual review. A configured but intentionally inactive firewall can be applied separately with Reconfigure. Choose Reconfigure for guided NAS or firewall changes, or Uninstall to remove the managed application. Confirm by typing `uninstall` (case-insensitive). Uninstall keeps a root-only managed configuration backup; it does not purge the Plex package or delete library/media files. Back up your Plex data first. See [Plex's uninstall documentation](https://support.plex.tv/articles/201941078-uninstall-plex-media-server/) for the distinction between package removal and deleting library metadata.

## Package updates and security

Keep automatic remote access, Relay, GDM, DLNA and unauthenticated networks disabled unless needed. Disable automatic emptying of library trash. Use a NAS account with minimum permissions.

Plex package updates use the official APT repository:

```bash
sudo apt update
sudo apt upgrade
```

No software updates are scheduled automatically.

[Back to documentation home](../README.md)
