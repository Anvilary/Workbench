# Anvilary Workbench on Ubuntu

Open **Workbench** (**Anvilary Workbench**) from the application menu, or run `anvi-bench desktop` (`workbench` is an alias). The desktop
launcher opens the verified running release in the existing Electron profile.
It uses the user service and starts the current release if it is stopped. It
does not activate a staged release. `pnpm desktop` starts a development fixture.

## Update an existing installation

For packaged installations (`v0.9.0+`), `anvi-bench update` stages new releases without altering the running release's lifecycle helpers or desktop runtime version, and `anvi-bench restart` (or `anvi-bench rollback`) automatically syncs helpers, launchers, systemd unit wrappers (`node-exec`), and desktop assets only after the target release passes authenticated readiness verification.

When updating an older pre-release source checkout whose installed helpers predate automatic helper syncing, install the helper update once from the reviewed source checkout or run `scripts/install/install.sh`:

```sh
sh scripts/workbench/install.sh --integrate-desktop
systemctl --user is-enabled workbench.service workbench-ptyd.service
```

This updates the command helpers (`anvi-bench` and `workbench`) and **Workbench** launcher, installs the icon as
`workbench`, and enables both existing user services at login. It does not
replace the unit files, start or restart either service, install a system
package, or migrate workspace data. It also works after a full poweroff: the
services start after login. Workbench does not launch a window at login. If the
launcher runs before the backend is ready, it requests an idempotent start and
waits for authenticated readiness.

Once the release is on the approved channel, stage and activate it:

```sh
anvi-bench update --no-restart
anvi-bench status
# Finish work, close live terminals and quit the old Workbench window.
anvi-bench restart
anvi-bench status
anvi-bench desktop
```

Do not use `--force` for this promotion. A changed PTY supervisor can only
be restarted safely with no live sessions. Quit and reopen the desktop once
to load the new Electron main process; on ordinary backend restarts the
candidate reconnects and retains its live browser pages.

## Runtime installation

`workbench-electron-<version>` packages are co-installable under `/opt/workbench-electron/<version>/` (containing the Chromium binary, SUID `chrome-sandbox`, and AppArmor `userns` profile), keeping previous versions intact for rollback even after upgrading to a newer Electron release. For packaged installations (`install.sh`), matching `.deb` runtimes are installed cleanly via `sudo apt-get` only when missing; for source checkouts, `sh scripts/workbench/install.sh --desktop` builds and installs the matching `.deb`. `anvi-bench update` and `anvi-bench rollback` refuse to stage or switch to a desktop release if its required `/opt/workbench-electron/<version>` runtime is missing or invalid.

## Profiles and rollback

The launcher passes the local service URL through the child environment
and uses the private `${XDG_DATA_HOME:-$HOME/.local/share}/workbench-desktop`
profile. Existing provider cookie partitions and tab IDs are preserved.
Other sites use a separate persistent partition.

Retain the previous release and its Electron runtime. With no incompatible
browser data, `anvi-bench rollback` verifies and activates the previous healthy
release. If a new Browser **Other** tab has been saved, a v1-only target
may be unable to read `agency-web-tabs.json` or its backup. Workbench refuses
that rollback. Use a compatible release, or archive both files and
explicitly migrate the store before downgrading. Do not delete the desktop
profile to roll back.

See [startup acceptance](startup-acceptance.md) for the acceptance checks.
