# NAS setup and recovery

## Configure storage

If you skipped NAS setup during installation, run:

```bash
sudo plex-nas configure
```

Enter the NAS address and credentials in the interactive wizard. Use Backspace or Delete to correct text; passwords remain hidden and case-sensitive. Read-only storage is the default. If authentication or mounting fails, answer `Y` (default) to retry or `N` to skip. Retrying authentication keeps the current NAS address by default (`Y/n`); answer No to enter a different IP; retrying a mount uses the saved credentials and share. On a fresh install, skipping leaves recovery disabled and Plex stopped until a share is configured and passes its checks.

## Change settings later

Rerun the [main installer command](../README.md#install) and choose Reconfigure to see saved NAS settings, the current mount, and recovery/Plex service status before deciding whether to change them. The stored password is never shown. Existing NAS settings and playback remain in place while you enter replacement settings. Press Ctrl+C or answer No to a retry prompt to keep the previous configuration. If setup has already begun applying new settings, the installer restores the previous configuration and service state; if the original NAS is unavailable, Plex stays safely stopped until recovery can reconnect it.

The root-only configuration file is `/etc/plex-nas.conf`. Open it with:

```bash
sudo plex-nas edit
```

For an existing enabled NAS configuration, apply changes using `sudo plex-nas restart`. This may interrupt playback briefly. For a new NAS configuration, use the wizard above. Do not share this configuration file, as it contains NAS credentials.

## Management commands

| Command | Purpose |
| --- | --- |
| `sudo plex-nas status` | Show Plex and storage status. |
| `sudo plex-nas configure` | Run the NAS setup wizard. |
| `sudo plex-nas edit` | Edit the existing configuration. |
| `sudo plex-nas restart` | Reconnect storage and apply settings. |
| `sudo plex-nas test` | Test the storage connection. |
| `sudo plex-nas logs` | Show recovery logs. |
| `sudo plex-nas live` | Follow live recovery logs. |
| `sudo plex-nas plexlogs` | Show Plex logs. |
| `sudo plex-nas start` | Enable automatic recovery. |
| `sudo plex-nas stop` | Disable recovery and stop Plex. |
| `sudo plex-nas version` | Show the installed manager version. |

## Automatic recovery

Healthy storage checks default to 60 seconds, retries to 15 seconds, and transient failures on a correctly mounted, safe share require three consecutive failures before stopping Plex. Missing or unsafe mounts stop Plex on the next due check; the recovery manager retries storage and resumes Plex when safe. The CIFS echo interval defaults to 10 seconds, and authentication failures are backed off up to 15 minutes. These are configured intervals, not guaranteed recovery times.

[Back to documentation home](../README.md)
