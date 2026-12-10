# Task 34 item 1 — parity audit reconciliation

Date: 2026-12-10. Baseline: `ff96677` (current HEAD of `feat/minecraft-ui`). Read-only audit. No source, ledger or evidence file was changed.

Inputs: the two frozen 2026-10-17 audits (`valheim-product-parity.md`, `valheim-delivery-parity.md`, both at `c13fb51`), ledger rows 26–34 and the integrator log in `docs/IMPLEMENTATION.md`, Task 26–33 reports, the approved design (`docs/superpowers/specs/2026-10-16-minecraft-server-ui-design.md`), the parity completion plan (`docs/superpowers/plans/2026-10-17-valheim-parity-completion.md`), `AGENTS.md`, and the shipping code under `web/src`, `internal`, `deploy`, `release` and `.github/workflows`. Each classification was checked against the code, not only the ledger.

Labels:

- **CLOSED**: the capability ships now.
- **QUALIFIED**: real native and/or game evidence exists.
- **STILL MISSING**: accepted scope that is still absent.
- **APPROVED DIFFERENCE**: excluded by a cited rule.
- **OWNER GATE**: blocked only on owner action.

Several audit rows mix two things: a capability that now ships, and successful real-world evidence for it that still does not exist. For those rows this report writes **CLOSED (capability); UNPROVED (evidence)**. Missing evidence never makes a capability gap count as closed, and a missing capability is never relabelled as a qualification gap. The unproved items are listed separately under "Remaining qualification".

Game evidence (G): `task33-game-matrix.md`, runs at `44c9b2b` and reruns at `dcef441`, on GitHub-hosted Ubuntu 24.04 and Windows Server 2022. Every tuple ran empty DB → admin → official server and Temurin install → start → headless protocol client join → acknowledged online backup → deliberate stop → restore with a safety backup → reconnect → manager restart → 65 s without an automatic restart. The run covered 12 tuples. Paper 1.21.10 fails on Windows: the second stop is forced. Client gameplay on 26.3 is not qualified because that tuple ran server-only.

## Product parity audit (`valheim-product-parity.md`)

| Audit item | Classification | Evidence / remaining gap |
|---|---|---|
| P0 First usable server: install → ready → client join (unproved) | QUALIFIED (Ubuntu 24.04, Windows Server 2022) | G covers the whole flow. Still not covered: Ubuntu 22.04 game runs (the tuples were added to `.github/workflows/installed-game.yml` at `6815ee4`, but no run is recorded), Paper on Windows (fails), Windows 10/11 and Server 2019 (owner gate). |
| P1 Dashboard: live process/readiness/player/resource state on cards, aggregate strip | CLOSED | Task26: `features/instances/live.tsx` `LiveFacts`, fleet polling, unknown/stale totals; `InstancesPage.tsx:46`. Covered by actual and intercepted checks (`task26.md`). |
| P1 Dashboard: host CPU/memory/disk strip | APPROVED DIFFERENCE | Ledger ruling of 2026-10-17 under "Active parity completion": no host metric endpoint is implied, and JVM counters must not be presented as host health. |
| P1 Dashboard: card lifecycle controls, manager-version/update summary | STILL MISSING | Each card has only an "Open server" link (`InstancesPage.tsx:46`). Start/stop exists only inside the instance layout. The Servers page shows no manager version or update availability. |
| P1 Dashboard: loads once plus manual refresh | CLOSED | Bounded 15 s fleet polling in `live.tsx` (Task26). |
| P1 Persistent instance context and routed tabs | CLOSED | `features/instances/InstanceLayout.tsx`: persistent header, `LifecyclePanel` and section `NavLink`s around an `Outlet`. Nested routes in `App.tsx:37-50`. Shell has a server selector (`layout/Shell.tsx`). Task26. |
| P1 Configuration: typed form, visible refusal (verified) | CLOSED | Unchanged; still present. |
| P1 Configuration: running deferred save / restart flow | CLOSED | Task31D2: `features/instances/PendingSettingsPanel.tsx` saves a draft while the server runs and applies it on the next managed start (`task31d2-ui.md`, `task31d2-backend.md`). |
| P1 Configuration: edit is administrator-only, stopped-only for applied edits | APPROVED DIFFERENCE | Task31D2 adjudication in the parity plan: drafts need fresh administrator authorization; port, world, version, Java and EULA keep their stopped or strict workflows. |
| P1 Configuration: advanced properties are key/value rows, not typed controls | STILL MISSING | `InstancesPage.tsx:103` still renders free name/value rows for `config.extra`. No ruling excludes typed controls. |
| P1 Configuration: successful save and gameplay readback (unproved) | CLOSED (capability); UNPROVED (evidence) | G creates an instance with a set config, but it does not edit settings or read them back in-game, and does not apply a draft. |
| P1 Console: filter, follow-to-tail, highlighting, download | CLOSED | Task27: `features/console/ConsolePage.tsx`; `web/tests/console-parity.mjs`. |
| P1 Console: stored-log file picker and cross-file search | APPROVED DIFFERENCE (plan level) | The parity plan's Task27 scopes this to bounded retained-history browsing and download, and says "Do not expose arbitrary raw log paths". The integrator accepted this. The design does not exclude it; adding it would be new scope. |
| P1 Console: real game logs / readiness / command acknowledgement (unproved) | QUALIFIED | G checks console acknowledgement, readiness and save evidence for every tuple. Forge/NeoForge, 26.3 and Paper parsing defects were fixed in the process (`task33-game-matrix.md`). |
| P1 Content: 20-result cap, no paging | CLOSED | Task31B: offset paging for content and pack projects and releases (`features/content/CatalogBrowser.tsx`, `ContentPage.tsx`, `modpacks/ModpacksPage.tsx`). |
| P1 Content: dependency-resolution plan | CLOSED (guided) | Task31B: exact-identity dependency navigation with a strict preview for each step. |
| P1 Content: automatic multi-project dependency resolver | APPROVED DIFFERENCE | Design §Content: "Do not assert compatibility from a filename or catalog listing alone". The plan asks for explicit planning within strict compatibility. `task31b.md` states the limits. |
| P1 Content: real provider → installed addon/pack → game launch (unproved) | CLOSED (capability); UNPROVED (evidence) | G installs no mods, plugins or packs. The Forge/NeoForge descriptor limits documented in `task16.md` and `task17.md` remain. |
| P1 Backups: retention policy editor | CLOSED | Task31D1: `features/backups/RetentionPolicyPanel.tsx`; per-instance policy with zero meaning disabled; manual and safety backups stay protected (`task31d-retention.md`). |
| P1 Backups: online capture/save-on, download, safety restore (unproved) | QUALIFIED | G: acknowledged online backup without replacing the process, archive download headers, stopped restore with a fresh safety backup, restored marker or `level.dat`. Legacy 1.12.2 layout defect fixed. |
| P2 Jobs: header activity indicator / contextual drawer | CLOSED | Task31A: `JobActivity` is mounted in `layout/Shell.tsx`. |
| P2 Jobs: instance/status filters, exact-job links | CLOSED | Task31A: `/jobs?job=<id>` drawer and filters (`features/jobs/JobsPage.tsx`). `jobHref` is used by lifecycle, console, backups, content, modpacks, players, schedules and updates. |
| P2 Players: action/prefill from an observed player | CLOSED | Task31A: prefill in `features/players/PlayersPage.tsx` (lines 103, 110). It does not infer a UUID. |
| P2 Players: real join/leave/list mutation/kick (unproved) | CLOSED (capability); UNPROVED (evidence) | G proves a real join and reconnect. It does not exercise whitelist, ban, op or kick mutations, player history or the players API. |
| P2 Metrics: trend charts integrated into overview | CLOSED | Task26: inline SVG charts with gap breaks in `features/metrics/MetricCharts.tsx`; compact trends on the overview. |
| P2 Events: player/time/type filtering | CLOSED | Task31C: name, message, type and UTC-range filters in `features/game-events/GameEventsPage.tsx`. Player join-history sessions in `PlayersPage.tsx` remain paged without filters. |
| P2 Metrics/events: real JVM/client correlation, death/advancement coverage (unproved) | CLOSED (capability); UNPROVED (evidence) | G does not read metrics or game events. |
| P2 Map: fixed 480 px canvas, no pointer pan or wheel | CLOSED | Task31C: pointer drag, wheel zoom and a responsive displayed canvas in `features/map/MapPage.tsx`. |
| P2 Map: real saved-world / position flow and version matrix (unproved) | CLOSED (capability); UNPROVED (evidence) | G does not render the map. The harness report lists `full-map-addons` as not qualified (`deploy/qualification/game_api.py:1368`). |
| P2 Schedules: presets / humanized cron | CLOSED | Task31C: presets and a timing preview in `features/schedules/SchedulesPage.tsx`. |
| P2 Schedules: real scheduled operation and crash/restart sequence (unproved) | CLOSED (capability); UNPROVED (evidence) | G proves a deliberate stop is not restarted (65 s). The crash-retry injection was added to the harness at `ff96677` with no recorded run. No scheduled job has been run against a real game. |
| P2 Theme selector | CLOSED | Task26: System/Light/Dark `Select` in `layout/Shell.tsx`, persisted. |
| P2 Breadcrumbs | STILL MISSING (low) | No breadcrumb component. The Task26 persistent instance header and section navigation cover location context; the integrator may rule that sufficient. |
| P2 Command palette / shortcut help | STILL MISSING (low) | No palette or shortcut-help component in `web/src`. No ruling excludes it. |
| P2 Audit detail/change rendering | CLOSED | Task31A: recorded `details` disclosure in `features/auth/AuditPage.tsx`. |
| P2 Release discovery and notes | CLOSED | Task32A: `features/selfupdate/SelfUpdatePage.tsx` and `internal/selfupdate/discovery.go` (latest stable, notes, comparison). |
| P2 Update banner / availability notification | STILL MISSING | Discovery runs only when an administrator explicitly checks on `/settings/update`. There is no periodic check in `discovery.go` and no app-wide banner in `Shell.tsx`. |
| P2 Restart/reconnect UX after activation | CLOSED | Task32A: `useActivationReconnect.ts`. |
| P2 Self-update needs a typed exact version | CLOSED | Task32A: a discovered version can be selected. The signed exact-version check is still required. |
| P2 OIDC with a controlled provider (unproved) | CLOSED (capability); UNPROVED (evidence) | No real-provider OIDC run is recorded. |
| P2 External notification delivery (unproved) | CLOSED (capability); UNPROVED (evidence) | No enabled real-provider delivery is recorded. |
| P2 Signed-release activation/rollback (unproved) | QUALIFIED (fixture-signed) | Task32B run 39047676665 on Ubuntu 22.04/24.04 and Windows Server 2022: activation, failed-health rollback and interrupted recovery (`task32b-three-host-native-success.md`). Production-signed release: owner gate. |

## Delivery parity audit (`valheim-delivery-parity.md`)

| Audit item | Classification | Evidence / remaining gap |
|---|---|---|
| Obtain a shipping application without build tools | OWNER GATE (Linux); STILL MISSING (Windows) | Linux: `minecraft-ui-prepare.sh --version latest --install` through `release/outer/templates/linux.sh.tmpl` and the bootstrap (`docs/linux-installer.md`). It needs a published release. Windows: `windows.ps1.tmpl` only prepares inputs ("Never installs"), so there is no end-user install path. `README.md` still starts from a source build. |
| Versioned archives and installer assets | CLOSED | Task29: `release/candidate`, `release/cmd/{package,verify}`, `.github/workflows/candidate-packages.yml` (retained artifacts). Candidate run 39028355162. |
| Publish releases through reviewed gates | STILL MISSING (workflow) + OWNER GATE (key, authorization) | `.github/workflows/release-qualification.yml` runs the checker, then exits 1. No signing or publishing workflow exists that could consume an owner-held key. |
| Download and verify an install | CLOSED (Linux) / STILL MISSING (Windows) | Linux bootstrap resolves and authenticates signed metadata (`release/bootstrap`, Task30). On Windows, `deploy/windows/install.ps1` still takes a local `-Binary`. |
| Linux installation substrate | QUALIFIED | Task28 run 39027670987 (installed manager, Ubuntu 22.04/24.04). Task30 installer run 39069774439 at `3f22bb4` (`task30-linux-qualification.md#accepted-ubuntu-installer-milestone`). |
| Windows installation substrate: account/logon bootstrap | STILL MISSING | `install.ps1` requires an existing dedicated account credential and leaves logon rights and service start to the operator (lines 1-3, 41). Manager SCM smoke qualified on Windows Server 2022 (Task28) with a harness-created account only. |
| Repeat installer to upgrade safely | QUALIFIED (Linux); STILL MISSING (Windows) | Linux: upgrade, unhealthy-upgrade rollback and retained retry in run 39069774439. Windows: `install.ps1:23` throws if the service exists. `internal/install/entry_other.go` refuses every non-Linux installer command. |
| Installer check and uninstall | QUALIFIED (Linux); STILL MISSING (Windows) | Linux: `selfupdate install check` and `install uninstall` with retained data, idempotent (run 39069774439). Windows: neither exists. |
| Signed manager update verification | CLOSED | Unchanged. Already implemented at audit time. |
| Production update trust and bootstrap | OWNER GATE | Trust stays empty by design. A release-owner Ed25519 key and the trust bootstrap identity are required (`docs/RUNBOOK.md` §Manager update trust). |
| Manager activation and recovery | QUALIFIED | Task32B run 39047676665 (three hosts). Reboot/power-loss recovery is an accepted untested gap (user ruling of 2026-11-15). |
| Find new manager releases | CLOSED (manual discovery); STILL MISSING (periodic availability) | Task32A delivers manual discovery and notes. There is no periodic check or availability event (see the product table). |
| Automatic manager upgrade policy | OWNER GATE | The delivery audit lists it as an owner policy decision. It ships disabled. |
| Database-changing upgrades | QUALIFIED | `minecraft-ui manager-state migrate`, snapshot, verify and restore (`docs/RUNBOOK.md` §Stopped-manager schema migration). Native evidence is in the ledger's Task30 row and the integrator log (Task30L4B). The self-update itself still refuses schema changes by design. |
| Locked-out admin recovery | QUALIFIED | `docs/ADMIN-RECOVERY.md`. Task30C installed recovery run 39033415354 on Ubuntu 22.04/24.04 and Windows Server 2022. |
| Installed service smoke in CI | CLOSED | `.github/workflows/installed-manager.yml` (Ubuntu 22.04/24.04, Windows 2022), `linux-installer.yml`, `installed-updater.yml`, `installed-game.yml`. A Windows installer lifecycle smoke cannot exist until the Windows installer lifecycle does. |
| Browser and dependency security gates | STILL MISSING | `.github/workflows/ci.yml` has no govulncheck, no npm audit and no browser job. The `web/tests/*.mjs` suites are not run in CI. |
| Operator documentation | STILL MISSING (partial) | Present: `docs/linux-installer.md`, `docs/ADMIN-RECOVERY.md`, `docs/RUNBOOK.md` (snapshot, migration, trust, activation). Absent: beginner install-to-operation guide, reverse-proxy recipes (no Caddy/nginx/proxy text in `docs/`) including streams, firewall guidance, Windows install/upgrade/uninstall guide, release-download instructions. `deploy/windows/QUALIFICATION.md` and `README.md` status text is stale (see the disagreements below). |
| Native Linux `ProtectKernel*` / implicit NoNewPrivileges risk | CLOSED / QUALIFIED | Task28 removed the conflicting options (`deploy/linux/minecraft-ui.service:26-30`). The helper was proven inside the service on Ubuntu 22.04/24.04 (run 39027670987). Debian is out of scope (ruling of 2026-11-15). |
| Packet A: release artifact producer | CLOSED | Task29 (see above). |
| Packet B: install/upgrade/check/uninstall | QUALIFIED (Linux) / STILL MISSING (Windows) | See above. |
| Packet C: installed delivery CI and real-game matrix | QUALIFIED (partial) | Task28/30/32B, plus G on Ubuntu 24.04 and Windows Server 2022. Not covered: Ubuntu 22.04 game runs, Paper on Windows, crash/reboot game recovery, competing-write and role/redaction failure injection. Windows 10/11 and Server 2019: owner gate. |
| Packet D: stable release discovery | CLOSED (manual); STILL MISSING (periodic/notification) | See above. |
| Packet E: operator recovery and public handoff | CLOSED (admin CLI, migration); STILL MISSING (docs, CI gates) | See above. |
| Packet F: production signing and publication | OWNER GATE + STILL MISSING (publish workflow) | See above. |

Excluded by the design and `AGENTS.md`, so not counted as gaps: Valheim game mechanics, SteamCMD/BepInEx, cartography layers, world upload/switch/reset, remote backups, Docker, Bedrock, existing-server import, mandatory add-ons, client-pack export, and Debian (ruling of 2026-11-15).

## Remaining qualification (capability ships, evidence absent; not capability gaps)

1. Paper on Windows: the second deliberate stop is forced at 90 s. Paper cannot be claimed on Windows until this is fixed and rerun.
2. Intermittent native stop probe (`broker_invoke`) and slow post-restart Windows readiness (Task33A).
3. Ubuntu 22.04 game matrix: a release target, wired at `6815ee4`, with no recorded result. Windows Server 2025 runs are also wired with no result.
4. Real-game crash recovery: three retries in ten minutes with increasing delays, injected at `ff96677`, with no recorded result.
5. Not covered by G: real mod/plugin/pack install and launch, player list mutations and kick, map, metrics and death/advancement observation, scheduled operations, game version update and rollback transactions, draft-settings apply, OIDC, external notifications, and the design's failure injections (download/hash/traversal, competing file changes, role and audit-redaction checks against the installed product).
6. Microsoft-authenticated and graphical client play, and 26.3 client gameplay.

## Remaining 1.0 work (STILL MISSING only, priority order)

1. **Windows installer lifecycle.** It needs account and logon bootstrap, release-fetching authenticated install, upgrade of an existing service, check, data-preserving uninstall and failure recovery. Locations: `deploy/windows/install.ps1` (first install only, refuses an existing service, needs a prepared account), `release/outer/templates/windows.ps1.tmpl` (prepare only), and `internal/install/entry_other.go` (refuses every non-Linux command). It also needs a hosted Windows Server 2022 installer-lifecycle workflow, like `linux-installer.yml`.
2. **Operator documentation.** Needed: a beginner install-to-operation guide (download, verify, first admin, Temurin/EULA, firewall), reverse-proxy recipes including SSE streams, a Windows install/upgrade/uninstall guide, and corrected status text in `README.md` and `deploy/windows/QUALIFICATION.md`. Location: `docs/RUNBOOK.md` or new operator docs.
3. **Repeatable CI security and browser gates.** Add govulncheck, npm audit, and running `web/tests/*.mjs` in `.github/workflows/ci.yml`.
4. **Release signing/publishing workflow.** A protected workflow that consumes an owner-held signing key and publishes the verified candidate set. Today `.github/workflows/release-qualification.yml` ends with `exit 1`. This can be built now; using it is an owner gate.
5. **Release availability notification.** Add a periodic bounded latest-stable check plus an app-wide availability banner. Locations: `internal/selfupdate/discovery.go` and `web/src/layout/Shell.tsx`. Discovery must still never activate.
6. **Dashboard card actions and manager summary.** Add authorized start/stop on server cards and a manager version/update summary on the Servers page. Location: `web/src/features/instances/InstancesPage.tsx:46`.
7. **Typed controls for additional server properties.** Replace the free key/value rows. Location: `web/src/features/instances/InstancesPage.tsx:103`.
8. **Command palette / shortcut help, and breadcrumbs (low).** Location: `web/src/layout/`. Either implement, or have the integrator record a ruling that the Task26 persistent header covers them.

## Owner gates

- A production Ed25519 signing key held by the release owner, and the authenticated public-key bootstrap and rotation identity.
- Final stable publication authorization, followed by verification of the public install and of upgrading from a prior release.
- Windows 10/11 and Server 2019 hosts that are not GitHub runners, for Windows family qualification. GitHub provides only Server 2022/2025.
- The policy decision on optional automatic manager upgrades (ships disabled).
- Optional: a licensed Microsoft-authenticated or graphical client, if authenticated-client play is to be claimed.

## Ledger and documentation disagreements found

- `README.md:5` says real Minecraft/client workflows and the compatibility matrix "remain open". Ledger row 33 and `task33-game-matrix.md` record 12 tuples passing on Ubuntu 24.04 and Windows Server 2022.
- `deploy/windows/QUALIFICATION.md:1-16` says no native Windows environment exists and automatic starts are pending. `AGENTS.md` also says a native Windows environment is not established. Both contradict the hosted Windows Server 2022 evidence from Tasks 28, 30C, 32B and 33. Windows 10/11 and Server 2019 remain unqualified.
- Ledger row 30 still describes the full installer lifecycle as open with a "PowerShell cleanup gate". The 2026-11-15 ruling closes Linux Task30. The row does not say that no Windows installer lifecycle code exists (`entry_other.go`).
- Ledger rows 04, 07, 08, 10, 13 and 14 still say "real game/native qualification pending" for flows that G now covers on two hosts.
- HEAD commits `6815ee4` (Ubuntu 22.04 / Windows Server 2025 tuples) and `ff96677` (crash recovery injection) have no ledger entry or recorded run. `deploy/qualification/game_api.py:1368` still lists `crash-retry-injection` under `not_qualified` after `ff96677` added that check.
