<#
.SYNOPSIS
    Resets the local WMI repository to resolve SCCM (ConfigMgr) client issues.

.DESCRIPTION
    This script performs a controlled rebuild of the WMI repository. It will:
      1. Verify it is running elevated (Administrator).
      2. Test the current WMI repository for consistency.
      3. Stop dependent services (CCMExec, Winmgmt, and their dependents).
      4. Attempt a "salvage" (non-destructive) repair first.
      5. If salvage fails, reset the repository (destructive rebuild).
      6. Re-register WMI providers and MOF files (including SCCM client MOFs).
      7. Restart services.
      8. Optionally repair / reinstall the SCCM client.

    A transcript log is written to C:\Windows\Temp\Reset-WMIRepository_<timestamp>.log

.PARAMETER ForceReset
    Skip the salvage attempt and go straight to a full repository reset.
    WARNING: Resetting deletes the WMI repository and rebuilds it from scratch.
    Third-party WMI providers may need to be re-registered.

.PARAMETER RepairCCMClient
    After WMI is rebuilt, run ccmrepair.exe / ccmsetup to repair the SCCM client.

.PARAMETER CCMSetupPath
    Path to ccmsetup.exe. Defaults to C:\Windows\ccmsetup\ccmsetup.exe.

.EXAMPLE
    .\Reset-WMIRepository.ps1
    Tests WMI, attempts salvage repair, restarts services.

.EXAMPLE
    .\Reset-WMIRepository.ps1 -ForceReset -RepairCCMClient
    Performs a destructive WMI rebuild and then repairs the SCCM client.

.NOTES
    Run from an elevated PowerShell prompt. Reboot is recommended after completion.
    Tested on Windows 10 / 11 and Windows Server 2016+.
#>

[CmdletBinding()]
param(
    [switch]$ForceReset,
    [switch]$RepairCCMClient,
    [string]$CCMSetupPath = "$env:WinDir\ccmsetup\ccmsetup.exe"
)

#region --- Setup & helpers -------------------------------------------------
$ErrorActionPreference = 'Stop'
# -- Check script execution elevation --
Write-Host "=== Checking if script executed as administrator ==="
function Test-Admin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object System.Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-Admin)) {
    Write-Warning "  ⚠ This script must be run as Administrator. Aborting."
	Write-Host ""
    pause
	exit
} else {
    Write-Host "  Script elevated"
}

# -- Logging Setup --
$LogFile = "$env:SystemRoot\Temp\Reset-WMIRepository_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
if (!(Test-Path "$env:SystemRoot\Temp")) {
    New-Item -Path "$env:SystemRoot\Temp" -ItemType Directory -Force | Out-Null
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','WARN','ERROR','OK')]$Level = 'INFO'
    )
    $line = "{0}  [{1}]  {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'INFO'  { Write-Host $line -ForegroundColor Cyan }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'OK'    { Write-Host $line -ForegroundColor Green }
    }
}

function Stop-ServiceSafe {
    param([string]$Name)
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) { Write-Log "Service '$Name' not present, skipping." 'INFO'; return }
    if ($svc.Status -ne 'Stopped') {
        Write-Log "Stopping service '$Name' (and dependents)..." 'INFO'
        try {
            Stop-Service -Name $Name -Force -ErrorAction Stop
            Write-Log "Service '$Name' stopped." 'OK'
        } catch {
            # Fall back to taskkill for stubborn processes
            Write-Log "Stop-Service failed for '$Name': $($_.Exception.Message). Trying taskkill..." 'WARN'
            $proc = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessId -gt 0) {
                Start-Process -FilePath 'taskkill.exe' -ArgumentList "/F /PID $($proc.ProcessId)" -Wait -NoNewWindow
            }
        }
    } else {
        Write-Log "Service '$Name' already stopped." 'INFO'
    }
}

function Start-ServiceSafe {
    param([string]$Name)
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) { return }
    try {
        Set-Service -Name $Name -StartupType Automatic -ErrorAction SilentlyContinue
        Start-Service -Name $Name -ErrorAction Stop
        Write-Log "Service '$Name' started." 'OK'
    } catch {
        Write-Log "Failed to start '$Name': $($_.Exception.Message)" 'ERROR'
    }
}

#endregion

#region --- Preflight -------------------------------------------------------

Start-Transcript -Path $logFile -Append | Out-Null
Write-Log "===== Reset-WMIRepository started =====" 'INFO'
Write-Log "Log file: $logFile" 'INFO'
Write-Log "Computer: $env:COMPUTERNAME   User: $env:USERNAME" 'INFO'
Write-Log "Parameters: ForceReset=$ForceReset  RepairCCMClient=$RepairCCMClient" 'INFO'

#endregion

#region --- Step 1: Test current WMI consistency ----------------------------

Write-Log "Step 1: Checking current WMI repository consistency..." 'INFO'
$verifyOutput = & winmgmt /verifyrepository 2>&1
Write-Log "winmgmt /verifyrepository -> $verifyOutput" 'INFO'

$repoConsistent = $verifyOutput -match 'consistent'
if ($repoConsistent -and -not $ForceReset) {
    Write-Log "Repository reports consistent. Continuing with service-restart only path." 'OK'
    Write-Log "If SCCM issues persist, re-run with -ForceReset." 'INFO'
}

#endregion

#region --- Step 2: Stop dependent services --------------------------------

Write-Log "Step 2: Stopping dependent services..." 'INFO'
$servicesToStop = @('ccmexec','smstsmgr','CmRcService','wuauserv','BITS','Winmgmt')
foreach ($s in $servicesToStop) { Stop-ServiceSafe -Name $s }

#endregion

#region --- Step 3: Salvage (non-destructive) ------------------------------

$needHardReset = $ForceReset
if (-not $ForceReset) {
    Write-Log "Step 3: Attempting non-destructive salvage of WMI repository..." 'INFO'
    # winmgmt /salvagerepository requires Winmgmt running
    Start-ServiceSafe -Name 'Winmgmt'
    Start-Sleep -Seconds 3
    $salvage = & winmgmt /salvagerepository 2>&1
    Write-Log "winmgmt /salvagerepository -> $salvage" 'INFO'

    $verifyAfter = & winmgmt /verifyrepository 2>&1
    Write-Log "Post-salvage verify -> $verifyAfter" 'INFO'
    if ($verifyAfter -notmatch 'consistent') {
        Write-Log "Salvage did not produce a consistent repository. Escalating to full reset." 'WARN'
        $needHardReset = $true
    } else {
        Write-Log "Salvage successful. Repository is consistent." 'OK'
    }
}

#endregion

#region --- Step 4: Hard reset (destructive) -------------------------------

if ($needHardReset) {
    Write-Log "Step 4: Performing destructive reset of WMI repository..." 'WARN'

    Stop-ServiceSafe -Name 'Winmgmt'
    # Disable Winmgmt so it does not auto-restart during the rename
    Set-Service -Name Winmgmt -StartupType Disabled

    $repoPath   = Join-Path $env:WinDir 'System32\wbem\Repository'
    $backupPath = Join-Path $env:WinDir "System32\wbem\Repository.bak_$timestamp"

    if (Test-Path $repoPath) {
        try {
            Rename-Item -Path $repoPath -NewName (Split-Path $backupPath -Leaf) -Force -ErrorAction Stop
            Write-Log "Renamed existing repository to: $backupPath" 'OK'
        } catch {
            Write-Log "Could not rename repository: $($_.Exception.Message)" 'ERROR'
            Write-Log "A reboot is required to release the locked files. Please reboot and re-run." 'ERROR'
            Set-Service -Name Winmgmt -StartupType Automatic
            Stop-Transcript | Out-Null
            exit 2
        }
    }

    # Re-enable and start Winmgmt so it rebuilds the repository
    Set-Service -Name Winmgmt -StartupType Automatic
    Start-ServiceSafe -Name 'Winmgmt'
    Start-Sleep -Seconds 5

    # ---- Re-register WMI providers / MOFs -------------------------------
    Write-Log "Re-registering WMI provider DLLs..." 'INFO'
    Push-Location "$env:WinDir\System32\wbem"
    try {
        Get-ChildItem -Filter '*.dll' | ForEach-Object {
            & regsvr32.exe /s $_.FullName
        }

        Write-Log "Recompiling .mof and .mfl files (this may take several minutes)..." 'INFO'
        Get-ChildItem -Include '*.mof','*.mfl' -Recurse | ForEach-Object {
            & mofcomp.exe $_.FullName | Out-Null
        }
    } finally {
        Pop-Location
    }

    # ---- Re-register SCCM client MOFs if present ------------------------
    $ccmPath = Join-Path $env:WinDir 'CCM'
    if (Test-Path $ccmPath) {
        Write-Log "SCCM client folder detected. Recompiling client MOFs..." 'INFO'
        Push-Location $ccmPath
        try {
            Get-ChildItem -Include '*.mof','*.mfl' -Recurse | ForEach-Object {
                & mofcomp.exe $_.FullName | Out-Null
            }
        } finally {
            Pop-Location
        }
    }

    # ---- Re-register ExtendedStatus.mof MOF if present ------------------------
    $MPFPath = "$env:ProgramFiles\Microsoft Policy Platform"
    if (Test-Path $MPFPath) {
        Write-Log "Microsoft Policy Platform folder detected. Recompiling ExtendedStatus.mof MOF..." 'INFO'
        Push-Location $MPFPath
        try {
            Get-ChildItem -Include 'ExtendedStatus.mof' -Recurse | ForEach-Object {
                & mofcomp.exe $_.FullName | Out-Null
            }
        } finally {
            Pop-Location
        }
    }
	
    $verifyFinal = & winmgmt /verifyrepository 2>&1
    Write-Log "Post-reset verify -> $verifyFinal" 'INFO'
    if ($verifyFinal -notmatch 'consistent') {
        Write-Log "Repository still reports inconsistent. A reboot and SCCM client reinstall is recommended." 'WARN'
    } else {
        Write-Log "Repository rebuilt and consistent." 'OK'
    }
}

#endregion

#region --- Step 5: Restart services ----------------------------------------

Write-Log "Step 5: Restarting services..." 'INFO'
$servicesToStart = @('Winmgmt','BITS','wuauserv','ccmexec')
foreach ($s in $servicesToStart) { Start-ServiceSafe -Name $s }

#endregion

#region --- Step 6: Optional SCCM client repair -----------------------------

if ($RepairCCMClient) {
    Write-Log "Step 6: Repairing SCCM client..." 'INFO'

    $ccmRepair = Join-Path $env:WinDir 'CCM\ccmrepair.exe'
    if (Test-Path $ccmRepair) {
        Write-Log "Launching ccmrepair.exe..." 'INFO'
        Start-Process -FilePath $ccmRepair -Wait -NoNewWindow
        Write-Log "ccmrepair.exe finished." 'OK'
    } elseif (Test-Path $CCMSetupPath) {
        Write-Log "ccmrepair.exe not found, running ccmsetup.exe /remediate:client..." 'INFO'
        Start-Process -FilePath $CCMSetupPath -ArgumentList '/remediate:client' -Wait -NoNewWindow
        Write-Log "ccmsetup.exe finished." 'OK'
    } else {
        Write-Log "No SCCM client installer found at '$CCMSetupPath'. Skipping repair." 'WARN'
    }
}

#endregion

#region --- Step 7: Quick smoke test ---------------------------------------

Write-Log "Step 7: Smoke-testing WMI..." 'INFO'
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    Write-Log "WMI responds. OS: $($os.Caption) build $($os.BuildNumber)" 'OK'
} catch {
    Write-Log "WMI smoke test FAILED: $($_.Exception.Message)" 'ERROR'
}

# Check SCCM client namespace
try {
    $ccmClient = Get-CimInstance -Namespace 'root\ccm' -ClassName SMS_Client -ErrorAction Stop
    Write-Log "SCCM client namespace OK. Client version: $($ccmClient.ClientVersion)" 'OK'
} catch {
    Write-Log "SCCM client namespace not accessible: $($_.Exception.Message)" 'WARN'
    Write-Log "Consider running with -RepairCCMClient or reinstalling the client." 'WARN'
}

#endregion

Write-Log "===== Reset-WMIRepository finished =====" 'INFO'
Write-Log "A reboot is strongly recommended." 'INFO'
Stop-Transcript | Out-Null
