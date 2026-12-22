# PlexInstaller v1.5 verification

## Completed local checks

The installer and generated manager parse as Bash. A non-root, disposable Linux test fixture exercised:

- Storage health intervals, transient failure threshold, recovery and authentication backoff.
- Rejecting read/write mounts under a read-only policy and rejecting missing mount security flags; unsafe mounts bypass the grace period.
- Standalone installation flow with no prior managed version, using simulated package and systemd operations.
- Upgrade with a byte-identical existing NAS configuration, previous timer and Plex running state, and no package-manager invocation.
- Injected failure in both initial install and upgrade, restoring managed file contents and prior service state.
- Exactly one expected primary signing key required, rejecting additional or wrong primary keys.

- Online bootstrap checks dependency installation order and rejects each modified download before executing it. Firewall selection and download occur only after successful Plex and NAS setup; choosing No or a failed core installation skips the firewall step.
- Firewall rendering validates explicit TCP/UDP port entries, rejects invalid/unrestricted networks and an uncovered current SSH session; mocked rollback restores the previous table, and confirmed changes are preserved.

Run `bash tests/run.sh` from the repository root to reproduce. The fake package manager does not prove the real Plex APT endpoint or installation. The tests do not start actual systemd services, mount CIFS, or establish live playback.

- Existing-installation menu routes Update / Repair automatically according to health, Reconfigure, Uninstall and Exit; incomplete or unmanaged installs are refused. Updating the firewall preserves configuration and active rules.
- Simulated uninstall removes only managed files and the Plex package, preserves library and media fixtures and backups, refuses a foreign or busy NAS mount and unrelated package removals, and preserves managed files on a failed package removal.
- Mocked firewall uninstall preserves unrelated files/rules and backs up its managed files.

- Mocked health/repair checks distinguish healthy and missing components, repair missing packages and manager files, reinstall a missing Plex executable, restore enabled recovery while leaving disabled recovery off, and preserve existing configuration bytes. Unknown files or missing NAS settings block repair; injected failure restores managed files. The bootstrap rechecks health and refreshes existing firewall code without applying rules. The change report compares managed files to their backups and distinguishes restored, updated, unchanged, and preserved items.

- NAS failure prompts accept Retry or Skip explicitly, reject invalid input, and preserve the read-only access default. Automated recovery after successful setup is unchanged.

## Debian installation finding

A real Debian installation successfully downloaded and verified PlexInstaller, installed the dependencies, verified the Plex APT repository, and downloaded Plex Media Server 1.43.6.11212. The vendor's pre-install check rejected the temporary full-service systemd mask and the installer reported successful managed-file rollback. The candidate now uses a transient systemd condition drop-in rather than a full-service mask. The regression fixture now models the vendor's full-override rejection, confirms the guard exists during simulated package install, and exercises rollback on both package-install and later failures. All local tests passed; the corrected fresh installation was reported working; NAS and firewall acceptance are still pending.

## Live acceptance before stable release

Use a disposable Debian systemd VM and an isolated SMB share (not production).

1. Fresh install without any old version. Confirm dependencies, signing key, Plex package, manager version, and service/timer state. Install in interactive mode and separately test `--no-configure`.
2. Configure a read-only NAS share. Confirm `findmnt -M /mnt/Plex -o SOURCE,VFS-OPTIONS`, Plex playback, claim flow, and that writes through the Plex user are denied. Confirm no network settings or unrelated fstab entries changed.
3. Interrupt storage briefly and verify playback is not unnecessarily stopped while the expected safe mount exists. Test prolonged disconnect, NAS reboot with delayed SMB availability, wrong credentials and exponential retry backoff, and automatic playback recovery. Do not use forced or lazy unmounts; a kernel D-state operation can resist user-space timeouts.
4. Reboot the VM with storage online and offline. Check recovery after storage returns. Confirm startup never accepts the wrong share or mount permissions.
5. Snapshot a v1.3 installation with a test library and saved config, then upgrade directly to v1.5. Verify config hash, Plex library/settings, unchanged Plex package version, existing service state, and playback. Simulate an interruption at managed-file replacement and verify rollback; do not expose configuration backups or their credentials.
6. Perform a normal official APT package update on the isolated VM; confirm the systemd drop-in still gates Plex startup and media is accessible.

7. On the test VM, run the main command again; exercise Update, both Reconfigure choices, cancellation, and Uninstall followed by a fresh install. Verify local Plex library data and the remote NAS remain intact, test firewall retention/removal separately, and confirm a busy mount or unrelated APT dependency blocks removal.

8. Exercise the health check on a working disposable VM. Remove a known managed file and a disposable dependency, then run Repair; compare saved config hashes and firewall status. Test Plex package repair and an unsafe/missing config refusal. The fixture cannot verify the real vendor APT package or actual systemd/nftables state.

Managed-file/service rollback is attempted on handled errors and INT/TERM. APT packages are not downgraded, and power loss/SIGKILL requires inspection and recovery from the root-only backup or VM snapshot. The installer reports rollback failures rather than claiming success. The NAS wizard runs after the core setup commits, so cancelled or failed initial NAS configuration leaves the manager installed and can be retried.

Optional firewall acceptance: on a disposable Debian VM with console access, check real nftables syntax, client/SSH access from allowed networks, denied access from other addresses, IPv4/IPv6 DHCP/reboot behavior, timed rollback with no confirmation, retry/skip after successful rollback, live-rule summary, modifying or retaining previously saved and detected IPv4 networks, successful apply and persistence across reboot, and disable. Existing firewall configurations must remain untouched. The local tests do not exercise real kernel nftables or a live SSH connection. The prompt tests cover firewall selection after successful core setup, skipping after core failure, choosing or skipping the optional firewall, explicit flags, interactive optional firewall default Yes; unattended installation default No, automatic guided configuration without opening an editor, and advanced editor access only on request. Mocked interface detection tests cover automatic SSH source/port detection (including an unambiguous console listener), connected IPv4 CIDRs (IPv6 suggestions hidden), one shared allowlist, default-Yes bulk and individual approvals, default-Yes temporary apply with explicit KEEP, manual IP entry, and safe decline or EOF.

Do not deploy to a production VM until these live tests pass.
