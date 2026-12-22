# Maintenance and security

## Update or reconfigure PlexInstaller

Rerun the [main page command](../README.md#install). It checks the Plex package and executable, dependencies, NAS manager/services, APT source and signing key, mount directory, recovery state and any installed firewall manager. Choose Update / Repair. The health check selects Update or Repair. Both refresh APT, run Debian's full upgrade (including Plex's latest public package), and report package versions, restored components and the final health state. APT may add or remove dependencies; selecting Update / Repair automatically approves the ordinary transaction and reports the changes. Package holds are respected; any Plex version mismatch is shown. No automatic reboot or distribution release upgrade. Repair backs up managed files, retains your NAS and firewall configuration, and does not activate or alter firewall rules. Lost settings or unrecognized files require manual review. A configured but intentionally inactive firewall can be applied separately with Reconfigure. Choose Reconfigure for guided NAS or firewall changes, or Uninstall to remove the managed application. Confirm by typing `uninstall` (case-insensitive). Uninstall keeps a root-only managed configuration backup and normally retains local Plex data. For a fresh start, opt in to the local data reset and type `DELETE` (case-insensitive) to permanently erase the standard Plex server data directory. The installer refuses symlinked, mounted or non-local paths and never removes remote NAS media. Back up your Plex data first. See [Plex's uninstall documentation](https://support.plex.tv/articles/201941078-uninstall-plex-media-server/) for the distinction between package removal and deleting library metadata.

## Package updates and security

Keep automatic remote access, Relay, GDM, DLNA and unauthenticated networks disabled unless needed. Disable automatic emptying of library trash. Use a NAS account with minimum permissions.

Fresh installation automatically upgrades Debian before installing Plex. Use Update / Repair afterward to upgrade the guest and Plex using the official signed APT repository. Debian's resolver selects dependency changes and the installer automatically approves the ordinary upgrade. The installer lists the changed packages and indicates if package hooks request a reboot. Managed configuration rollback does not reverse package upgrades. Take a VM backup before major maintenance. No software updates or reboots are scheduled automatically.

[Back to documentation home](../README.md)
