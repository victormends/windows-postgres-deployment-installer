# Windows Postgres Deployment Installer

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-blue.svg)](https://learn.microsoft.com/powershell/)
[![Platform: Windows](https://img.shields.io/badge/Platform-Windows-lightgrey.svg)](https://www.microsoft.com/windows)

A standardized PowerShell installer and uninstaller for operator-assisted PostgreSQL bootstrap, configuration, service registration, optional restore, and network setup on Windows 10, Windows 11, and Windows Server hosts.

---

## Overview & Scope

This repository provides a public-safe, idempotent-friendly Windows PostgreSQL deployment baseline designed for technician-led workstation and small-server rollouts where fast, repeatable setup matters more than heavy infrastructure orchestration.

It keeps an explicit human-in-the-loop boundary:

- **Automated by `scripts/installer.ps1`:** PostgreSQL binary ZIP extraction, `initdb` bootstrap, Windows service and registry metadata registration, self-signed TLS certificate generation, template-based `postgresql.conf` / `pg_hba.conf` deployment, role and database provisioning, optional `pg_restore` with temporary acceleration settings (restored in `finally`), final SQL validation, Windows Firewall rules, and optional SMB share setup.
- **Reviewed by the operator:** environment-specific paths, ports, LAN CIDRs, and share permissions in `config.ps1`, post-install log and service checks, and application-level verification.

Not included in this public baseline: binary download pipelines, desktop shortcut deployment, auxiliary runtime dependencies, and site-specific telemetry.

---

## Origin & Field Results

This baseline was derived from a standardized Windows PostgreSQL rollout workflow supporting ~3 server/workstation provisions per week, where manual installation and configuration previously took ~2 hours and the automated sequence reduced setup time to <7 minutes in the original environment.

The public repository baseline is validated via PowerShell parser/AST checks in CI (both Windows PowerShell 5.1 and PowerShell 7+) and is not live-benchmarked against the original production fleet.

---

## Authentication & `pg_hba.conf` Hardening

`scripts/installer.ps1` and `templates/pg_hba.conf.txt` enforce `scram-sha-256` authentication by default:

- `Install-PostgresFromZip` initializes clusters with `initdb ... -A scram-sha-256`.
- `Update-PostgresConfigFromTemplates` sets `password_encryption = 'scram-sha-256'` in `postgresql.conf`.
- `templates/pg_hba.conf.txt` and `Set-FinalHbaConfiguration` enforce `scram-sha-256` across local socket, `127.0.0.1/32`, `::1/128`, replication, and configured `DbLanCidrs` host rules (rewriting any legacy `md5` lines in the template to `scram-sha-256`).
- During database provisioning, temporary localhost `trust` rules are restricted to `127.0.0.1/32` and `::1/128` for the bootstrap superuser and reverted in a `finally` block if provisioning fails.

In legacy ERP rollouts where older client drivers could not negotiate SCRAM-SHA-256, **IP-scoped `md5` host rules** restricted strictly to specific legacy client CIDRs were configured as explicit site overrides while keeping `scram-sha-256` as the default everywhere else.

---

## Usage

Run from an **elevated** Windows PowerShell 5.1+ session (after testing on a disposable VM or non-production host):

```powershell
# 1. Create a local, git-ignored config from the conservative template
Copy-Item .\config.example.ps1 .\config.ps1

# 2. Edit .\config.ps1 with site-specific paths, port, service name, and ZIP path.
#    Do not store hardcoded plaintext passwords in config.ps1:
#    installer.ps1 prompts interactively via Read-Host -AsSecureString,
#    or if automating unattended runs, pass secrets via Read-Host -AsSecureString
#    or environment variables (e.g. $env:PG_BOOTSTRAP_PASSWORD) and clear them afterward.
$securePw = Read-Host 'Verify superuser password readiness (or let installer.ps1 prompt directly)' -AsSecureString

# 3. Execute the installer (assuming an execution policy allowing local scripts, e.g. RemoteSigned)
powershell -NoProfile -File .\scripts\installer.ps1
```

To remove the installation on a test machine (requires typing `CONFIRM`):

```powershell
powershell -NoProfile -File .\scripts\uninstall.ps1
```

---

## Configuration & Safety Defaults

The sample [`config.example.ps1`](config.example.ps1) defaults are intentionally conservative:

- `DbListenAddresses = 'localhost'`
- `DbLanCidrs = @()` (no LAN CIDR rules opened by default)
- `ShareEnabled = $false` (SMB share creation disabled unless explicitly enabled)

Keep `config.ps1` private (it is excluded by `.gitignore`). The installer modifies Windows filesystem paths, registry keys, Windows services, firewall rules, and optionally SMB shares; the uninstaller permanently removes those configured resources after confirmation.

See [`SECURITY.md`](SECURITY.md) for operational safety boundaries and [`RELEASING.md`](RELEASING.md) for release verification steps.

---

## License

MIT (see [`LICENSE`](LICENSE)).
