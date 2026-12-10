# Release v1.0.0 qualification evidence

Source commit: `dce5510b28dcb4dc887a60ec939a79594292de77` (branch `feat/minecraft-ui`), run 2026-12-10.
Commits after it up to the release commit change only test code (3b3871d, a CRLF fix in a Linux unit-file test), the evidence report and documentation; no shipped Go or UI code changed (`git diff dce5510..<release> -- internal cmd web/src ':!*_test.go'` is empty), so these results apply to the release. This commit includes the fixes for the independent pre-release review (section 6).
Every run below is a GitHub-hosted runner job at that exact commit. Binaries were built on the native host, stamped `0.0.0-dev`; the release workflow rebuilds them from the same source, stamped `v1.0.0`.

## 1. Installed game matrix (12 servers × 4 hosts, 48/48 passed)

Workflow `installed-game.yml` (`deploy/qualification/game_api.py`). Each job uses a fresh runner and data directory, and installs the manager as a native service: systemd on Ubuntu, a Windows service under a dedicated unprivileged account.

Each job then does the following:
1. **Setup and install:** creates the first administrator on an empty database and creates an instance. It resolves and installs the server from official sources, plus managed Temurin Java, with hash checks, and accepts the EULA explicitly.
2. **Start and play:** starts the server, waits for verified game readiness, and connects a scripted offline client that writes marker A.
3. **Backup and restore:** takes an **online backup** without stopping the server, then the client writes marker B. The job stops the server, **restores** the backup (explicit confirmation and an automatic safety backup) and reconnects, checking that A is present and B is gone.
4. **Manager restart:** restarts the manager service. The server must be adopted or autostarted.
5. **Deliberate stop:** stops the server deliberately with crash recovery enabled, then waits 65 s. It must not restart.
6. **Crash recovery:** kills the JVM three times. Each restart must come no earlier than 10, 30 and 60 s after its crash. A fourth kill must leave the server down for 90 s, with recovery suspended after three admitted attempts.

Cells show the measured restart delays. They include JVM start-up time, so they always exceed the minimums.

| Server | Java | Run | ubuntu-22.04 | ubuntu-24.04 | windows-2022 | windows-2025 |
|---|---|---|---|---|---|---|
| Vanilla 1.12.2 | 8 | [48555952941](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555952941) | passed (13/33/62 s) | passed (13/32/63 s) | passed (13/34/61 s) | passed (13/32/64 s) |
| Vanilla 1.16.5 | 8 | [48555963579](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555963579) | passed (13/31/62 s) | passed (12/32/63 s) | passed (26/32/75 s) | passed (14/75/60 s) |
| Vanilla 1.18.2 | 17 | [48555974975](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555974975) | passed (13/32/62 s) | passed (12/33/61 s) | passed (14/33/64 s) | passed (45/34/63 s) |
| Vanilla 1.20.5 | 21 | [48555986362](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555986362) | passed (13/33/63 s) | passed (12/33/62 s) | passed (13/33/66 s) | passed (16/34/63 s) |
| Vanilla 1.21.9 | 21 | [48555997022](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555997022) | passed (13/33/63 s) | passed (13/34/63 s) | passed (13/33/64 s) | passed (12/36/63 s) |
| Vanilla 26.1 | 25 | [48556010331](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556010331) | passed (13/33/63 s) | passed (13/33/62 s) | passed (13/33/63 s) | passed (14/34/65 s) |
| Vanilla 26.3 | 25 | [48556022330](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556022330) | passed (14/33/64 s) | passed (12/33/62 s) | passed (14/34/62 s) | passed (14/35/63 s) |
| Paper 1.21.10 (130) | 21 | [48556034753](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556034753) | passed (12/33/64 s) | passed (13/33/63 s) | passed (13/33/64 s) | passed (14/34/63 s) |
| Fabric 1.21.9 (0.20.1) | 21 | [48556047059](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556047059) | passed (14/34/64 s) | passed (16/36/66 s) | passed (16/36/66 s) | passed (14/34/65 s) |
| Forge 1.20.1 (47.4.28) | 17 | [48556059240](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556059240) | passed (15/34/65 s) | passed (14/33/63 s) | passed (15/36/65 s) | passed (40/34/67 s) |
| Forge 1.12.2 (14.23.5.2859) | 8 | [48556070953](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556070953) | passed (13/33/64 s) | passed (13/33/63 s) | passed (13/32/62 s) | passed (14/34/64 s) |
| NeoForge 1.21.1 (21.1.266) | 21 | [48556083766](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48556083766) | passed (13/33/63 s) | passed (15/34/63 s) | passed (16/34/66 s) | passed (21/43/66 s) |

MSMP: `1.21.9` exercises the Minecraft Server Management Protocol (authenticated JSON-RPC over WebSocket). `26.1` exercises the folder layout and `26.3` the log-format changes. `1.12.2` covers the legacy layout, `1.16.5` packing, `1.18.2` negative Y and `1.20.5` mixed codecs.

## 2. Host workflows at the same commit

| Workflow | Run | Result | What it covers |
|---|---|---|---|
| Installed manager smoke | [48555929441](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555929441) | success | Native service install, start, API health, stop on Ubuntu 22.04/24.04 and Windows Server 2022 |
| Installed updater qualification | [48555919330](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555919330) | success | Signed manager self-update on Ubuntu 22.04/24.04 and Windows Server 2022: healthy update; failed health check → automatic rollback; interrupted activation → recovery; admin session and data preserved |
| Linux installer qualification | [48555907460](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555907460) | success | Six installer scenarios on Ubuntu 22.04/24.04: authenticated install, check, upgrade, recovery, uninstall keeping data |
| Windows installer lifecycle | [48555896336](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555896336) | success | `install.ps1` Install/Check/Upgrade (including bad binary refused, unhealthy upgrade rolled back), Recover (missing exe, missing service, account switch with stale-access revocation), Uninstall keeping or removing data with link-planting safety checks, on Windows Server 2022 and 2025 |
| Windows game firewall investigation | [48555942320](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48555942320) | success | Windows firewall rule application and readback |
| CI | [48560612113](https://github.com/jonasthim/minecraft-server-ui/actions/runs/48560612113) (at 3b3871d; the dce5510 run failed only that unit-file test on Windows CRLF) | success | Go race tests on native Ubuntu 24.04 and Windows Server 2022; frontend typecheck, lint and API type check; nine browser suites; govulncheck and npm audit; notice check |

## 3. Unit and integration evidence (run in CI above)

- **Archive traversal and hash failure:** `TestArchiveRejectsUnsafeEntries`, `TestUnsafeInstallerArchive`, `TestMetadataChecksumMismatch`, `TestChecksumFallbackOnlyOnAbsentStrongerHash`, `TestCachedSymlinksAndExtraExecutablesRejected`, `TestPortablePathsAndSymlinks`, `TestUnsafeURLAndPaths`, plus release verifier tests in `release/candidate` (signed malicious archives, hash and identity failures).
- **Online save lease and watchdog:** `TestLeaseExpiresAttemptsSaveOnAndRejectsExtension`, `TestLeaseRetriesFailedSaveOn`, `TestLeaseAlwaysReleasesBeforeReturning`, `TestLeasePanicStillAttemptsSaveOn`, `TestLeaseDoesNotArmWithoutDurableJournal`, `TestLeaseRecoveryWaitsForOriginalExpiryWhenClearanceUncertain`, `TestLiveBackupLeaseReleasePrecedesArchiveAndSecretsStayPrivate`.
- **Crash recovery:** `TestCrashRecoveryQueueAdmitsAtMostThreeWithIncreasingDelays`, `TestRecoveryOnlyExactUnexpectedExitAndDurableStop`, `TestDeliberateStopWithUncertainIdentitySuspendsRecovery`, `TestRecoveryGuardRetriesTransientNativeReadErrors`, plus the installed matrix above.
- **Instance update recovery and competing writes:** `internal/update` coordinator and rollback suites, e.g. `TestCoordinatorCommittedInterruptionRecoversBeforeOrdinaryMaterialization`, `TestCoordinatorBootIntentCrashReconstructsWorldRiskWithoutOldPointers`, `TestCoordinatorChangedMetadataAndBackupFailureBlockBeforeStop`, `TestSupersessionValidatesInsideOriginalReadOnlyTransaction`, `TestExplicitRollbackRecoveryRejectsChangedOwnershipBeforeWorldWrites`, `TestJournalPublicationAndRecoveryCASNeverTouchesWorlds`, `TestPendingSettingsConcurrentCASAndAtomicAudit`.
- **Roles, audit and redaction:** role-enforcement suites in `internal/api` and `internal/auth` (34 role and permission tests), `TestServiceAuditorPreservesDetailsAndRedactsCredentials`, `TestOIDCSignedLoginAuditsAccountAndRoleTransitions`, `TestCatalogRolesPrivateKeyAndAudit`, `TestRedactorCredentials`, `TestHistoryBoundsGapAndUnterminatedSecrets`, `TestMaskedConfigurationAtomicAuditAndClear`.
- **Mobile 390 px, keyboard and first use:** CI "Browser suites" job, nine Playwright suites in `web/tests` against the production build. They include a 390 px viewport, keyboard-only navigation, first-use setup and role-specific views.

## 4. Dependency and license review

`release/dependency-inventory.json` lists 77 components:
- 45 MIT, 1 BSD-3-Clause, 1 0BSD, 1 MIT-or-CC0;
- Go modules under BSD-3-Clause, MIT and Apache-2.0, with LICENSE, NOTICE and PATENTS files reproduced;
- the Go toolchain (BSD-3-Clause);
- copied notices;
- the bundled Geist fonts (OFL-1.1, added during this review).

There are no copyleft runtime dependencies. `THIRD_PARTY_NOTICES.txt` is regenerated and verified offline by `make check-notices` in CI. The vulnerability scan is clean at this commit: govulncheck v1.10.0 with Go 1.27.5, and npm audit at high severity.

## 5. Scope not qualified

- Windows 10, Windows 11 and Windows Server 2019.
- Physical Windows hosts and domain service accounts.
- Debian and other Linux distributions.
- Minecraft and loader versions other than those above.
- Microsoft-authenticated or graphical clients.
- Upgrading the optional Windows self-updater through `install.ps1 -UpdaterBinary`.
- Upgrading while game servers run.

## 6. Independent pre-release review

A read-only review of d6b65de covered:
- authentication, authorization and CSRF;
- path and archive handling;
- secret handling;
- the self-update trust chain;
- privileged installers;
- backup and recovery data safety.

It found no Critical or High defects. All five Medium findings were fixed before this candidate:

| Finding | Fix |
|---|---|
| S1 Mod code could bind the manager port during an update or restart, then capture the readiness check or a login | 944a77c: readiness requires the manager's MainPID to own every listener on the port. The game unit denies binding tcp:8080, and instances cannot claim 8080 |
| S2 Operators could read plugin secrets and edit permission-plugin storage | 2d0102a: mod and plugin configuration is admin-only |
| S3 In-game `/stop` (exit 0) was auto-restarted as a crash; "suspended" recovery kept going | 0a66562: a clean exit with no fresh crash report is a stop. A fourth crash disables recovery until an admin re-enables it |
| S4 A JVM crash during an online backup blocked starts until a manager restart | 6792c16: leases whose JVM is proven dead or replaced are settled; a possibly live JVM blocks only its own instance |
| S5 The Windows install reused pre-created ProgramData trees | dce5510: reparse points are refused, updater state is reset and verified, foreign data ACEs are stripped. A shared data-path guard (L2) is applied |

Low findings deferred past 1.0, listed in the release notes:
- L4: Paper split-layout restore consistency;
- L5: pruning of safety backups and preimages;
- L6: OIDC secret kept when the issuer changes;
- L7: seed visible to viewers;
- L8: no CSP;
- L9: side-effecting GET downloads.

L1 (FIFO reads) and L3 (suspension) were fixed.

Review coverage: in depth for `internal/auth`, the route and role inventory of `internal/api`, the archive and path code, content configuration, self-update, the installers and the backup, lease and recovery code. Not reviewed:
- most of `internal/install`;
- `internal/managerstate`;
- the `release/` tooling;
- the rest of `internal/update`;
- `players`, `mapview`, `metrics` and the `notify` delivery code;
- loader archive utilities;
- the frontend beyond XSS sinks.

Known gap: the exit-0 crash-report rule is unit-tested. No real server crash that exits 0 has been exercised.
