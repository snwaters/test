<#
.SYNOPSIS
    Automated Lenovo System Update runner with local logging and multi-pass reboot loop.

.DESCRIPTION
    Engine:        Lenovo System Update CLI (tvsu.exe /CM)
    Update Scope:  All updates (Critical, Recommended, and Optional)
    Log File:      C:\ProgramData\LenovoUpdate\Lenovo-SystemUpdate.log
    ScheduledTask: Lenovo-SystemUpdate-PostReboot (AtStartup)
    Max Passes:    5

    Checks for Lenovo updates, installs all applicable packages silently, logs results
    locally, registers a Scheduled Task to resume automatically after reboot, and removes
    the Scheduled Task once no more updates remain (or MaxRebootPasses is reached).

.NOTES
    Must be executed in an elevated PowerShell session (Administrator or NT AUTHORITY\SYSTEM).
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# ==============================================================================
# Configuration
# ==============================================================================
$WorkDir            = 'C:\ProgramData\LenovoUpdate'
$LogFile            = 'C:\ProgramData\LenovoUpdate\Lenovo-SystemUpdate.log'
$StateFile          = 'C:\ProgramData\LenovoUpdate\PassState.json'
$InstalledScript    = 'C:\ProgramData\LenovoUpdate\Invoke-LenovoSystemUpdate.ps1'
$TaskName           = 'Lenovo-SystemUpdate-PostReboot'
$MaxRebootPasses    = 5
$RebootDelaySeconds = 15
$UseTranscript      = $true
$TranscriptFile     = 'C:\ProgramData\LenovoUpdate\Transcript.log'

# ==============================================================================
# Directory & Logging Helpers
# ==============================================================================
if (-not (Test-Path -LiteralPath $WorkDir)) {
    New-Item -Path $WorkDir -ItemType Directory -Force | Out-Null
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'ACTION')]
        [string]$Level = 'INFO'
    )
    $Timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $Entry = "[$Timestamp] [$Level] $Message"
    Add-Content -LiteralPath $LogFile -Value $Entry -Encoding UTF8
    switch ($Level) {
        'ERROR' { Write-Error $Entry -ErrorAction Continue }
        'WARN'  { Write-Warning $Entry }
        default { Write-Output $Entry }
    }
}

if ($UseTranscript) {
    try {
        Start-Transcript -Path $TranscriptFile -Append -ErrorAction SilentlyContinue | Out-Null
    } catch { }
}

# ==============================================================================
# Pass State & Loop Protection
# ==============================================================================
function Get-PassState {
    if (Test-Path -LiteralPath $StateFile) {
        try {
            return (Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json)
        } catch {
            return [PSCustomObject]@{ PassCount = 0; LastRun = $null }
        }
    }
    return [PSCustomObject]@{ PassCount = 0; LastRun = $null }
}

function Save-PassState {
    param([int]$PassCount)
    $State = [PSCustomObject]@{
        PassCount = $PassCount
        LastRun   = (Get-Date -Format 'o')
    }
    $State | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

function Clear-PassState {
    if (Test-Path -LiteralPath $StateFile) {
        Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
    }
}

# ==============================================================================
# Scheduled Task Management (Post-Reboot Resume)
# ==============================================================================
function Ensure-ScriptPersisted {
    $CurrentPath = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($CurrentPath)) {
        $CurrentPath = $MyInvocation.ScriptName
    }
    if ($CurrentPath -and ($CurrentPath -ne $InstalledScript)) {
        Copy-Item -LiteralPath $CurrentPath -Destination $InstalledScript -Force
        Write-Log "Copied runner script to persistent path: $InstalledScript"
    } elseif (-not (Test-Path -LiteralPath $InstalledScript)) {
        throw "Script path could not be resolved and '$InstalledScript' does not exist."
    }
}

function Register-PostRebootTask {
    Ensure-ScriptPersisted
    $Action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstalledScript`""
    $Trigger = New-ScheduledTaskTrigger -AtStartup
    $Principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $Settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2)

    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $Action `
        -Trigger $Trigger `
        -Principal $Principal `
        -Settings $Settings `
        -Description 'Automatically resumes Lenovo System Update checks after reboot until no updates remain.' `
        -Force | Out-Null

    Write-Log "Registered scheduled task '$TaskName' (AtStartup, SYSTEM, Highest privileges)." 'ACTION'
}

function Unregister-PostRebootTask {
    $Existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($Existing) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Log "Removed scheduled task '$TaskName'." 'ACTION'
    }
    Clear-PassState
}

# ==============================================================================
# Windows Pending Reboot Detection
# ==============================================================================
function Test-WindowsPendingReboot {
    $Paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SOFTWARE\LSUClient\BIOSUpdate'
    )
    foreach ($Path in $Paths) {
        if (Test-Path -LiteralPath $Path) {
            if ($Path -like '*BIOSUpdate') {
                $BiosAction = (Get-ItemProperty -LiteralPath $Path -ErrorAction SilentlyContinue).ActionNeeded
                if ($BiosAction) { return $true }
            } else {
                return $true
            }
        }
    }
    $SessionMgr = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
    if ($SessionMgr -and $SessionMgr.PendingFileRenameOperations) {
        return $true
    }
    return $false
}

function Invoke-SafeReboot {
    param([switch]$ShutdownRequired)
    if ($ShutdownRequired) {
        Write-Log "Firmware update requires full power-off. Initiating shutdown in $RebootDelaySeconds seconds..." 'ACTION'
        Start-Sleep -Seconds $RebootDelaySeconds
        Stop-Computer -Force
    } else {
        Write-Log "Reboot required. Initiating restart in $RebootDelaySeconds seconds..." 'ACTION'
        Start-Sleep -Seconds $RebootDelaySeconds
        Restart-Computer -Force
    }
}

# ==============================================================================
# Lenovo System Update (tvsu.exe /CM) Execution
# ==============================================================================
$TvsuCandidates = @(
    "${env:ProgramFiles(x86)}\Lenovo\System Update\tvsu.exe",
    "$env:ProgramFiles\Lenovo\System Update\tvsu.exe"
)
$TvsuExe = $TvsuCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

$PolicyRegPaths = @(
    'HKLM:\SOFTWARE\Policies\Lenovo\System Update\UserSettings\General',
    'HKLM:\SOFTWARE\WOW6432Node\Policies\Lenovo\System Update\UserSettings\General'
)
$AdminCmdLine = '/CM -search A -action INSTALL -includerebootpackages 1,3,4,5 -noicon -nolicense -noreboot -exporttowmi'

function Set-TvsuAdminCommandLine {
    param([string]$Value)
    foreach ($RegPath in $PolicyRegPaths) {
        if (-not (Test-Path -LiteralPath $RegPath)) {
            New-Item -Path $RegPath -Force | Out-Null
        }
        Set-ItemProperty -LiteralPath $RegPath -Name 'AdminCommandLine' -Value $Value -Type String
    }
    Write-Log "Configured AdminCommandLine: $Value"
}

function Clear-TvsuAdminCommandLine {
    foreach ($RegPath in $PolicyRegPaths) {
        if (Test-Path -LiteralPath $RegPath) {
            Remove-ItemProperty -LiteralPath $RegPath -Name 'AdminCommandLine' -ErrorAction SilentlyContinue
        }
    }
    Write-Log 'Cleared temporary AdminCommandLine registry policy.'
}

function Get-LenovoWmiUpdates {
    try {
        return @(Get-CimInstance -Namespace 'root\Lenovo' -ClassName 'Lenovo_Updates' -ErrorAction Stop)
    } catch {
        Write-Log "Could not query root\Lenovo\Lenovo_Updates WMI class: $($_.Exception.Message)" 'WARN'
        return @()
    }
}

# ==============================================================================
# Main Execution Pass
# ==============================================================================
$State = Get-PassState
$CurrentPass = [int]$State.PassCount + 1

Write-Log "=================================================================="
Write-Log "Starting Lenovo System Update Pass #$CurrentPass (Max: $MaxRebootPasses)"
Write-Log "Computer: $env:COMPUTERNAME | User: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

if (-not $TvsuExe) {
    Write-Log 'Lenovo System Update (tvsu.exe) was not found on this machine. Aborting.' 'ERROR'
    Unregister-PostRebootTask
    exit 1
}

if ($CurrentPass -gt $MaxRebootPasses) {
    Write-Log "Reached maximum consecutive pass limit ($MaxRebootPasses). Stopping loop to prevent infinite reboots." 'WARN'
    Clear-TvsuAdminCommandLine
    Unregister-PostRebootTask
    exit 0
}

try {
    # Ensure scheduled task is registered BEFORE invoking updates/reboot
    Register-PostRebootTask
    Save-PassState -PassCount $CurrentPass

    # Configure CLI policy and run update/verification loop
    Set-TvsuAdminCommandLine -Value $AdminCmdLine

    while ($true) {
        Write-Log "Executing: `"$TvsuExe`" /CM"
        $Proc = Start-Process -FilePath $TvsuExe -ArgumentList '/CM' -Wait -PassThru
        Write-Log "tvsu.exe exited with code $($Proc.ExitCode)."

        # Wait for background Lenovo kernel process if still active
        $MaxWaitSec = 1800
        $Elapsed = 0
        while ((Get-Process -Name 'Tvsukernel', 'tvsu' -ErrorAction SilentlyContinue) -and ($Elapsed -lt $MaxWaitSec)) {
            Start-Sleep -Seconds 5
            $Elapsed += 5
        }

        # Inspect exported WMI results
        $WmiUpdates = Get-LenovoWmiUpdates
        $InstalledThisPass = @()
        $FailedThisPass = @()

        foreach ($Pkg in $WmiUpdates) {
            $Title = $Pkg.Title
            $Id = $Pkg.PackageID
            $Status = [string]$Pkg.Status
            $Severity = $Pkg.Severity
            Write-Log "Package [$Id] ($Severity) '$Title' -> Status: $Status"

            if ($Status -match '^(InstallSuccess|RebootRequired|PendingReboot)' -or $Status -eq 'Installed') {
                $InstalledThisPass += $Pkg
            } elseif ($Status -match 'Fail|Error') {
                $FailedThisPass += $Pkg
            }
        }

        $PendingUpdates = @($WmiUpdates | Where-Object { $_.Status -eq 'Applicable' })

        if ($WmiUpdates.Count -eq 0 -or ($InstalledThisPass.Count -eq 0 -and $PendingUpdates.Count -eq 0)) {
            Write-Log 'Lenovo System Update reported 0 new updates installed and 0 applicable updates remaining.'
        } else {
            Write-Log "Pass #$CurrentPass summary: $($InstalledThisPass.Count) installed, $($PendingUpdates.Count) still applicable, $($FailedThisPass.Count) failed, $($WmiUpdates.Count) total evaluated."
        }

        $RebootNeededByPkg = ($WmiUpdates | Where-Object { $_.Status -match 'Reboot|Pending' }).Count -gt 0
        $RebootNeededByOS  = Test-WindowsPendingReboot

        if ($RebootNeededByPkg -or $RebootNeededByOS) {
            Write-Log 'System reboot is required to finalize installed updates and trigger next verification pass.' 'ACTION'
            Invoke-SafeReboot
            break
        } elseif ($InstalledThisPass.Count -gt 0) {
            Write-Log 'Updates installed without requiring a reboot. Re-checking immediately for dependent updates...' 'INFO'
            continue
        } else {
            Write-Log 'No updates available and no pending reboot detected. System is up to date.' 'INFO'
            Clear-TvsuAdminCommandLine
            Unregister-PostRebootTask
            break
        }
    }
} catch {
    Write-Log "Unhandled error during update pass: $($_.Exception.Message)" 'ERROR'
    exit 1
} finally {
    if ($UseTranscript) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}
