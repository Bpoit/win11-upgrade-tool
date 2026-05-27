<#
.SYNOPSIS
    Automates a Windows 11 in-place upgrade on a domain-joined machine where
    Group Policy disables UAC (EnableLUA=0), which blocks setup.exe.

.DESCRIPTION
    Phase 1 (this script):
      - Pre-flight checks (admin, disk, BitLocker, ISO present)
      - Backs up current DNS config to C:\Win11Upgrade\dns-backup.json
      - Sets EnableLUA = 1
      - Repoints DNS to public resolvers so AD GP refresh can't undo EnableLUA
      - Registers Finish-Win11Upgrade.ps1 as a RunOnce for post-upgrade
      - Mounts ISO and launches setup.exe with unattended upgrade switches
      - Setup will reboot the machine several times during the upgrade

    Phase 2 (Finish-Win11Upgrade.ps1):
      - Runs automatically on first login after upgrade completes
      - Installs your app (placeholder — fill in $AppInstallerPath)
      - Restores original DNS
      - Runs gpupdate /force to re-sync with the domain

.PARAMETER IsoPath
    Full path to the Windows 11 ISO file.

.PARAMETER PublicDns
    DNS servers to use temporarily. Default: Cloudflare + Google.

.EXAMPLE
    .\Start-Win11Upgrade.ps1 -IsoPath "C:\ISOs\Win11_24H2.iso"

.NOTES
    Run from an ELEVATED PowerShell session.
    Make sure BitLocker recovery key is in AD before running.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateScript({ Test-Path $_ -PathType Leaf })]
    [string]$IsoPath,

    [string[]]$PublicDns = @('1.1.1.1', '8.8.8.8'),

    [string]$WorkDir = 'C:\Win11Upgrade'
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] [$Level] $Message"
    Write-Host $line
    Add-Content -Path "$WorkDir\upgrade.log" -Value $line -ErrorAction SilentlyContinue
}

# --- Pre-flight ---------------------------------------------------------
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "This script must be run from an elevated PowerShell session."
}

New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
Write-Log "=== Windows 11 upgrade automation starting ==="
Write-Log "ISO: $IsoPath"
Write-Log "Work dir: $WorkDir"

# Disk space check (need ~20 GB on C:)
$cDrive = Get-PSDrive -Name C
$freeGB = [math]::Round($cDrive.Free / 1GB, 1)
Write-Log "Free space on C: $freeGB GB"
if ($freeGB -lt 25) {
    throw "Insufficient free space on C: ($freeGB GB). Windows 11 setup needs at least 20 GB. Free up space and re-run."
}

# BitLocker check
try {
    $bl = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction Stop
    Write-Log "BitLocker on C: ProtectionStatus=$($bl.ProtectionStatus), VolumeStatus=$($bl.VolumeStatus)"
    if ($bl.ProtectionStatus -eq 'On') {
        Write-Log "BitLocker is ON. Ensure recovery key is escrowed in AD before proceeding." 'WARN'
        Write-Log "Suspending BitLocker for 1 reboot cycle to avoid recovery key prompts during upgrade."
        Suspend-BitLocker -MountPoint 'C:' -RebootCount 1 | Out-Null
    }
} catch {
    Write-Log "BitLocker check skipped: $($_.Exception.Message)" 'WARN'
}

# --- Backup current DNS -------------------------------------------------
Write-Log "Backing up current DNS configuration..."
$adapters = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -eq $true }
$dnsBackup = foreach ($a in $adapters) {
    $dns = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4
    [pscustomobject]@{
        InterfaceIndex = $a.ifIndex
        InterfaceAlias = $a.Name
        ServerAddresses = $dns.ServerAddresses
    }
}
$dnsBackup | ConvertTo-Json -Depth 5 | Set-Content "$WorkDir\dns-backup.json"
Write-Log "DNS backup written to $WorkDir\dns-backup.json"
foreach ($entry in $dnsBackup) {
    Write-Log "  $($entry.InterfaceAlias) (idx $($entry.InterfaceIndex)): $($entry.ServerAddresses -join ', ')"
}

# --- Enable UAC --------------------------------------------------------
Write-Log "Setting EnableLUA = 1 (re-enabling UAC) ..."
New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' `
    -Name 'EnableLUA' -PropertyType DWord -Value 1 -Force | Out-Null
$verify = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name 'EnableLUA').EnableLUA
if ($verify -ne 1) { throw "Failed to set EnableLUA to 1." }
Write-Log "EnableLUA confirmed = 1"

# --- Switch DNS to public ----------------------------------------------
Write-Log "Switching active adapters to public DNS: $($PublicDns -join ', ')"
foreach ($a in $adapters) {
    try {
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $PublicDns
        Write-Log "  Updated $($a.Name)"
    } catch {
        Write-Log "  Failed to update $($a.Name): $($_.Exception.Message)" 'WARN'
    }
}
Clear-DnsClientCache
Write-Log "DNS cache cleared"

# Verify DC is unreachable
Write-Log "Verifying domain controller is unreachable..."
$domain = (Get-CimInstance Win32_ComputerSystem).Domain
try {
    $dcTest = nltest /dsgetdc:$domain 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Log "WARNING: DC is still reachable. Check for secondary adapters, VPN, or hosts file." 'WARN'
        Write-Log "nltest output: $dcTest" 'WARN'
    } else {
        Write-Log "Good: DC is unreachable (nltest failed as expected)"
    }
} catch {
    Write-Log "DC unreachable (nltest threw): $($_.Exception.Message)"
}

# --- Stage Phase 2 script -----------------------------------------------
$phase2Path = "$WorkDir\Finish-Win11Upgrade.ps1"
Write-Log "Staging Phase 2 script at $phase2Path"

# (Phase 2 script content is written from a separate file at deployment time;
#  see Finish-Win11Upgrade.ps1)
if (-not (Test-Path $phase2Path)) {
    throw "Phase 2 script not found at $phase2Path. Copy Finish-Win11Upgrade.ps1 there before running this."
}

# Register RunOnce so Phase 2 runs after the upgrade reboots
Write-Log "Registering RunOnce for post-upgrade Phase 2..."
$runOnceCmd = "powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$phase2Path`""
Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce' `
    -Name '!Win11UpgradeFinish' -Value $runOnceCmd
# The leading "!" makes RunOnce run even if there's an error (and runs at boot for all users)

# --- Mount ISO and launch setup.exe -------------------------------------
Write-Log "Mounting ISO: $IsoPath"
$mount = Mount-DiskImage -ImagePath $IsoPath -PassThru
Start-Sleep -Seconds 3
$driveLetter = ($mount | Get-Volume).DriveLetter
if (-not $driveLetter) { throw "Failed to get drive letter from mounted ISO." }
$setupExe = "${driveLetter}:\setup.exe"
Write-Log "ISO mounted at ${driveLetter}: — setup.exe path: $setupExe"
if (-not (Test-Path $setupExe)) { throw "setup.exe not found at $setupExe" }

# Setup switches:
#   /auto upgrade             = in-place upgrade, keep files and apps
#   /quiet                    = no UI
#   /eula accept              = accept license
#   /dynamicupdate enable     = grab latest setup/driver updates (needs internet — public DNS still works)
#   /compat IgnoreWarning     = skip non-blocking compat warnings
#   /copylogs <path>          = copy setup logs to a known place if it fails
$setupArgs = @(
    '/auto', 'upgrade',
    '/quiet',
    '/eula', 'accept',
    '/dynamicupdate', 'enable',
    '/compat', 'IgnoreWarning',
    '/copylogs', "$WorkDir\setuplogs"
)

Write-Log "Launching: $setupExe $($setupArgs -join ' ')"
Write-Log "The machine will reboot multiple times during the upgrade. Phase 2 runs automatically on first login after completion."
Start-Process -FilePath $setupExe -ArgumentList $setupArgs -Wait:$false
Write-Log "Setup launched. Exiting Phase 1."
