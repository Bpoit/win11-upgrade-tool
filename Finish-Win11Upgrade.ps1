<#
.SYNOPSIS
    Phase 2 of the Windows 11 upgrade automation. Runs automatically via
    RunOnce after the upgrade completes.

.DESCRIPTION
    - Installs the target application (configure $AppInstallerPath + $AppInstallArgs)
    - Restores DNS settings from the backup file written by Phase 1
    - Runs gpupdate /force to re-sync with Active Directory
    - Cleans up the RunOnce entry (RunOnce auto-removes, but we log it)

.NOTES
    Runs in SYSTEM context via RunOnce, before the user logs in (depending on RunOnce flavor).
    All logs go to C:\Win11Upgrade\upgrade.log.
#>

param(
    [string]$WorkDir = 'C:\Win11Upgrade',

    # ---- CONFIGURE YOUR APP INSTALL HERE ----
    # Examples:
    #   MSI: $AppInstallerPath = '\\titan.us\netlogon\Apps\MyApp.msi'
    #        $AppInstallArgs   = '/qn /norestart'
    #   EXE: $AppInstallerPath = '\\titan.us\netlogon\Apps\MyApp.exe'
    #        $AppInstallArgs   = '/S'
    [string]$AppInstallerPath = '',   # <-- fill this in
    [string]$AppInstallArgs   = ''    # <-- fill this in
)

$ErrorActionPreference = 'Continue'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] [$Level] [Phase2] $Message"
    Write-Host $line
    Add-Content -Path "$WorkDir\upgrade.log" -Value $line -ErrorAction SilentlyContinue
}

Write-Log "=== Phase 2 starting ==="
Write-Log "OS: $((Get-CimInstance Win32_OperatingSystem).Caption) build $((Get-CimInstance Win32_OperatingSystem).BuildNumber)"

# --- Restore DNS first so app installer can reach internal shares ------
$dnsBackupPath = "$WorkDir\dns-backup.json"
if (Test-Path $dnsBackupPath) {
    Write-Log "Restoring DNS from $dnsBackupPath"
    try {
        $dnsBackup = Get-Content $dnsBackupPath -Raw | ConvertFrom-Json
        foreach ($entry in $dnsBackup) {
            try {
                if ($entry.ServerAddresses -and $entry.ServerAddresses.Count -gt 0) {
                    Set-DnsClientServerAddress -InterfaceIndex $entry.InterfaceIndex `
                        -ServerAddresses $entry.ServerAddresses -ErrorAction Stop
                    Write-Log "  Restored $($entry.InterfaceAlias) -> $($entry.ServerAddresses -join ', ')"
                } else {
                    # Original was DHCP — reset to DHCP
                    Set-DnsClientServerAddress -InterfaceIndex $entry.InterfaceIndex -ResetServerAddresses
                    Write-Log "  Reset $($entry.InterfaceAlias) to DHCP-provided DNS"
                }
            } catch {
                Write-Log "  Failed to restore $($entry.InterfaceAlias): $($_.Exception.Message)" 'WARN'
            }
        }
        Clear-DnsClientCache
        ipconfig /registerdns | Out-Null
        Write-Log "DNS cache cleared and re-registered"
    } catch {
        Write-Log "Failed to parse/restore DNS backup: $($_.Exception.Message)" 'ERROR'
    }
} else {
    Write-Log "DNS backup not found at $dnsBackupPath — restoring all adapters to DHCP" 'WARN'
    Get-NetAdapter | Where-Object Status -eq 'Up' | ForEach-Object {
        Set-DnsClientServerAddress -InterfaceIndex $_.ifIndex -ResetServerAddresses
    }
}

# Give DNS a moment to settle
Start-Sleep -Seconds 5

# --- Verify domain is reachable -----------------------------------------
$domain = (Get-CimInstance Win32_ComputerSystem).Domain
Write-Log "Testing domain resolution: $domain"
$retries = 0
$dcReachable = $false
while ($retries -lt 6 -and -not $dcReachable) {
    nltest /dsgetdc:$domain 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $dcReachable = $true
        Write-Log "DC is reachable."
    } else {
        $retries++
        Write-Log "DC not yet reachable, retry $retries/6 in 10s..."
        Start-Sleep -Seconds 10
    }
}
if (-not $dcReachable) {
    Write-Log "DC still unreachable after retries. Continuing anyway; manual intervention may be needed." 'WARN'
}

# --- Install the application -------------------------------------------
if ([string]::IsNullOrWhiteSpace($AppInstallerPath)) {
    Write-Log "No AppInstallerPath configured — skipping app install step." 'WARN'
} else {
    Write-Log "Installing app: $AppInstallerPath $AppInstallArgs"
    if (-not (Test-Path $AppInstallerPath)) {
        Write-Log "Installer not found at $AppInstallerPath — skipping." 'ERROR'
    } else {
        try {
            $ext = [System.IO.Path]::GetExtension($AppInstallerPath).ToLower()
            if ($ext -eq '.msi') {
                $msiArgs = "/i `"$AppInstallerPath`" $AppInstallArgs /l*v `"$WorkDir\appinstall.log`""
                $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
            } else {
                $p = Start-Process -FilePath $AppInstallerPath -ArgumentList $AppInstallArgs -Wait -PassThru
            }
            Write-Log "Installer exit code: $($p.ExitCode)"
            if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
                Write-Log "Installer returned non-success exit code." 'WARN'
            } elseif ($p.ExitCode -eq 3010) {
                Write-Log "Installer requested reboot (exit 3010)."
            }
        } catch {
            Write-Log "App install failed: $($_.Exception.Message)" 'ERROR'
        }
    }
}

# --- Run gpupdate to re-sync with the domain ----------------------------
Write-Log "Running gpupdate /force ..."
try {
    $gp = Start-Process gpupdate.exe -ArgumentList '/force' -Wait -PassThru -NoNewWindow
    Write-Log "gpupdate exit code: $($gp.ExitCode)"
} catch {
    Write-Log "gpupdate failed: $($_.Exception.Message)" 'WARN'
}

# --- Verify Win11 install -----------------------------------------------
$os = Get-CimInstance Win32_OperatingSystem
Write-Log "Final OS state: $($os.Caption) — Build $($os.BuildNumber)"
if ($os.BuildNumber -ge 22000) {
    Write-Log "Windows 11 confirmed."
} else {
    Write-Log "Build $($os.BuildNumber) — Windows 11 not detected. Upgrade may have rolled back." 'ERROR'
}

Write-Log "=== Phase 2 complete ==="
