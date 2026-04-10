Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$ConfigPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'config.ps1'
if (-not (Test-Path $ConfigPath)) {
    throw "Missing config.ps1. Copy config.example.ps1 to config.ps1 and edit it before running the uninstaller."
}

. $ConfigPath

if (-not $Config) {
    throw 'config.ps1 did not define `$Config.'
}

function Get-RegistryVersionSuffix {
    return ($Config.DbVersionLabel -replace '[^0-9A-Za-z._-]', '')
}

function Get-InstallRegistryKey {
    $versionSuffix = Get-RegistryVersionSuffix
    return "HKLM:\SOFTWARE\PostgreSQL\Installations\postgresql-x64-$versionSuffix"
}

function Get-UninstallRegistryKey {
    return "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PostgreSQL $($Config.DbVersionLabel)"
}

Write-Host '=================================================' -ForegroundColor Cyan
Write-Host '   WINDOWS POSTGRES DEPLOYMENT UNINSTALLER' -ForegroundColor White
Write-Host '=================================================' -ForegroundColor Cyan
Write-Host '[!] This operation is irreversible.' -ForegroundColor Red

$confirm = Read-Host 'Type CONFIRM to continue'
if ($confirm -ne 'CONFIRM') {
    Write-Host 'Operation cancelled.' -ForegroundColor Green
    exit
}

Write-Host '[1/5] Stopping database service...' -ForegroundColor Yellow
$svc = Get-Service $Config.DbServiceName -ErrorAction SilentlyContinue
if ($svc) {
    Stop-Service $Config.DbServiceName -Force -ErrorAction SilentlyContinue
    if (Test-Path "$($Config.DbInstallRoot)\bin\pg_ctl.exe") {
        & "$($Config.DbInstallRoot)\bin\pg_ctl.exe" unregister -N $Config.DbServiceName 2>$null
    }
}

$installKey = Get-InstallRegistryKey
$uninstallKey = Get-UninstallRegistryKey

Write-Host '[2/5] Removing firewall rules...' -ForegroundColor Yellow
foreach ($fwName in @($Config.FirewallInboundName, $Config.FirewallOutboundName)) {
    if (Get-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue) {
        Remove-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue
    }
}

Write-Host '[3/5] Removing network share...' -ForegroundColor Yellow
if (Get-SmbShare -Name $Config.ShareName -ErrorAction SilentlyContinue) {
    Remove-SmbShare -Name $Config.ShareName -Force -ErrorAction SilentlyContinue
}

Write-Host '[4/5] Removing PostgreSQL files...' -ForegroundColor Yellow
if (Test-Path $installKey) {
    Remove-Item $installKey -Recurse -Force -ErrorAction SilentlyContinue
}
if (Test-Path $uninstallKey) {
    Remove-Item $uninstallKey -Recurse -Force -ErrorAction SilentlyContinue
}
[Environment]::SetEnvironmentVariable('PGDATA', $null, 'Machine')

if ([Environment]::GetEnvironmentVariable('Path', 'Machine')) {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $pathParts = $machinePath -split ';'
    $filtered = $pathParts | Where-Object { $_ -and $_ -notlike "*$($Config.DbInstallRoot)\bin*" }
    [Environment]::SetEnvironmentVariable('Path', ($filtered -join ';'), 'Machine')
}

if (Test-Path $Config.DbInstallRoot) {
    Remove-Item $Config.DbInstallRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host '[5/5] Removing application files...' -ForegroundColor Yellow
if (Test-Path $Config.InstallRoot) {
    Remove-Item $Config.InstallRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Uninstall routine completed.' -ForegroundColor Green
