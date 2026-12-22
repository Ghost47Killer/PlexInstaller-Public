# Maintenance and security

## Update or reconfigure PlexInstaller

Rerun the [main page command](../README.md#install) and choose Update to refresh managed code while keeping configuration. Choose Reconfigure for guided NAS or firewall changes, or Uninstall to remove the managed application. Uninstall keeps a root-only managed configuration backup; it does not purge the Plex package or delete library/media files. Back up your Plex data first. See [Plex's uninstall documentation](https://support.plex.tv/articles/201941078-uninstall-plex-media-server/) for the distinction between package removal and deleting library metadata.

## Package updates and security

Keep automatic remote access, Relay, GDM, DLNA and unauthenticated networks disabled unless needed. Disable automatic emptying of library trash. Use a NAS account with minimum permissions.

Plex package updates use the official APT repository:

```bash
sudo apt update
sudo apt upgrade
```

No software updates are scheduled automatically.

[Back to documentation home](../README.md)
