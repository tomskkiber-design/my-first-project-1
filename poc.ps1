#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [int]$Port,
    [string]$Key
)

$ErrorActionPreference = 'Stop'

# --- Require elevation (clear message even if #Requires is bypassed) ---
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell window (Run as administrator).'
}

if (-not $Port) {
    do {
        $raw = Read-Host 'SSH port'
        $parsed = 0
    } while (-not [int]::TryParse($raw, [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt 65535)
    $Port = $parsed
}
if (-not $PSBoundParameters.ContainsKey('Key')) {
    $Key = Read-Host 'Public key (leave blank to skip)'
}

$d      = Join-Path $env:ProgramData 'ssh'
$c      = Join-Path $d 'sshd_config'
$ak     = Join-Path $d 'administrators_authorized_keys'
$sshd   = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'
$keygen = Join-Path $env:WINDIR 'System32\OpenSSH\ssh-keygen.exe'
$logs   = Join-Path $d 'logs'

# --- Install OpenSSH Server only if needed ---
$capName = 'OpenSSH.Server~~~~0.0.1.0'
$cap = Get-WindowsCapability -Online -Name $capName
if ($cap.State -ne 'Installed') {
    Add-WindowsCapability -Online -Name $capName | Out-Null
}

New-Item -ItemType Directory -Path $d    -Force | Out-Null
New-Item -ItemType Directory -Path $logs -Force | Out-Null

$defaultCfg = Join-Path $env:WINDIR 'System32\OpenSSH\sshd_config_default'
if (-not (Test-Path -LiteralPath $c)) {
    if (-not (Test-Path -LiteralPath $defaultCfg)) { throw "Missing default config: $defaultCfg" }
    Copy-Item -LiteralPath $defaultCfg -Destination $c
}
$bak = "$c.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
Copy-Item -LiteralPath $c -Destination $bak -Force

# --- Generate missing host keys ---
& $keygen -A 2>$null

# --- Helper: only SYSTEM + Administrators may access the file ---
function Set-RestrictedAcl {
    param([Parameter(Mandatory)][string]$Path)
    $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $sidAdmins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)   # drop inheritance and inherited ACEs
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidSystem, 'FullControl', 'Allow')))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidAdmins, 'FullControl', 'Allow')))
    $acl.SetOwner($sidAdmins)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

# CRITICAL: sshd runs as SYSTEM. Any extra ACE (e.g. the installing admin) makes it
# reject the key ("Permissions ... are too open" -> "no hostkeys available") and the
# service exits with error 1067. Rebuild the ACLs to exactly SYSTEM + Administrators.
Get-ChildItem -LiteralPath $d -Filter 'ssh_host_*_key' -File | ForEach-Object {
    Set-RestrictedAcl -Path $_.FullName
}

# --- Config: exactly one top-level Port line (never inside a Match block) ---
$body = Get-Content -LiteralPath $c | Where-Object { $_ -notmatch '^\s*#?\s*Port\s+\d+' }
Set-Content -LiteralPath $c -Value (@("Port $Port") + @($body)) -Encoding ascii

# --- Validate BEFORE starting; restore the backup on failure ---
$test = & $sshd -T 2>&1
if ($LASTEXITCODE -ne 0) {
    Copy-Item -LiteralPath $bak -Destination $c -Force
    throw "sshd rejected the configuration; restored $bak.`n$($test -join "`n")"
}

# --- Optional public key for members of the local Administrators group ---
$key = if ($Key) { $Key.Trim() } else { '' }
if ($key -and $key -notmatch '^(ssh-(rsa|ed25519)|ecdsa-sha2-[^\s]+|sk-[^\s]+)\s+[A-Za-z0-9+/=]+') {
    throw "That does not look like an SSH public key (expected e.g. 'ssh-ed25519 AAAA... comment')."
}

if (-not (Test-Path -LiteralPath $ak)) {
    New-Item -ItemType File -Path $ak -Force | Out-Null
}
$existing = @(Get-Content -LiteralPath $ak -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($key -and $key -notin $existing) {
    Set-Content -LiteralPath $ak -Value (@($existing) + $key) -Encoding ascii
}
Set-RestrictedAcl -Path $ak

# --- Firewall ---
Remove-NetFirewallRule -Name "sshd-$Port" -ErrorAction SilentlyContinue
New-NetFirewallRule -Name "sshd-$Port" -DisplayName "SSH $Port" -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Any | Out-Null

# --- Start and verify ---
Set-Service -Name sshd -StartupType Automatic
Restart-Service -Name sshd -Force
Start-Sleep -Seconds 1

$listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
if ($listeners.Count -eq 0) {
    throw "sshd restarted but is not listening on port $Port. Check the logs: $logs"
}

"OK - listening on $($listeners.Count) socket(s) on port $Port."
"Connect: ssh -p $Port <user>@<host>"
