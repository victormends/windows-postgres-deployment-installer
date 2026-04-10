Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = New-Object System.Text.UTF8Encoding $false

$ConfigPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'config.ps1'
if (-not (Test-Path $ConfigPath)) {
    throw "Missing config.ps1. Copy config.example.ps1 to config.ps1 and edit it before running the installer."
}

. $ConfigPath

if (-not $Config) {
    throw 'config.ps1 did not define `$Config.'
}

function Write-Step {
    param([string]$Message)
    Write-Host "`n[>] $Message" -ForegroundColor Cyan
}

function Write-OK {
    param([string]$Message)
    Write-Host "    [OK  ] $Message" -ForegroundColor Green
}

function Write-Info {
    param([string]$Message)
    Write-Host "    [INFO] $Message" -ForegroundColor Gray
}

function Write-Fail {
    param([string]$Message)
    Write-Host "    [FAIL] $Message" -ForegroundColor Red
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

function Get-DisplayVersion {
    if ($Config.DbDisplayVersion) { return $Config.DbDisplayVersion }
    return "$($Config.DbVersionLabel).0"
}

function ConvertTo-PositiveInt {
    param(
        [object]$Value,
        [int]$DefaultValue
    )

    try {
        $parsed = [int]$Value
        if ($parsed -gt 0) { return $parsed }
    }
    catch {
    }

    return $DefaultValue
}

function Get-DerLengthBytes {
    param([int]$Length)

    if ($Length -lt 0x80) { return [byte[]]@([byte]$Length) }
    if ($Length -lt 0x100) { return [byte[]]@(0x81, [byte]$Length) }
    return [byte[]]@(0x82, [byte]($Length -shr 8), [byte]($Length -band 0xFF))
}

function Get-DerIntegerBytes {
    param([byte[]]$Bytes)

    while ($Bytes.Length -gt 1 -and $Bytes[0] -eq 0) { $Bytes = $Bytes[1..($Bytes.Length - 1)] }
    if ($Bytes[0] -band 0x80) { $Bytes = @([byte]0) + $Bytes }
    return @([byte]0x02) + (Get-DerLengthBytes $Bytes.Length) + $Bytes
}

function Expand-ZipFast {
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    if (-not (Test-Path $Destination)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName.EndsWith('/') -or $entry.Name -eq '') { continue }
            $destPath = Join-Path $Destination $entry.FullName
            $parent = Split-Path $destPath -Parent
            if (-not (Test-Path $parent)) {
                New-Object System.IO.DirectoryInfo($parent) | ForEach-Object { $_.Create() } | Out-Null
            }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
        }
    }
    finally {
        $zip.Dispose()
    }
}

function Wait-PgReady {
    param([int]$TimeoutSec = 30)

    $pgIsReady = Join-Path $Config.DbInstallRoot 'bin\pg_isready.exe'
    if (-not (Test-Path $pgIsReady)) { return $false }

    $elapsed = 0
    while ($elapsed -lt $TimeoutSec) {
        & $pgIsReady -h '127.0.0.1' -p "$($Config.DbPort)" -q 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 1
        $elapsed++
    }

    return $false
}

function Find-PgFolder {
    param([string]$BasePath)

    if (-not (Test-Path $BasePath)) { return $null }

    $match = Get-ChildItem $BasePath -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'bin\initdb.exe') } |
        Select-Object -First 1

    if ($match) { return $match.FullName }
    return $null
}

function Install-PostgresFromZip {
    param([string]$Password)

    $pgBin = Join-Path $Config.DbInstallRoot 'bin\psql.exe'
    if (Test-Path $pgBin) {
        Write-Info 'PostgreSQL binaries already exist. Skipping ZIP extraction.'
        return
    }

    if (-not (Test-Path $Config.DbBinaryZipPath)) {
        throw "PostgreSQL binary ZIP not found: $($Config.DbBinaryZipPath)"
    }

    $extractTemp = Join-Path $env:TEMP 'pg_extract_temp_public'
    if (Test-Path $extractTemp) {
        Remove-Item $extractTemp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Info "Extracting PostgreSQL binaries from $($Config.DbBinaryZipPath)"
    Expand-ZipFast -ZipPath $Config.DbBinaryZipPath -Destination $extractTemp

    $foundFolder = Find-PgFolder -BasePath $extractTemp
    if (-not $foundFolder) {
        throw 'Unable to locate an extracted PostgreSQL binary folder.'
    }

    if (Test-Path $Config.DbInstallRoot) {
        Remove-Item $Config.DbInstallRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    Move-Item -Path $foundFolder -Destination $Config.DbInstallRoot -Force
    Remove-Item $extractTemp -Recurse -Force -ErrorAction SilentlyContinue

    $initExe = Join-Path $Config.DbInstallRoot 'bin\initdb.exe'
    if (-not (Test-Path $initExe)) {
        throw "initdb.exe not found after extraction: $initExe"
    }

    $versionFile = Join-Path $Config.DbDataRoot 'PG_VERSION'
    $dataIsValid = (Test-Path $versionFile) -and ((Get-Content $versionFile -ErrorAction SilentlyContinue | Select-Object -First 1) -match '^\d+$')
    if (-not $dataIsValid) {
        if (Test-Path $Config.DbDataRoot) {
            Remove-Item $Config.DbDataRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        $pwFile = Join-Path $env:TEMP "pg_init_$PID.txt"
        $initLog = Join-Path $env:TEMP "initdb_$PID.log"
        try {
            $Password | Out-File $pwFile -Encoding ASCII -Force
            & $initExe -U $Config.DbSuperUser -D $Config.DbDataRoot -E UTF8 --locale=C -A scram-sha-256 --pwfile=$pwFile 2>&1 |
                Out-File $initLog -Encoding UTF8
            if ($LASTEXITCODE -ne 0) {
                $out = Get-Content $initLog -Raw -ErrorAction SilentlyContinue
                throw "initdb failed with exit code $LASTEXITCODE.`n$out"
            }
        }
        finally {
            Remove-Item $pwFile -Force -ErrorAction SilentlyContinue
            Remove-Item $initLog -Force -ErrorAction SilentlyContinue
        }
    }
}

function Register-PostgresService {
    $pgCtl = Join-Path $Config.DbInstallRoot 'bin\pg_ctl.exe'
    if (-not (Test-Path $pgCtl)) {
        throw "pg_ctl.exe not found: $pgCtl"
    }

    $existingService = Get-Service $Config.DbServiceName -ErrorAction SilentlyContinue
    if ($existingService) {
        Stop-Service $Config.DbServiceName -Force -ErrorAction SilentlyContinue
        & $pgCtl unregister -N $Config.DbServiceName 2>$null
        Start-Sleep -Seconds 2
    }

    & $pgCtl register -N $Config.DbServiceName --pgdata="$($Config.DbDataRoot)" -o "-p $($Config.DbPort)" | Out-Null

    $registeredPath = (Get-CimInstance Win32_Service -Filter "Name='$($Config.DbServiceName)'" -ErrorAction SilentlyContinue).PathName
    if (-not $registeredPath -or $registeredPath -notlike '*pg_ctl*') {
        throw "Service registration failed. Invalid service path: $registeredPath"
    }
}

function Enable-PostgresSsl {
    param([string]$PostgresqlConfPath)

    Write-Info 'Generating self-signed SSL certificate for PostgreSQL'
    try {
        $sslCert = New-SelfSignedCertificate -DnsName 'localhost', 'postgres-server' `
            -CertStoreLocation 'Cert:\LocalMachine\My' -KeyExportPolicy Exportable `
            -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
            -NotAfter (Get-Date).AddYears(10) -ErrorAction Stop

        $rsaKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($sslCert)
        $p = $rsaKey.ExportParameters($true)

        $body = @([byte]0x02, [byte]0x01, [byte]0x00) +
            (Get-DerIntegerBytes $p.Modulus) + (Get-DerIntegerBytes $p.Exponent) +
            (Get-DerIntegerBytes $p.D) + (Get-DerIntegerBytes $p.P) +
            (Get-DerIntegerBytes $p.Q) + (Get-DerIntegerBytes $p.DP) +
            (Get-DerIntegerBytes $p.DQ) + (Get-DerIntegerBytes $p.InverseQ)
        $seq = @([byte]0x30) + (Get-DerLengthBytes $body.Length) + $body

        $keyPem = "-----BEGIN RSA PRIVATE KEY-----`n" + [Convert]::ToBase64String($seq, 'InsertLineBreaks') + "`n-----END RSA PRIVATE KEY-----"
        $certPem = "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($sslCert.Export('Cert'), 'InsertLineBreaks') + "`n-----END CERTIFICATE-----"

        $keyPath = Join-Path $Config.DbDataRoot 'server.key'
        $certPath = Join-Path $Config.DbDataRoot 'server.crt'
        $keyPem | Set-Content $keyPath -Encoding ASCII
        $certPem | Set-Content $certPath -Encoding ASCII

        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $sysSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $admSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
        foreach ($account in @($sysSid, $admSid)) {
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($account, 'FullControl', 'Allow')))
        }
        [System.IO.File]::SetAccessControl($keyPath, $acl)

        Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'ssl' -Value 'on'
        Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'ssl_cert_file' -Value "'server.crt'"
        Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'ssl_key_file' -Value "'server.key'"

        Remove-Item "Cert:\LocalMachine\My\$($sslCert.Thumbprint)" -Force -ErrorAction SilentlyContinue
        Write-OK 'PostgreSQL SSL enabled using self-signed certificate'
    }
    catch {
        Write-Info "SSL setup skipped: $($_.Exception.Message)"
    }
}

function Set-PostgresConfigValue {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Value
    )

    $content = Get-Content $Path -ErrorAction Stop
    $pattern = "^(#\s*)?$([regex]::Escape($Key))\s*=.*$"
    $replacement = "$Key = $Value"
    $updated = $false

    for ($i = 0; $i -lt $content.Count; $i++) {
        if ($content[$i] -match $pattern) {
            $content[$i] = $replacement
            $updated = $true
            break
        }
    }

    if (-not $updated) {
        $content += $replacement
    }

    $content | Set-Content $Path -Encoding ASCII
}

function Update-PostgresConfigFromTemplates {
    param(
        [Parameter(Mandatory = $true)][string]$PostgresqlConfPath,
        [Parameter(Mandatory = $true)][string]$PgHbaPath,
        [Parameter(Mandatory = $true)][int]$Port
    )

    if (Test-Path $Config.PgTemplateConf) {
        Copy-Item $Config.PgTemplateConf $PostgresqlConfPath -Force
        Write-Info 'postgresql.conf restored from template'
    }

    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'port' -Value $Port
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'listen_addresses' -Value "'$($Config.DbListenAddresses)'"
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'max_connections' -Value (ConvertTo-PositiveInt -Value $Config.DbMaxConnections -DefaultValue 100)
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'password_encryption' -Value "'scram-sha-256'"
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'logging_collector' -Value 'on'
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'log_directory' -Value "'pg_log'"
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'log_filename' -Value "'postgresql-%Y-%m-%d.log'"
    Set-PostgresConfigValue -Path $PostgresqlConfPath -Key 'log_min_messages' -Value 'warning'

    if (Test-Path $Config.PgTemplateHba) {
        Copy-Item $Config.PgTemplateHba $PgHbaPath -Force
        Write-Info 'pg_hba.conf restored from template'
    }
}

function Set-FirewallRule {
    param(
        [Parameter(Mandatory = $true)][string]$DisplayName,
        [Parameter(Mandatory = $true)][ValidateSet('Inbound', 'Outbound')][string]$Direction,
        [Parameter(Mandatory = $true)][int]$Port
    )

    $rule = Get-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue
    if ($rule) {
        Remove-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue
    }

    New-NetFirewallRule -DisplayName $DisplayName -Direction $Direction -Protocol TCP -LocalPort $Port -Action Allow -Profile Domain,Private,Public | Out-Null
    Write-OK "Firewall rule created: $DisplayName"
}

function Set-NetworkShare {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ShareName
    )

    $shareAccount = $Config.ShareAccessAccount
    $shareRight = if ($Config.ShareAccessRight) { $Config.ShareAccessRight } else { 'Change' }

    try {
        $acl = Get-Acl $Path
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $shareAccount,
            'Modify',
            'ContainerInherit,ObjectInherit',
            'None',
            'Allow'
        )
        $acl.SetAccessRule($rule)
        Set-Acl -Path $Path -AclObject $acl
    }
    catch {
        Write-Info "Unable to adjust NTFS permissions automatically: $($_.Exception.Message)"
    }

    $existingShare = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
    if ($existingShare -and $existingShare.Path -ne $Path) {
        Remove-SmbShare -Name $ShareName -Force -ErrorAction SilentlyContinue
        $existingShare = $null
    }

    if (-not $existingShare) {
        $shareParams = @{ "${shareRight}Access" = $shareAccount }
        New-SmbShare -Name $ShareName -Path $Path -CachingMode None @shareParams | Out-Null
        Write-OK "Share created: \\$env:COMPUTERNAME\$ShareName"
    }
    else {
        Grant-SmbShareAccess -Name $ShareName -AccountName $shareAccount -AccessRight $shareRight -Force -ErrorAction SilentlyContinue | Out-Null
        Write-Info "Share already exists: \\$env:COMPUTERNAME\$ShareName"
    }
}

function Register-PostgresInstallationMetadata {
    $pgBinPath = Join-Path $Config.DbInstallRoot 'bin'
    $sysPath = [System.Environment]::GetEnvironmentVariable('Path', 'Machine')
    if ($sysPath -notlike "*$pgBinPath*") {
        [System.Environment]::SetEnvironmentVariable('Path', "$sysPath;$pgBinPath", 'Machine')
    }

    [System.Environment]::SetEnvironmentVariable('PGDATA', $Config.DbDataRoot, 'Machine')

    $installKey = Get-InstallRegistryKey
    if (-not (Test-Path $installKey)) {
        New-Item $installKey -Force | Out-Null
    }
    Set-ItemProperty $installKey 'Base Directory' $Config.DbInstallRoot
    Set-ItemProperty $installKey 'Data Directory' $Config.DbDataRoot
    Set-ItemProperty $installKey 'Port' $Config.DbPort -Type DWord
    Set-ItemProperty $installKey 'Super User' $Config.DbSuperUser
    Set-ItemProperty $installKey 'Version' $Config.DbVersionLabel

    $uninstallKey = Get-UninstallRegistryKey
    if (-not (Test-Path $uninstallKey)) {
        New-Item $uninstallKey -Force | Out-Null
    }
    Set-ItemProperty $uninstallKey 'DisplayName' "PostgreSQL $($Config.DbVersionLabel)"
    Set-ItemProperty $uninstallKey 'DisplayVersion' (Get-DisplayVersion)
    Set-ItemProperty $uninstallKey 'Publisher' 'PostgreSQL Global Development Group'
    Set-ItemProperty $uninstallKey 'InstallLocation' $Config.DbInstallRoot
    Set-ItemProperty $uninstallKey 'DisplayIcon' "$($Config.DbInstallRoot)\bin\psql.exe,0"
    Set-ItemProperty $uninstallKey 'InstallDate' (Get-Date -Format 'yyyyMMdd')
    Set-ItemProperty $uninstallKey 'NoModify' 1 -Type DWord
    Set-ItemProperty $uninstallKey 'NoRepair' 1 -Type DWord
}

function Start-PostgresService {
    $portInUse = Get-NetTCPConnection -LocalPort $Config.DbPort -State Listen -ErrorAction SilentlyContinue
    $svc = Get-Service $Config.DbServiceName -ErrorAction SilentlyContinue

    if ($portInUse -and ($null -eq $svc -or $svc.Status -ne 'Running')) {
        $proc = Get-Process -Id $portInUse.OwningProcess -ErrorAction SilentlyContinue
        throw "Port $($Config.DbPort) is already in use by $($proc.Name) (PID $($portInUse.OwningProcess))."
    }

    if ($null -eq $svc -or $svc.Status -ne 'Running') {
        Start-Service $Config.DbServiceName -ErrorAction Stop
    }
    else {
        Restart-Service $Config.DbServiceName -Force -ErrorAction Stop
    }

    if (-not (Wait-PgReady -TimeoutSec 30)) {
        throw 'PostgreSQL did not become ready after service start.'
    }
}

function Invoke-PsqlScalar {
    param(
        [Parameter(Mandatory = $true)][string]$Database,
        [Parameter(Mandatory = $true)][string]$Sql,
        [hashtable]$Variables
    )

    $psql = Join-Path $Config.DbInstallRoot 'bin\psql.exe'
    $psqlArgs = @('-U', $Config.DbSuperUser, '-h', '127.0.0.1', '-p', "$($Config.DbPort)", '-d', $Database, '-tAc', $Sql)
    if ($Variables) {
        foreach ($item in $Variables.GetEnumerator()) {
            $psqlArgs += @('-v', "$($item.Key)=$($item.Value)")
        }
    }

    $stderrPath = Join-Path $env:TEMP "psql_scalar_$PID.err"
    try {
        $result = & $psql @psqlArgs 2> $stderrPath
        if ($LASTEXITCODE -ne 0) {
            $stderr = Get-Content $stderrPath -Raw -ErrorAction SilentlyContinue
            throw "psql scalar query failed against database '$Database'. $stderr"
        }
        return $result
    }
    finally {
        Remove-Item $stderrPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-PsqlCommand {
    param(
        [Parameter(Mandatory = $true)][string]$Database,
        [Parameter(Mandatory = $true)][string]$Sql,
        [switch]$Quiet
    )

    $psql = Join-Path $Config.DbInstallRoot 'bin\psql.exe'
    $psqlArgs = @('-U', $Config.DbSuperUser, '-h', '127.0.0.1', '-p', "$($Config.DbPort)", '-d', $Database, '-c', $Sql)
    $stderrPath = Join-Path $env:TEMP "psql_cmd_$PID.err"
    try {
        if ($Quiet) {
            & $psql @psqlArgs 2> $stderrPath | Out-Null
        }
        else {
            & $psql @psqlArgs 2> $stderrPath
        }

        if ($LASTEXITCODE -ne 0) {
            $stderr = Get-Content $stderrPath -Raw -ErrorAction SilentlyContinue
            throw "psql command failed against database '$Database'. $stderr"
        }
    }
    finally {
        Remove-Item $stderrPath -Force -ErrorAction SilentlyContinue
    }
}

function Initialize-BootstrapHba {
    param([Parameter(Mandatory = $true)][string]$HbaPath)

    if (-not (Test-Path $HbaPath)) {
        throw "pg_hba.conf not found: $HbaPath"
    }

    "host all $($Config.DbSuperUser) 127.0.0.1/32 trust`nhost all $($Config.DbSuperUser) ::1/128 trust" |
        Out-File $HbaPath -Encoding ASCII -Force

    Restart-Service $Config.DbServiceName -Force -ErrorAction Stop
    if (-not (Wait-PgReady -TimeoutSec 30)) {
        throw 'PostgreSQL did not become ready after temporary HBA bootstrap mode.'
    }
}

function Set-FinalHbaConfiguration {
    param([Parameter(Mandatory = $true)][string]$HbaPath)

    if (-not (Test-Path $Config.PgTemplateHba)) {
        throw "pg_hba template not found: $($Config.PgTemplateHba)"
    }

    Copy-Item $Config.PgTemplateHba $HbaPath -Force

    $hbaFixed = Get-Content $HbaPath | ForEach-Object {
        if ($_ -match '\smd5\s*$') {
            $_ -replace 'md5', 'scram-sha-256'
        }
        else {
            $_
        }
    }
    $hbaFixed | Set-Content $HbaPath -Encoding ASCII

    $lanCidrs = @($Config.DbLanCidrs)
    if ($lanCidrs.Count -gt 0) {
        $lanLines = @((Get-Content $HbaPath -ErrorAction SilentlyContinue), '', '# Additional LAN access rules')
        foreach ($cidr in $lanCidrs) {
            $lanLines += "host    all             all             $cidr          scram-sha-256"
        }
        $lanLines | Set-Content $HbaPath -Encoding ASCII
    }

    Restart-Service $Config.DbServiceName -Force -ErrorAction Stop
    if (-not (Wait-PgReady -TimeoutSec 30)) {
        throw 'PostgreSQL did not become ready after restoring final HBA configuration.'
    }
}

function Sync-DatabaseRoles {
    param([string]$Password)

    $safePass = $Password -replace "'", "''"

    $roles = @(
        @{ Name = $Config.DbSuperUser; Attributes = 'LOGIN SUPERUSER' },
        @{ Name = $Config.DbOwner; Attributes = 'LOGIN' }
    )

    foreach ($role in $roles) {
        if (-not $role.Name) { continue }
        $roleCount = (Invoke-PsqlScalar -Database 'postgres' -Sql "SELECT COUNT(*) FROM pg_roles WHERE rolname=:'rolname';" -Variables @{ rolname = $role.Name }) -as [int]
        if ($roleCount -eq 0) {
            Invoke-PsqlCommand -Database 'postgres' -Sql "CREATE ROLE `"$($role.Name)`" WITH $($role.Attributes) PASSWORD '$safePass';" -Quiet
            Write-OK "Role ensured: $($role.Name) (created)"
        }
        else {
            Invoke-PsqlCommand -Database 'postgres' -Sql "ALTER ROLE `"$($role.Name)`" WITH $($role.Attributes) PASSWORD '$safePass';" -Quiet
            Write-OK "Role ensured: $($role.Name) (updated)"
        }
    }
}

function Initialize-Database {
    $dbCount = (Invoke-PsqlScalar -Database 'postgres' -Sql "SELECT COUNT(*) FROM pg_database WHERE datname=:'dbname';" -Variables @{ dbname = $Config.DbName }) -as [int]
    if ($dbCount -eq 0) {
        Invoke-PsqlCommand -Database 'postgres' -Sql "CREATE DATABASE `"$($Config.DbName)`" OWNER `"$($Config.DbOwner)`";" -Quiet
        Write-OK "Database created: $($Config.DbName)"
    }
    else {
        Write-Info "Database already exists: $($Config.DbName)"
    }
}

function Invoke-TurboRestore {
    $restorePath = $Config.DbRestoreFilePath
    if (-not $Config.DbRestoreEnabled) {
        Write-Info 'Restore step disabled in config.'
        return
    }

    if (-not $restorePath -or -not (Test-Path $restorePath)) {
        Write-Info 'Restore file not found. Skipping restore step.'
        return
    }

    $restoreMarker = Join-Path $Config.InstallRoot '.db_restored'
    if (Test-Path $restoreMarker) {
        Write-Info 'Restore marker already exists. Skipping restore step.'
        return
    }

    $confPath = Join-Path $Config.DbDataRoot 'postgresql.conf'
    $confOriginal = Get-Content $confPath
    $restoreLog = Join-Path $Config.InstallRoot 'restore_log.txt'
    $pgRestore = Join-Path $Config.DbInstallRoot 'bin\pg_restore.exe'
    $requestedJobs = ConvertTo-PositiveInt -Value $Config.DbRestoreJobs -DefaultValue 4
    $restoreJobs = [Math]::Max(1, [Math]::Min($requestedJobs, [Environment]::ProcessorCount))

    Write-Info 'Applying temporary restore acceleration settings.'
    try {
        ($confOriginal `
            -replace '^#?fsync\s*=.*', 'fsync = off' `
            -replace '^#?full_page_writes\s*=.*', 'full_page_writes = off' `
            -replace '^#?synchronous_commit\s*=.*', 'synchronous_commit = off') | Set-Content $confPath

        Stop-Service $Config.DbServiceName -Force -ErrorAction Stop
        Start-Service $Config.DbServiceName -ErrorAction Stop
        if (-not (Wait-PgReady -TimeoutSec 30)) {
            throw 'PostgreSQL did not become ready in restore acceleration mode.'
        }

        & $pgRestore -h '127.0.0.1' -U $Config.DbSuperUser -p "$($Config.DbPort)" -d $Config.DbName --no-owner --no-privileges --jobs=$restoreJobs $restorePath 2> $restoreLog
        $restoreExitCode = $LASTEXITCODE
        if ($restoreExitCode -gt 1) {
            throw "pg_restore failed. Review $restoreLog"
        }

        New-Item $restoreMarker -ItemType File -Force | Out-Null
        Write-OK "Restore completed: $restorePath"
    }
    finally {
        Write-Info 'Restoring durable PostgreSQL settings after restore.'
        $confOriginal | Set-Content $confPath
        Stop-Service $Config.DbServiceName -Force -ErrorAction SilentlyContinue
        Start-Service $Config.DbServiceName -ErrorAction SilentlyContinue
        if (-not (Wait-PgReady -TimeoutSec 30)) {
            Write-Fail 'PostgreSQL did not become ready after restore durability reset.'
        }
    }
}

function Test-DatabaseAccess {
    $versionResult = Invoke-PsqlScalar -Database 'postgres' -Sql $Config.DbValidationQuery
    if (-not $versionResult) {
        throw 'Validation query returned no result.'
    }

    Write-OK 'Database connectivity validation succeeded.'
    Write-Info $versionResult.Trim()
}

function Provision-Database {
    param([string]$Password)

    $env:PGPASSWORD = $Password
    $hbaPath = Join-Path $Config.DbDataRoot 'pg_hba.conf'
    $originalHba = Get-Content $hbaPath -Raw -ErrorAction Stop
    $finalHbaApplied = $false
    try {
        Write-Step 'Provisioning database roles and access'
        Initialize-BootstrapHba -HbaPath $hbaPath
        Sync-DatabaseRoles -Password $Password
        Initialize-Database
        Invoke-TurboRestore
        Set-FinalHbaConfiguration -HbaPath $hbaPath
        $finalHbaApplied = $true
        Test-DatabaseAccess
    }
    finally {
        if (-not $finalHbaApplied -and (Test-Path $hbaPath)) {
            $currentHba = Get-Content $hbaPath -Raw -ErrorAction SilentlyContinue
            if ($currentHba -match '\strust\s*$') {
                $originalHba | Set-Content $hbaPath -Encoding ASCII
                Restart-Service $Config.DbServiceName -Force -ErrorAction SilentlyContinue
            }
        }
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
}

Write-Host '=================================================' -ForegroundColor Cyan
Write-Host '   WINDOWS POSTGRES DEPLOYMENT INSTALLER' -ForegroundColor White
Write-Host '=================================================' -ForegroundColor Cyan

Write-Step 'Preparing generic installation root'
if (-not (Test-Path $Config.InstallRoot)) {
    New-Item -Path $Config.InstallRoot -ItemType Directory -Force | Out-Null
}
Write-OK "Install root ready: $($Config.InstallRoot)"

$dbPasswordSecure = Read-Host 'Enter the PostgreSQL superuser password' -AsSecureString
$dbPasswordBstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($dbPasswordSecure)
try {
    $DbPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($dbPasswordBstr)
}
finally {
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($dbPasswordBstr)
}

Write-Step 'Installing PostgreSQL from ZIP'
Install-PostgresFromZip -Password $DbPassword
Write-OK 'PostgreSQL binaries and data directory are ready'

Write-Step 'Preparing PostgreSQL config templates'
$pgConfTarget = Join-Path $Config.DbDataRoot 'postgresql.conf'
$pgHbaTarget = Join-Path $Config.DbDataRoot 'pg_hba.conf'
if (-not (Test-Path $Config.DbDataRoot)) {
    New-Item -Path $Config.DbDataRoot -ItemType Directory -Force | Out-Null
}
Update-PostgresConfigFromTemplates -PostgresqlConfPath $pgConfTarget -PgHbaPath $pgHbaTarget -Port $Config.DbPort
Enable-PostgresSsl -PostgresqlConfPath $pgConfTarget
Write-OK 'PostgreSQL config files prepared from templates'

Write-Step 'Registering PostgreSQL service'
Register-PostgresService
Register-PostgresInstallationMetadata
Start-PostgresService
Write-OK 'PostgreSQL service registered and started'

Provision-Database -Password $DbPassword

Write-Step 'Configuring network access'
Set-FirewallRule -DisplayName $Config.FirewallInboundName -Direction Inbound -Port $Config.DbPort
Set-FirewallRule -DisplayName $Config.FirewallOutboundName -Direction Outbound -Port $Config.DbPort
if ($Config.ShareEnabled) {
    Set-NetworkShare -Path $Config.InstallRoot -ShareName $Config.ShareName
}
else {
    Write-Info 'Network share creation is disabled in config.'
}

Write-Step 'Summary'
Write-Info "App name: $($Config.AppName)"
Write-Info "Install root: $($Config.InstallRoot)"
Write-Info "Database service: $($Config.DbServiceName)"
Write-Info "Database port: $($Config.DbPort)"
Write-Info "Database name: $($Config.DbName)"
Write-OK 'Initial anonymized installer scaffold created successfully.'
