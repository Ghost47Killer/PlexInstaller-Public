# NAS setup and recovery

## Configure storage

If you skipped NAS setup during installation, run:

```bash
sudo plex-nas configure
```

Enter the NAS address and credentials in the interactive wizard. Use Backspace or Delete to correct text; passwords remain hidden and case-sensitive. Read-only storage is the default. If authentication or mounting fails, answer `Y` (default) to retry or `N` to skip. Retrying authentication keeps the current NAS address by default (`Y/n`); answer No to enter a different IP; retrying a mount uses the saved credentials and share. On a fresh install, skipping leaves recovery disabled and Plex stopped until a share is configured and passes its checks.

## Change settings later

Rerun the [main installer command](../README.md#install) and choose Reconfigure to see saved NAS settings, the current mount, and recovery/Plex service status before deciding whether to change them. The stored password is never shown. Existing NAS settings and playback remain in place while you enter replacement settings. Press Ctrl+C or answer No to a retry prompt to keep the previous configuration. A root-only recovery journal is written before changing the mount or service state. New settings are not published until the proposed share is mounted and verified. Cancelling or an unexpected interruption restores the previous settings and service state; if the original NAS is unavailable, Plex stays safely stopped and recovery retries. If installation health reports an interrupted NAS transaction, run `sudo plex-nas recover` to complete restoration before updating, resetting or uninstalling.

The root-only configuration file is `/etc/plex-nas.conf`. Open it with:

```bash
sudo plex-nas edit
```

For an existing enabled NAS configuration, apply changes using `sudo plex-nas restart`. This may interrupt playback briefly. For a new NAS configuration, use the wizard above. The runtime manager requires this file to be a regular, root-owned file with mode 600. Do not share it; it contains NAS credentials.

## Management commands

| Command | Purpose |
| --- | --- |
| `sudo plex-nas status` | Show Plex and storage status. |
| `sudo plex-nas configure` | Run the NAS setup wizard. |
| `sudo plex-nas edit` | Edit the existing configuration. |
| `sudo plex-nas restart` | Reconnect verified storage and apply settings. |
| `sudo plex-nas recover` | Retry storage recovery or restore an interrupted reconfiguration. |
| `sudo plex-nas test` | Test the storage connection. |
| `sudo plex-nas logs` | Show recovery logs. |
| `sudo plex-nas live` | Follow live recovery logs. |
| `sudo plex-nas plexlogs` | Show Plex logs. |
| `sudo plex-nas start` | Enable automatic recovery. |
| `sudo plex-nas stop` | Disable recovery and stop Plex. |
| `sudo plex-nas version` | Show the installed manager version. |

## Automatic recovery

Healthy storage checks default to 60 seconds, retries to 15 seconds, and transient failures on a correctly mounted, safe share require three consecutive failures before stopping Plex. Missing or unsafe mounts stop Plex on the next due check; the manager refuses symlinks, foreign shares and local directories that contain files before attempting a mount; the recovery manager retries storage and resumes Plex when safe. The CIFS echo interval defaults to 10 seconds, and authentication failures are backed off up to 15 minutes. These are configured intervals, not guaranteed recovery times.

[Back to documentation home](../README.md)
