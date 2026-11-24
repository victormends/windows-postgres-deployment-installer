# Releasing `windows-postgres-deployment-installer`

## Public Release Checklist

Before tagging a public release, verify:

- PowerShell AST parser checks pass for `scripts/installer.ps1`, `scripts/uninstall.ps1`, and `config.example.ps1`.
- `README.md` and `SECURITY.md` describe privileged and destructive operations clearly.
- `config.example.ps1` remains generic and conservative (`listen_addresses = 'localhost'`, empty `DbLanCidrs`, `ShareEnabled = $false`).
- Only generic hostnames, service names, shares, and placeholder paths appear across scripts, templates, and docs.
- No backup files, PostgreSQL ZIP archives, private `config.ps1`, logs, or proprietary binaries are committed.
- Release notes state explicitly whether validation was static AST-only or included a live disposable-VM install.
