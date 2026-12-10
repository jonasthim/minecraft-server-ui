# Minecraft Server UI

A native Go application with an embedded React 19/Mantine UI and SQLite state for managing local Minecraft Java servers. It provides separate server instances, managed Java runtimes, console output, backups, content management and observation tools.

Release status: 1.0 is being qualified and has not been published yet. GitHub Actions runs native Go race tests and builds on Ubuntu 24.04 and Windows Server 2022, frontend, API, dependency-notice and weekly vulnerability checks. The installed-game workflow plays real headless servers with a scripted client on Ubuntu 22.04/24.04 and Windows Server 2022/2025 for the required version matrix (1.12.2, 1.16.5, 1.18.2, 1.20.5, 1.21.9 with MSMP, 26.1, 26.3, plus Paper, Fabric, Forge and NeoForge), covering install, start, gameplay, online backup and restore, manager restart, deliberate stop and bounded crash recovery. The six [Linux installer scenarios](docs/reports/task30-linux-qualification.md#accepted-ubuntu-installer-milestone) pass on Ubuntu 22.04 and 24.04. Windows 10, Windows 11 and Windows Server 2019 are not tested, and Debian is not a target. See the [implementation ledger](docs/IMPLEMENTATION.md) for the evidence behind each claim.

## Try the local UI

Install Go 1.27.5, Node.js 24 and npm, plus GNU Make for these commands. From this checkout:

```sh
make deps
make build
./bin/minecraft-ui serve
```

Open **http://127.0.0.1:8080**. On an empty database, create your administrator account, then choose **Create your first server**. Select server software and an official Minecraft version, a unique server ID and a free game port. Creating a server saves settings; installing server files and accepting the Minecraft EULA are separate steps. No game starts during account or server creation.

The default data directory is `./data`, resolved relative to your working directory; keep it private and persistent. The default listen address is `127.0.0.1:8080`. Set `MINECRAFT_UI_DATA_DIR`, `MINECRAFT_UI_ADDR` and `MINECRAFT_UI_BASE_URL` to use a different data directory, address or browser origin. The browser origin must match the configured base URL for authenticated mutations.

## Develop and operate

- [Development](docs/development.md): prerequisites, frontend/backend development, generated API types and checks.
- [Identity and access](docs/identity.md): administrator setup, local/OIDC accounts, roles and tokens.
- [Runbook](docs/RUNBOOK.md): host operation, safety boundaries, updates and qualification requirements.
- [Linux installer](docs/linux-installer.md): authenticated installation, check, upgrade, recovery and retained-data uninstall; tested with native Ubuntu 22.04/24.04 lifecycle fixtures.
- [Approved design](docs/superpowers/specs/2026-10-16-minecraft-server-ui-design.md): product scope and release requirements.

The optional privileged updater is built separately with `make build-updater`; building it does not install or enable a host service. See the runbook before any host installation.

Licensed under the [MIT license](LICENSE).
