# PlexInstaller verification

PlexInstaller is a standalone native Plex installation for Debian/systemd. The validation gates distinguish safe local tests from live VM acceptance.

## Automated checks

From the repository root on a disposable Debian Linux test environment, as a normal user:

```bash
bash tests/run.sh
```

The suite parses the Bash scripts and embedded NAS manager. It uses isolated fixtures for package and service operations, mount verification and recovery, firewall transaction and boot behavior, and real terminal input editing. The tests do not apply rules to the host, mount a real share, start host services, or modify the host package database. A native APT hook test uses an isolated package database, synthetic package and fake dpkg to confirm rejection before package changes.

Coverage includes:

- Verified downloads and consistent installer pin; official repository candidate origin and unique SHA-256; actual APT protocol guards reject unauthorized Plex archives or removal of Plex/SSH while allowing ordinary dependency removals.
- Fresh installation upgrades Debian first. Managed Update / Repair preserves NAS configuration and reports package, manager, and service changes. Repair restores recognized firewall drift from the confirmed rules, not pending allowlist edits, and refuses unsafe/unrecognized files.
- Mount identity, read-only and security flags, ownership and permissions, symlink and nonempty-directory rejection, and safe restart. Runtime configuration must be root-owned mode 600.
- NAS reconfiguration keeps the previous configuration until the candidate mount verifies; cancellation, handled signals and simulated abrupt process death restore prior configuration and service state using a durable journal.
- Reset and Uninstall preserve remote media, refuse unsafe or custom data paths, and require explicit confirmation before deleting local Plex metadata.
- Firewall proposal staging, decline/timeout/KEEP, recovery after failed persistence or rollback, retained restoration evidence, stale timer protection, reboot recovery, lock contention, and genuine setup failure propagation.
- Firewall health validation, confirmed/live rule comparison, boot enablement, unexpected drift and pending recovery journals.
- Case-insensitive choices, editable terminal inputs including Backspace/Delete, masked passwords, automatic IPv4 web URLs and menu lifecycle.

## Live acceptance before stable release

Use a disposable Debian systemd VM with an isolated SMB share and hypervisor console access. Take a VM snapshot before package upgrades or destructive reset tests.

1. **Fresh install:** run the main command on a clean VM; confirm APT upgraded Debian first, the installed Plex version is the official candidate, NAS manager and services exist, and the detected web URL is correct. Test a separate install with NAS configuration skipped.
2. **Storage:** configure an SMB share read-only. Confirm the mount at `/mnt/Plex` is the expected source, read-only and has `nosuid,nodev,noexec`. Confirm actual media playback, authentication, and that writes through the Plex user are denied. Test case-sensitive credentials and a share name containing spaces.
3. **Recovery:** temporarily interrupt the isolated NAS; test the brief-failure grace period, sustained outage, delayed NAS reboot, wrong credentials/backoff, and playback recovery. Check that an unsafe or mismatched mount never starts Plex. Do not force/lazy-unmount a busy share.
4. **Cancellation:** interrupt reconfiguration during typing and applying settings; verify previous NAS settings, mount and services return. On a disposable snapshot only, test abrupt interruption/reboot while a transaction is pending; verify the journal restores the original settings.
5. **Firewall:** approve trusted addresses, verify Plex and a new SSH connection, and verify another test client cannot access them. Decline a new proposal, confirm no saved/live drift, then allow a temporary change to time out; verify the previous settings and live rules are restored. Confirm KEEP persists across reboot. Test existing firewall refusal, optional disable and uninstall.
6. **Update / Repair:** run on the test VM. Verify actual Debian/Plex APT package changes, correct candidate version and restored Plex/NAS service state. Reboot if Debian requests it. Repair a known missing component, and verify configuration is preserved. APT operations are not downgraded by installer rollback.
7. **Reset/Uninstall:** verify Reset clears only local Plex identity/settings/metadata, keeps the installed package, NAS and firewall, and permits a fresh claim. Verify normal uninstall preserves library metadata and optional data removal affects only the verified default local directory. Verify firewall retention/removal separately.
8. **Reboot:** test the VM with NAS online and unavailable; verify firewall persistence and safe automatic recovery when the share returns.

The mocked regression suite cannot establish real playback, CIFS failure handling in the kernel, actual nftables lockout/rollback, or vendor APT package behavior on every supported Debian image. Record the exact tested revision and successful live results before publishing a stable release.

[Back to documentation home](../README.md)
