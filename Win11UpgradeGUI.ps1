<#
.SYNOPSIS
    GUI wrapper for the Windows 11 in-place upgrade automation.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    [System.Windows.Forms.MessageBox]::Show(
        "This tool must be run as Administrator.`n`nRight-click and choose 'Run as administrator'.",
        "Elevation Required", 'OK', 'Error') | Out-Null
    exit 1
}

$Script:WorkDir   = 'C:\Win11Upgrade'
$Script:DnsBackup = "$Script:WorkDir\dns-backup.json"
$Script:LogFile   = "$Script:WorkDir\upgrade.log"
$Script:Running   = $false
if (-not (Test-Path $Script:WorkDir)) {
    New-Item -ItemType Directory -Path $Script:WorkDir -Force | Out-Null
}

function Write-GuiLog {
    param([string]$Message, [string]$Level = 'INFO')
    $ts = Get-Date -Format 'HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    Add-Content -Path $Script:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Message" -ErrorAction SilentlyContinue
    if ($txtLog) {
        $color = switch ($Level) {
            'ERROR' { 'Red' }
            'WARN'  { 'DarkOrange' }
            'OK'    { 'Green' }
            default { 'Black' }
        }
        $txtLog.SelectionStart = $txtLog.TextLength
        $txtLog.SelectionLength = 0
        $txtLog.SelectionColor = [System.Drawing.Color]::FromName($color)
        $txtLog.AppendText("$line`r`n")
        $txtLog.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Set-Status {
    param([string]$Text, [string]$Color = 'Black')
    $lblStatus.Text = $Text
    $lblStatus.ForeColor = [System.Drawing.Color]::FromName($Color)
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-StepStatus {
    param([System.Windows.Forms.Label]$Label, [string]$State)
    $map = @{
        'pending' = @{ Text = '[ ] Pending';   Color = 'Gray' }
        'running' = @{ Text = '... Running';   Color = 'DodgerBlue' }
        'done'    = @{ Text = '[OK] Done';     Color = 'Green' }
        'fail'    = @{ Text = '[X] Failed';    Color = 'Red' }
        'skip'    = @{ Text = '[-] Skipped';   Color = 'DarkOrange' }
    }
    $cfg = $map[$State]
    $Label.Text = $cfg.Text
    $Label.ForeColor = [System.Drawing.Color]::FromName($cfg.Color)
    [System.Windows.Forms.Application]::DoEvents()
}

function Lock-UI { param([bool]$Locked)
    $btnStart.Enabled      = -not $Locked
    $btnDryRun.Enabled     = -not $Locked
    $btnRestoreDns.Enabled = -not $Locked
    $btnBrowseIso.Enabled  = -not $Locked
    $btnBrowseApp.Enabled  = -not $Locked
    $txtIso.Enabled        = -not $Locked
    $txtApp.Enabled        = -not $Locked
    $txtAppArgs.Enabled    = -not $Locked
    $txtDns.Enabled        = -not $Locked
    $Script:Running        = $Locked
}

function Get-Phase2Script {
    param([string]$AppInstallerPath, [string]$AppInstallArgs)
    $appPathEsc = $AppInstallerPath -replace "'", "''"
    $appArgsEsc = $AppInstallArgs -replace "'", "''"
    @"
`$ErrorActionPreference = 'Continue'
`$WorkDir = '$Script:WorkDir'
`$AppInstallerPath = '$appPathEsc'
`$AppInstallArgs   = '$appArgsEsc'

function Write-Log { param([string]`$Message, [string]`$Level='INFO')
    `$ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -Path "`$WorkDir\upgrade.log" -Value "[`$ts] [`$Level] [Phase2] `$Message" -ErrorAction SilentlyContinue
}

Write-Log "=== Phase 2 starting ==="
Write-Log "OS: `$((Get-CimInstance Win32_OperatingSystem).Caption) build `$((Get-CimInstance Win32_OperatingSystem).BuildNumber)"

`$dnsBackupPath = "`$WorkDir\dns-backup.json"
if (Test-Path `$dnsBackupPath) {
    try {
        `$b = Get-Content `$dnsBackupPath -Raw | ConvertFrom-Json
        foreach (`$e in `$b) {
            try {
                if (`$e.ServerAddresses -and `$e.ServerAddresses.Count -gt 0) {
                    Set-DnsClientServerAddress -InterfaceIndex `$e.InterfaceIndex -ServerAddresses `$e.ServerAddresses
                    Write-Log "Restored `$(`$e.InterfaceAlias) -> `$(`$e.ServerAddresses -join ', ')"
                } else {
                    Set-DnsClientServerAddress -InterfaceIndex `$e.InterfaceIndex -ResetServerAddresses
                    Write-Log "Reset `$(`$e.InterfaceAlias) to DHCP"
                }
            } catch { Write-Log "Failed `$(`$e.InterfaceAlias): `$(`$_.Exception.Message)" 'WARN' }
        }
        Clear-DnsClientCache
        ipconfig /registerdns | Out-Null
    } catch { Write-Log "DNS restore parse failed: `$(`$_.Exception.Message)" 'ERROR' }
}
Start-Sleep -Seconds 5

`$domain = (Get-CimInstance Win32_ComputerSystem).Domain
for (`$i=0; `$i -lt 6; `$i++) {
    nltest /dsgetdc:`$domain 2>&1 | Out-Null
    if (`$LASTEXITCODE -eq 0) { Write-Log "DC reachable"; break }
    Start-Sleep -Seconds 10
}

if (-not [string]::IsNullOrWhiteSpace(`$AppInstallerPath)) {
    if (Test-Path `$AppInstallerPath) {
        try {
            `$ext = [System.IO.Path]::GetExtension(`$AppInstallerPath).ToLower()
            if (`$ext -eq '.msi') {
                `$margs = "/i ```"`$AppInstallerPath```" `$AppInstallArgs /l*v ```"`$WorkDir\appinstall.log```""
                `$p = Start-Process msiexec.exe -ArgumentList `$margs -Wait -PassThru
            } else {
                `$p = Start-Process -FilePath `$AppInstallerPath -ArgumentList `$AppInstallArgs -Wait -PassThru
            }
            Write-Log "Installer exit code: `$(`$p.ExitCode)"
        } catch { Write-Log "App install failed: `$(`$_.Exception.Message)" 'ERROR' }
    } else { Write-Log "Installer not found at `$AppInstallerPath" 'ERROR' }
} else { Write-Log "No app configured - skipping" 'WARN' }

try {
    `$g = Start-Process gpupdate.exe -ArgumentList '/force' -Wait -PassThru -NoNewWindow
    Write-Log "gpupdate exit: `$(`$g.ExitCode)"
} catch { Write-Log "gpupdate failed: `$(`$_.Exception.Message)" 'WARN' }

`$os = Get-CimInstance Win32_OperatingSystem
Write-Log "Final: `$(`$os.Caption) build `$(`$os.BuildNumber)"
Write-Log "=== Phase 2 complete ==="
"@
}

function Invoke-Upgrade {
    param([bool]$DryRun)

    Lock-UI -Locked $true
    foreach ($lbl in $stepLabels) { Set-StepStatus -Label $lbl -State 'pending' }
    $txtLog.Clear()

    $isoPath = $txtIso.Text.Trim()
    $appPath = $txtApp.Text.Trim()
    $appArgs = $txtAppArgs.Text.Trim()
    $dnsList = $txtDns.Text.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }

    Write-GuiLog "=== Upgrade run starting (DryRun=$DryRun) ===" 'OK'
    Write-GuiLog "ISO: $isoPath"
    Write-GuiLog "App: $appPath $appArgs"
    Write-GuiLog "Public DNS: $($dnsList -join ', ')"

    Set-StepStatus -Label $stepPreflight -State 'running'
    Set-Status "Running pre-flight checks..." 'DodgerBlue'

    if (-not (Test-Path $isoPath)) {
        Write-GuiLog "ISO not found at $isoPath" 'ERROR'
        Set-StepStatus -Label $stepPreflight -State 'fail'
        Set-Status "Failed: ISO not found" 'Red'
        Lock-UI -Locked $false
        return
    }
    $freeGB = [math]::Round((Get-PSDrive C).Free / 1GB, 1)
    Write-GuiLog "Free space on C: $freeGB GB"
    if ($freeGB -lt 25) {
        Write-GuiLog "Insufficient disk space ($freeGB GB free, need 25+)" 'ERROR'
        Set-StepStatus -Label $stepPreflight -State 'fail'
        Set-Status "Failed: low disk space" 'Red'
        Lock-UI -Locked $false
        return
    }
    try {
        $bl = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction Stop
        Write-GuiLog "BitLocker: ProtectionStatus=$($bl.ProtectionStatus)"
        if ($bl.ProtectionStatus -eq 'On' -and -not $DryRun) {
            Write-GuiLog "Suspending BitLocker for 1 reboot..." 'WARN'
            Suspend-BitLocker -MountPoint 'C:' -RebootCount 1 | Out-Null
        }
    } catch {
        Write-GuiLog "BitLocker check skipped: $($_.Exception.Message)" 'WARN'
    }
    Set-StepStatus -Label $stepPreflight -State 'done'

    Set-StepStatus -Label $stepBackupDns -State 'running'
    Set-Status "Backing up DNS..." 'DodgerBlue'
    try {
        $adapters = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -eq $true }
        $dnsBackup = foreach ($a in $adapters) {
            $dns = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4
            [pscustomobject]@{
                InterfaceIndex  = $a.ifIndex
                InterfaceAlias  = $a.Name
                ServerAddresses = @($dns.ServerAddresses)
            }
        }
        $dnsBackup | ConvertTo-Json -Depth 5 | Set-Content $Script:DnsBackup
        foreach ($e in $dnsBackup) {
            Write-GuiLog "  $($e.InterfaceAlias): $($e.ServerAddresses -join ', ')"
        }
        Write-GuiLog "DNS backup saved to $Script:DnsBackup" 'OK'
        Set-StepStatus -Label $stepBackupDns -State 'done'
    } catch {
        Write-GuiLog "DNS backup failed: $($_.Exception.Message)" 'ERROR'
        Set-StepStatus -Label $stepBackupDns -State 'fail'
        Set-Status "Failed: DNS backup" 'Red'
        Lock-UI -Locked $false
        return
    }

    Set-StepStatus -Label $stepEnableUac -State 'running'
    Set-Status "Enabling UAC (EnableLUA=1)..." 'DodgerBlue'
    if ($DryRun) {
        Write-GuiLog "[DRY RUN] Would set EnableLUA=1" 'WARN'
        Set-StepStatus -Label $stepEnableUac -State 'skip'
    } else {
        try {
            New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' `
                -Name 'EnableLUA' -PropertyType DWord -Value 1 -Force | Out-Null
            $v = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name 'EnableLUA').EnableLUA
            if ($v -ne 1) { throw "EnableLUA still not 1 after write" }
            Write-GuiLog "EnableLUA = 1 confirmed" 'OK'
            Set-StepStatus -Label $stepEnableUac -State 'done'
        } catch {
            Write-GuiLog "Failed to set EnableLUA: $($_.Exception.Message)" 'ERROR'
            Set-StepStatus -Label $stepEnableUac -State 'fail'
            Set-Status "Failed: UAC registry write" 'Red'
            Lock-UI -Locked $false
            return
        }
    }

    Set-StepStatus -Label $stepSwitchDns -State 'running'
    Set-Status "Switching to public DNS..." 'DodgerBlue'
    if ($DryRun) {
        Write-GuiLog "[DRY RUN] Would switch DNS to: $($dnsList -join ', ')" 'WARN'
        Set-StepStatus -Label $stepSwitchDns -State 'skip'
    } else {
        try {
            foreach ($a in $adapters) {
                Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $dnsList
                Write-GuiLog "  Set $($a.Name) DNS to $($dnsList -join ', ')"
            }
            Clear-DnsClientCache
            $domain = (Get-CimInstance Win32_ComputerSystem).Domain
            nltest /dsgetdc:$domain 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Write-GuiLog "DC is unreachable (expected)" 'OK'
            } else {
                Write-GuiLog "WARN: DC still reachable. Check VPN or secondary adapters." 'WARN'
            }
            Set-StepStatus -Label $stepSwitchDns -State 'done'
        } catch {
            Write-GuiLog "DNS switch failed: $($_.Exception.Message)" 'ERROR'
            Set-StepStatus -Label $stepSwitchDns -State 'fail'
            Set-Status "Failed: DNS switch" 'Red'
            Lock-UI -Locked $false
            return
        }
    }

    Set-StepStatus -Label $stepStagePhase2 -State 'running'
    Set-Status "Staging post-upgrade script..." 'DodgerBlue'
    $phase2 = "$Script:WorkDir\Finish-Win11Upgrade.ps1"
    try {
        $phase2Script = Get-Phase2Script -AppInstallerPath $appPath -AppInstallArgs $appArgs
        Set-Content -Path $phase2 -Value $phase2Script -Encoding UTF8
        Write-GuiLog "Phase 2 written to $phase2"
        if ($DryRun) {
            Write-GuiLog "[DRY RUN] Would register RunOnce" 'WARN'
            Set-StepStatus -Label $stepStagePhase2 -State 'skip'
        } else {
            $cmd = "powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$phase2`""
            Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce' `
                -Name '!Win11UpgradeFinish' -Value $cmd
            Write-GuiLog "RunOnce registered" 'OK'
            Set-StepStatus -Label $stepStagePhase2 -State 'done'
        }
    } catch {
        Write-GuiLog "Phase 2 staging failed: $($_.Exception.Message)" 'ERROR'
        Set-StepStatus -Label $stepStagePhase2 -State 'fail'
        Set-Status "Failed: Phase 2 staging" 'Red'
        Lock-UI -Locked $false
        return
    }

    Set-StepStatus -Label $stepLaunchSetup -State 'running'
    Set-Status "Launching Windows 11 setup..." 'DodgerBlue'
    try {
        $mount = Mount-DiskImage -ImagePath $isoPath -PassThru
        Start-Sleep -Seconds 3
        $driveLetter = ($mount | Get-Volume).DriveLetter
        $setupExe = "${driveLetter}:\setup.exe"
        if (-not (Test-Path $setupExe)) { throw "setup.exe not at $setupExe" }
        Write-GuiLog "ISO mounted at ${driveLetter}:"
        $setupArgs = @('/auto','upgrade','/quiet','/eula','accept','/dynamicupdate','enable','/compat','IgnoreWarning','/copylogs',"$Script:WorkDir\setuplogs")

        if ($DryRun) {
            Write-GuiLog "[DRY RUN] Would launch: $setupExe $($setupArgs -join ' ')" 'WARN'
            Write-GuiLog "[DRY RUN] Unmounting ISO" 'WARN'
            Dismount-DiskImage -ImagePath $isoPath | Out-Null
            Set-StepStatus -Label $stepLaunchSetup -State 'skip'
            Set-Status "Dry run complete - no upgrade started." 'DarkOrange'
        } else {
            Start-Process -FilePath $setupExe -ArgumentList $setupArgs
            Write-GuiLog "setup.exe launched. Machine will reboot during upgrade." 'OK'
            Set-StepStatus -Label $stepLaunchSetup -State 'done'
            Set-Status "Upgrade in progress. Phase 2 runs after reboot." 'Green'
        }
    } catch {
        Write-GuiLog "Setup launch failed: $($_.Exception.Message)" 'ERROR'
        Set-StepStatus -Label $stepLaunchSetup -State 'fail'
        Set-Status "Failed: setup launch" 'Red'
        Lock-UI -Locked $false
        return
    }

    if ($DryRun) {
        Write-GuiLog "=== Dry run complete - system unchanged on real-action steps ===" 'OK'
    } else {
        Write-GuiLog "=== Phase 1 complete - upgrade is now running ===" 'OK'
    }
    Lock-UI -Locked $false
}

function Invoke-DnsRestore {
    Lock-UI -Locked $true
    $txtLog.Clear()
    Write-GuiLog "=== Manual DNS restore ===" 'OK'
    if (-not (Test-Path $Script:DnsBackup)) {
        Write-GuiLog "No DNS backup file found at $Script:DnsBackup" 'ERROR'
        Write-GuiLog "Resetting all 'Up' adapters to DHCP-provided DNS instead..." 'WARN'
        try {
            Get-NetAdapter | Where-Object Status -eq 'Up' | ForEach-Object {
                Set-DnsClientServerAddress -InterfaceIndex $_.ifIndex -ResetServerAddresses
                Write-GuiLog "  Reset $($_.Name) to DHCP"
            }
            Set-Status "DNS reset to DHCP" 'Green'
        } catch {
            Write-GuiLog "Reset failed: $($_.Exception.Message)" 'ERROR'
            Set-Status "Reset failed" 'Red'
        }
        Lock-UI -Locked $false
        return
    }
    try {
        $b = Get-Content $Script:DnsBackup -Raw | ConvertFrom-Json
        foreach ($e in $b) {
            if ($e.ServerAddresses -and $e.ServerAddresses.Count -gt 0) {
                Set-DnsClientServerAddress -InterfaceIndex $e.InterfaceIndex -ServerAddresses $e.ServerAddresses
                Write-GuiLog "Restored $($e.InterfaceAlias) -> $($e.ServerAddresses -join ', ')" 'OK'
            } else {
                Set-DnsClientServerAddress -InterfaceIndex $e.InterfaceIndex -ResetServerAddresses
                Write-GuiLog "Reset $($e.InterfaceAlias) to DHCP" 'OK'
            }
        }
        Clear-DnsClientCache
        ipconfig /registerdns | Out-Null
        Set-Status "DNS restored from backup" 'Green'
    } catch {
        Write-GuiLog "Restore failed: $($_.Exception.Message)" 'ERROR'
        Set-Status "Restore failed" 'Red'
    }
    Lock-UI -Locked $false
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "Windows 11 Upgrade Tool"
$form.Size = New-Object System.Drawing.Size(820, 720)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = "Windows 11 In-Place Upgrade"
$lblTitle.Font = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
$lblTitle.Location = New-Object System.Drawing.Point(15, 12)
$lblTitle.Size = New-Object System.Drawing.Size(500, 28)
$form.Controls.Add($lblTitle)

$lblSubtitle = New-Object System.Windows.Forms.Label
$lblSubtitle.Text = "Bypasses EnableLUA=0 GP block via temporary UAC re-enable plus DNS isolation"
$lblSubtitle.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
$lblSubtitle.ForeColor = 'DimGray'
$lblSubtitle.Location = New-Object System.Drawing.Point(15, 40)
$lblSubtitle.Size = New-Object System.Drawing.Size(600, 18)
$form.Controls.Add($lblSubtitle)

$gbConfig = New-Object System.Windows.Forms.GroupBox
$gbConfig.Text = "Configuration"
$gbConfig.Location = New-Object System.Drawing.Point(15, 65)
$gbConfig.Size = New-Object System.Drawing.Size(780, 165)
$form.Controls.Add($gbConfig)

$lblIso = New-Object System.Windows.Forms.Label
$lblIso.Text = "Windows 11 ISO:"
$lblIso.Location = New-Object System.Drawing.Point(12, 28)
$lblIso.Size = New-Object System.Drawing.Size(110, 22)
$gbConfig.Controls.Add($lblIso)

$txtIso = New-Object System.Windows.Forms.TextBox
$txtIso.Location = New-Object System.Drawing.Point(125, 25)
$txtIso.Size = New-Object System.Drawing.Size(540, 22)
$gbConfig.Controls.Add($txtIso)

$btnBrowseIso = New-Object System.Windows.Forms.Button
$btnBrowseIso.Text = "Browse..."
$btnBrowseIso.Location = New-Object System.Drawing.Point(675, 24)
$btnBrowseIso.Size = New-Object System.Drawing.Size(90, 25)
$btnBrowseIso.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "ISO files (*.iso)|*.iso|All files (*.*)|*.*"
    if ($ofd.ShowDialog() -eq 'OK') { $txtIso.Text = $ofd.FileName }
})
$gbConfig.Controls.Add($btnBrowseIso)

$lblApp = New-Object System.Windows.Forms.Label
$lblApp.Text = "App installer:"
$lblApp.Location = New-Object System.Drawing.Point(12, 62)
$lblApp.Size = New-Object System.Drawing.Size(110, 22)
$gbConfig.Controls.Add($lblApp)

$txtApp = New-Object System.Windows.Forms.TextBox
$txtApp.Location = New-Object System.Drawing.Point(125, 59)
$txtApp.Size = New-Object System.Drawing.Size(540, 22)
$gbConfig.Controls.Add($txtApp)

$btnBrowseApp = New-Object System.Windows.Forms.Button
$btnBrowseApp.Text = "Browse..."
$btnBrowseApp.Location = New-Object System.Drawing.Point(675, 58)
$btnBrowseApp.Size = New-Object System.Drawing.Size(90, 25)
$btnBrowseApp.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "Installers (*.msi;*.exe)|*.msi;*.exe|All files (*.*)|*.*"
    if ($ofd.ShowDialog() -eq 'OK') { $txtApp.Text = $ofd.FileName }
})
$gbConfig.Controls.Add($btnBrowseApp)

$lblAppArgs = New-Object System.Windows.Forms.Label
$lblAppArgs.Text = "Install args:"
$lblAppArgs.Location = New-Object System.Drawing.Point(12, 96)
$lblAppArgs.Size = New-Object System.Drawing.Size(110, 22)
$gbConfig.Controls.Add($lblAppArgs)

$txtAppArgs = New-Object System.Windows.Forms.TextBox
$txtAppArgs.Location = New-Object System.Drawing.Point(125, 93)
$txtAppArgs.Size = New-Object System.Drawing.Size(540, 22)
$txtAppArgs.Text = "/qn /norestart"
$gbConfig.Controls.Add($txtAppArgs)

$lblAppHint = New-Object System.Windows.Forms.Label
$lblAppHint.Text = "MSI: /qn /norestart    EXE: /S or /silent"
$lblAppHint.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
$lblAppHint.ForeColor = 'DimGray'
$lblAppHint.Location = New-Object System.Drawing.Point(125, 115)
$lblAppHint.Size = New-Object System.Drawing.Size(540, 14)
$gbConfig.Controls.Add($lblAppHint)

$lblDns = New-Object System.Windows.Forms.Label
$lblDns.Text = "Public DNS:"
$lblDns.Location = New-Object System.Drawing.Point(12, 134)
$lblDns.Size = New-Object System.Drawing.Size(110, 22)
$gbConfig.Controls.Add($lblDns)

$txtDns = New-Object System.Windows.Forms.TextBox
$txtDns.Location = New-Object System.Drawing.Point(125, 131)
$txtDns.Size = New-Object System.Drawing.Size(540, 22)
$txtDns.Text = "1.1.1.1, 8.8.8.8"
$gbConfig.Controls.Add($txtDns)

$gbSteps = New-Object System.Windows.Forms.GroupBox
$gbSteps.Text = "Steps"
$gbSteps.Location = New-Object System.Drawing.Point(15, 240)
$gbSteps.Size = New-Object System.Drawing.Size(290, 200)
$form.Controls.Add($gbSteps)

$stepNames = @(
    @{ Label='1. Pre-flight checks';      Var='stepPreflight' }
    @{ Label='2. Backup DNS config';      Var='stepBackupDns' }
    @{ Label='3. Enable UAC (EnableLUA)'; Var='stepEnableUac' }
    @{ Label='4. Switch DNS (isolate)';   Var='stepSwitchDns' }
    @{ Label='5. Stage Phase 2 script';   Var='stepStagePhase2' }
    @{ Label='6. Launch setup.exe';       Var='stepLaunchSetup' }
)
$stepLabels = @()
$y = 28
foreach ($s in $stepNames) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $s.Label
    $lbl.Location = New-Object System.Drawing.Point(12, $y)
    $lbl.Size = New-Object System.Drawing.Size(160, 20)
    $gbSteps.Controls.Add($lbl)

    $stat = New-Object System.Windows.Forms.Label
    $stat.Text = "[ ] Pending"
    $stat.ForeColor = 'Gray'
    $stat.Location = New-Object System.Drawing.Point(175, $y)
    $stat.Size = New-Object System.Drawing.Size(105, 20)
    $gbSteps.Controls.Add($stat)

    Set-Variable -Name $s.Var -Value $stat -Scope Script
    $stepLabels += $stat
    $y += 26
}

$gbActions = New-Object System.Windows.Forms.GroupBox
$gbActions.Text = "Actions"
$gbActions.Location = New-Object System.Drawing.Point(315, 240)
$gbActions.Size = New-Object System.Drawing.Size(480, 200)
$form.Controls.Add($gbActions)

$btnDryRun = New-Object System.Windows.Forms.Button
$btnDryRun.Text = "Dry Run`n(test without changes)"
$btnDryRun.Location = New-Object System.Drawing.Point(20, 30)
$btnDryRun.Size = New-Object System.Drawing.Size(140, 55)
$btnDryRun.BackColor = [System.Drawing.Color]::FromArgb(255, 235, 200)
$btnDryRun.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtIso.Text)) {
        [System.Windows.Forms.MessageBox]::Show("Select an ISO first.", "Missing input", 'OK', 'Warning') | Out-Null
        return
    }
    Invoke-Upgrade -DryRun $true
})
$gbActions.Controls.Add($btnDryRun)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = "Start Upgrade`n(full run)"
$btnStart.Location = New-Object System.Drawing.Point(170, 30)
$btnStart.Size = New-Object System.Drawing.Size(140, 55)
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(200, 235, 200)
$btnStart.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtIso.Text)) {
        [System.Windows.Forms.MessageBox]::Show("Select an ISO first.", "Missing input", 'OK', 'Warning') | Out-Null
        return
    }
    $nl = [Environment]::NewLine
    $msg = "This will:" + $nl + `
           "  - Re-enable UAC" + $nl + `
           "  - Repoint DNS away from your domain" + $nl + `
           "  - Mount the ISO and launch Windows 11 setup" + $nl + $nl + `
           "The machine WILL reboot multiple times. Continue?"
    $confirm = [System.Windows.Forms.MessageBox]::Show($msg, "Confirm upgrade", 'YesNo', 'Warning')
    if ($confirm -eq 'Yes') { Invoke-Upgrade -DryRun $false }
})
$gbActions.Controls.Add($btnStart)

$btnRestoreDns = New-Object System.Windows.Forms.Button
$btnRestoreDns.Text = "Restore DNS Only`n(emergency rollback)"
$btnRestoreDns.Location = New-Object System.Drawing.Point(320, 30)
$btnRestoreDns.Size = New-Object System.Drawing.Size(140, 55)
$btnRestoreDns.BackColor = [System.Drawing.Color]::FromArgb(235, 200, 200)
$btnRestoreDns.Add_Click({ Invoke-DnsRestore })
$gbActions.Controls.Add($btnRestoreDns)

$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text = "Open log folder"
$btnOpenLog.Location = New-Object System.Drawing.Point(20, 100)
$btnOpenLog.Size = New-Object System.Drawing.Size(140, 30)
$btnOpenLog.Add_Click({ Start-Process explorer.exe $Script:WorkDir })
$gbActions.Controls.Add($btnOpenLog)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = "Close"
$btnClose.Location = New-Object System.Drawing.Point(170, 100)
$btnClose.Size = New-Object System.Drawing.Size(140, 30)
$btnClose.Add_Click({
    if ($Script:Running) {
        $r = [System.Windows.Forms.MessageBox]::Show("A run is in progress. Close anyway?", "Confirm", 'YesNo', 'Warning')
        if ($r -ne 'Yes') { return }
    }
    $form.Close()
})
$gbActions.Controls.Add($btnClose)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = "Idle - ready."
$lblStatus.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$lblStatus.Location = New-Object System.Drawing.Point(20, 150)
$lblStatus.Size = New-Object System.Drawing.Size(440, 25)
$gbActions.Controls.Add($lblStatus)

$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = "Log:"
$lblLog.Location = New-Object System.Drawing.Point(15, 450)
$lblLog.Size = New-Object System.Drawing.Size(50, 20)
$form.Controls.Add($lblLog)

$txtLog = New-Object System.Windows.Forms.RichTextBox
$txtLog.Location = New-Object System.Drawing.Point(15, 470)
$txtLog.Size = New-Object System.Drawing.Size(780, 200)
$txtLog.ReadOnly = $true
$txtLog.BackColor = 'White'
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 9)
$form.Controls.Add($txtLog)

$txtLog.AppendText("Win11 Upgrade Tool ready. Log file: $Script:LogFile`r`n")
$txtLog.AppendText("Tip: do a Dry Run first to verify DNS adapters, disk space, and ISO before committing.`r`n`r`n")

[void]$form.ShowDialog()
