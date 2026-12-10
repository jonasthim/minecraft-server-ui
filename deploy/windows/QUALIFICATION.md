# Native Windows qualification (pending)

No native Windows execution environment has been established or provided for
this session. The code and
installer are unqualified on Windows 10, Windows 11 and Server 2019+. Cross builds
only check compilation. Do not mark Task 05 accepted until each supported family
has a recorded native execution report.

The command now dispatches `launch` to `runLaunch` and wraps serving with
`runNativeService`. Startup reconciles/waits prior JVMs with `Autostart(nil)`;
providers do not yet supply validated installed launch specs, so actual automatic
starts remain pending. Shutdown drains HTTP, then stops jobs and JVM launchers
concurrently with an independent 110-second context before DB close and SCM
return. A service StopPending response does not itself prove JVM exit. Before
provider jobs integrate, jobs must support paused startup admission so dispatch
cannot race native/instance reconciliation. A future autostart resolver must
verify installation, canonical DB config and runtime; stale launch.json alone
is insufficient.

Install with elevated Windows PowerShell 5.1 or PowerShell 7, a dedicated account
with Log on as a service, and `install.ps1 -Binary <absolute-exe> -Credential
(Get-Credential)`. Use local encrypted storage and restrict the entire data tree;
Go 0600 modes do not establish Windows ACLs. Administrator memberships and service
logon rights must be checked on the host before starting. Bind the HTTP listener
to loopback or configure the approved authenticated origin/reverse proxy.

## Installer lifecycle verbs

`install.ps1` takes `-Action Install|Upgrade|Check|Uninstall|Recover`; the
default `Install` keeps the original parameters and behaviour. Run every verb
from an elevated session. No verb reads, rewrites or rewinds data directory
contents except `Uninstall -RemoveData -ConfirmRemoveData`, and no verb takes a
backup: create a manager backup before `Upgrade`.

- `Install -Binary <exe> -Credential (Get-Credential) [-DataDir] [-UpdaterBinary]`:
  first install. Refuses when the `MinecraftUI` service exists. Before
  creating anything, Install (and Recover when it recreates the service)
  refuses a data directory that is a drive or share root, an 8.3 short name,
  the Windows, Program Files, ProgramData or Users directory, anything inside
  Windows, Program Files, the install directory or
  `C:\ProgramData\MinecraftUIUpdate`, an ancestor of those, a path with a
  reparse-point ancestor, or an existing non-empty directory that is neither
  the canonical data directory nor holds `manager.db` (the same guard
  `Uninstall -RemoveData` uses). Any junction, symbolic link or mount point
  anywhere in a pre-existing data tree, or in the updater-state tree when
  `-UpdaterBinary` is given, is a hard failure before any change.
  Install and Recover revoke any other principal (for example an earlier
  service account) across both trees in a fixed order: (1) stop the probe and
  terminate every process of the old and new service-account SIDs; (2) lock
  each root to a protected Administrators/SYSTEM DACL owned by Administrators;
  (3) walk every entry without following reparse points (re-checked before
  each enumeration; icacls per entry with `/L`, never `/T`), removing stale
  explicit ACEs and moving stale ownership to Administrators (under Program
  Files only Administrators/SYSTEM may own an entry or hold an explicit ACE,
  including for the current account); (4) grant the
  current account on the root only (RX on Program Files, Modify on data),
  reaching children by inheritance. With no process of either account running
  and the root locked first, the walk cannot be raced by an unprivileged
  account. Step (1) also terminates every non-administrator account that owns
  or holds an explicit ACE anywhere in the data tree (for example a user who
  pre-created it); afterwards those processes are terminated again and the
  whole data tree is verified (no reparse point, no foreign owner or explicit
  ACE). A link appearing during the walk fails the verb with the root left
  locked to Administrators. With `-UpdaterBinary`, a pre-existing
  `C:\ProgramData\MinecraftUIUpdate` (kept by Uninstall or pre-created by
  another user) is never reused as found: after the same refusal and
  termination, its root is locked and every entry below it (per entry, `/L`,
  never `/T`) gets Administrators ownership and `icacls /reset`, so only the
  inherited Administrators/SYSTEM ACEs remain, protected DACLs included; the
  tree is then verified. If the account
  changes while manager private maintenance directories exist, their explicit
  ACL names the old account and the manager will refuse them until reviewed.
- `Upgrade -Binary <exe> [-UpdaterBinary <exe>]`: before touching anything,
  requires the installed service with the installer command line, a valid
  service `Environment`, no pending native self-update journal
  (`C:\ProgramData\MinecraftUIUpdate\activation.json`), and a new x64 PE image
  that answers `version` with `minecraft-ui <version>` within 15 s. It then
  stops `MinecraftUI`, `MinecraftUIUpdateProbe` and `MinecraftUIUpdater`
  (bounded 180 s each), waits up to 120 s for every process running from
  `C:\Program Files\MinecraftUI` (manager and launchers) to exit, keeps the
  current image as `minecraft-ui.exe.install-previous`, stages the new image as
  `.install-next` inside the protected directory, verifies SHA-256, resets the
  file to the inherited ACL with Administrators ownership and renames it into
  place. It starts the service and polls `http://<MINECRAFT_UI_ADDR>/healthz`
  (default 90 s, `-HealthTimeoutSeconds`). On failure it restores the previous
  image the same way, restarts and health-checks it, and exits 1 ("Rolled
  back"); if rollback also fails it exits 2 and names `-Action Recover`. The
  self-updater's own `.previous`/`.next` scratch names are never used because
  the updater refuses activation while they exist.
- `Check`: read-only. Reports PASS/FAIL for the service, command line, account
  (not LocalSystem/LocalService/NetworkService/RID-500, not a direct member of
  local Administrators), `Environment`, runnable executable and version,
  protected ACLs (service account RX without write/delete on Program Files and
  the executable, Modify on data, no other principals or deny rules), updater
  and probe identities when installed, every entry under Program Files owned
  by Administrators/SYSTEM with no other explicit ACE (except the account's
  root RX grant), pending updater journal, leftover
  `.install-next` staging, Running state and `/healthz`. Exits 1 on any FAIL; a
  stopped service is a failure. Nested group or domain-policy privilege is not
  evaluated.
- `Uninstall [-RemoveData -ConfirmRemoveData]`: stops and waits for the three
  services and installed processes (aborting before any deletion if they do
  not stop), deletes the services, waits until SCM no longer lists them and
  removes `C:\Program Files\MinecraftUI`. The data directory and
  `C:\ProgramData\MinecraftUIUpdate` are kept and listed unless both switches
  are given; `-RemoveData` alone is refused without changes, and only the
  canonical data path, a directory containing `manager.db` or an empty
  directory that passes the Install data-path guard is deleted.
  Before deleting, it stops the services, terminates remaining processes of
  the service account SIDs (never the invoking or Administrators-member SIDs),
  locks each root to Administrators/SYSTEM and strips every other principal's
  explicit ACEs and ownership below it, so no unprivileged account can swap
  entries during the delete. Deletion then walks the tree without following
  reparse points (re-checking each directory right before enumerating it):
  junctions and symbolic links are removed as links, never recursed into.
  Idempotent; partial outcomes are listed and exit 1.
- `Recover [-Binary <exe>] [-Credential (Get-Credential)]`: no-op when the
  manager is running and healthy. Otherwise stops the service, replaces a
  missing or unrunnable `minecraft-ui.exe` from `-Binary` or
  `minecraft-ui.exe.install-previous`, recreates a missing service (requires
  `-Credential`, existing data directory that passes the Install data-path and
  reparse-point checks; reapplies install ACLs and the updater
  dependency; address resets to `127.0.0.1:8080`), then starts and
  health-checks. Refuses while a native self-update journal is pending.

`.github/workflows/windows-installer.yml` runs
`deploy/qualification/windows-installer.ps1` on hosted `windows-2022` and
`windows-2025`: Install with `-DataDir C:\` or `%SystemRoot%` and Recover with
`-DataDir C:\` refused with no installation and unchanged ACLs, install v0.0.1, Check (Windows PowerShell 5.1 and pwsh 7),
non-PE upgrade refused with the manager PID unchanged, upgrade to v0.0.2
(version asserted from the executable and the service log
`native service starting` record), upgrade to a fixture that answers `version`
then exits 1 (rollback to v0.0.2 asserted), Recover after deleting the
executable, Recover after deleting the service refused while a junction to an
outside sentinel sits in the data tree (service, data ACL, junction and
sentinel unchanged), then, with the junction removed, Recover using a second
account (no entry of the tree may still be owned by or grant the first
account, including a fixture file it owned), idempotent Recover, Uninstall
keeping data (twice), Install onto kept data refused with a planted junction,
reinstall onto kept data, Uninstall -RemoveData under
Windows PowerShell 5.1 with a planted junction and file symlink pointing at an
outside sentinel (sentinel must survive), an updater Install refused with a
junction in a pre-created `C:\ProgramData\MinecraftUIUpdate\stages`, and an
install with the updater/probe services over data and updater-state trees
pre-created as owned by another local non-administrator with a foreign ACE on
each `stages` directory (protected in the state tree): afterwards that account
owns nothing and holds no ACE in either tree, the state tree carries only
Administrators/SYSTEM and `stages` inherits again; followed by Check and
Uninstall -RemoveData. It does not exercise updater activation, upgrade with
`-UpdaterBinary`, physical hosts, Windows 10/11 client editions or game
workloads.

For each Windows family, record OS build, architecture, binary SHA-256, Java
version/hash, Minecraft tuple, paths including spaces/Unicode, and results of:

1. Install as the dedicated account. Start two distinct instances and verify
   identity.json PID is Java, LauncherPID is the launcher, console output persists,
   stdout/stderr stay bounded, commands reach stdin and readiness stays separate.
2. Deliberate stop: server receives stop, saves, exits; launcher records deliberate
   exit. Confirm no scheduled retry. Server ignoring stop: confirm bounded force,
   process Wait, forced flag and surfaced error.
3. Stop-Service: confirm StopPending while graceful save/exit happens, then STOPPED
   only after both JVM and launcher have exited. Confirm former ports can bind.
4. Restart-Service: verify old JVM creation identity ceased before autostart of
   enabled instances. Disabled instances stay stopped. Kill the manager process:
   parent pipe EOF must produce the same graceful stop and Wait behavior.
5. Kill launcher during an active lease: suspended-before-containment job setup
   must prevent a JVM escaping, and kill-on-close must clean up descendants.
   Manager-only crash must keep launcher watchdog alive until save-on delivery.
6. Simulate stale PID/old boot identity, inaccessible process image and unavailable
   boot GUID query. No foreign PID may be signalled; unverifiable state must block
   autostart. Probe boot GUID availability under the actual service account.
7. Fill JVM stdin without reading: writes must fail promptly and save-on retries
   remain bounded/visible. Verify PIPE_NOWAIT setup on this Windows family.
8. Upgrade: use `install.ps1 -Action Upgrade`, which stops and waits for
   STOPPED plus old JVM/launcher exit before replacing the executable and
   rolls back on failed health. Verify autostart of enabled instances with
   running games. Never overwrite a running Windows executable.
9. Test concurrent stopped edits/start, token rejection, private ACL access denial,
   long/Unicode paths and argv quoting without shell interpolation.

The Windows process identity binds the boot GUID, creation FILETIME and image
path. Win32 has no stable documented remote cwd API; the private launcher record
and authenticated identity-bound control carry the working directory. This limit
must stay explicit in the review and host evidence.

## Current security boundary

The JVM currently runs as the same Windows account as the manager. Job Objects
provide lifetime containment; they do not provide a credential or filesystem
security boundary. No restricted token or per-instance ACL isolation has been
implemented or qualified. A JVM/mod/plugin can access manager.db and other
instance files wherever that service account has permission. Restricting the
data tree from other accounts does not isolate games from their manager or each
other. This limitation must be resolved/reviewed before claiming instance
security isolation on Windows; the current cross build cannot establish it.

Production launch now verifies managed runtime provenance/inventory and immutable
provider artifacts/argv offline. All LaunchSpec.Env overrides are rejected until
a typed policy is approved. These checks do not change the same-account access
limitation. EOF/SCM recovery failures now yield a nonzero launcher result even if
the JVM exits zero; native tests must confirm SCM shutdown reports such failures
and waits for final bookkeeping.
