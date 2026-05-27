# Windows 11 Upgrade Tool

A PowerShell toolkit for managing Windows 11 in-place upgrades across enterprise workstations.

## What It Does

Handles the full Windows 11 upgrade lifecycle — from pre-upgrade checks and driver prep through the actual upgrade to post-upgrade cleanup. Available as both a GUI tool and individual scripts for different workflow preferences.

## Versions

### GUI Version (Recommended)

`Win11UpgradeGUI.ps1` — A single-window GUI that walks through the entire upgrade process with status feedback.

### Script Version

Individual scripts for teams that prefer CLI or want to integrate into existing automation:

| File | Description |
|------|-------------|
| `Start-Win11Upgrade.ps1` | Pre-upgrade tasks — compatibility checks, driver staging, backup triggers |
| `Finish-Win11Upgrade.ps1` | Post-upgrade tasks — cleanup, verification, driver installation |

## Usage

### GUI

```powershell
# Run the GUI tool
powershell.exe -ExecutionPolicy Bypass -File "Win11UpgradeGUI.ps1"

# Or use the batch launcher
Win11UpgradeGUI.bat
```

### Scripts

```powershell
# Step 1: Pre-upgrade
powershell.exe -ExecutionPolicy Bypass -File "Start-Win11Upgrade.ps1"

# Step 2: Run Windows 11 upgrade (via your imaging tool)

# Step 3: Post-upgrade cleanup
powershell.exe -ExecutionPolicy Bypass -File "Finish-Win11Upgrade.ps1"
```

## Requirements

- Windows 10 (source) → Windows 11 (target)
- PowerShell 5.1+
- Administrator privileges
- Network access to internal resources

## Built With

- PowerShell
- Windows Forms (.NET)
