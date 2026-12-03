<#
.SYNOPSIS
    OSDCloud SetupComplete Post-Deployment Script (Fault-Tolerant)
.DESCRIPTION
    Converts SetupComplete.bat into native PowerShell with "Continue on Error" resilience.
    If any single download, MSI, or agent installer fails, it logs a clear warning
    and immediately continues execution so the remaining tasks and final reboot still run.
.PARAMETER JoinDomain
    Optional switch to force domain join without interactive prompt (useful for unattended OSD).
.PARAMETER SkipDomainJoin
    Optional switch to join JumpCloud-only without domain join.
.PARAMETER SkipReboot
    Do not restart the computer upon script completion (useful for testing).
#>
[CmdletBinding()]
param(
    [switch]$JoinDomain,
    [switch]$SkipDomainJoin,
    [switch]$SkipReboot
)

# -------------------------------------------------------------------------
# Environment & Continue-On-Error Configuration
# -------------------------------------------------------------------------
# Continue on non-terminating errors (mirrors batch behavior)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue' # 10x faster downloads by disabling GUI progress bar

# Force modern TLS protocols (essential on fresh Windows 10/11 & WinPE images)
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
} catch {
    Write-Warning "Unable to set TLS 1.3, defaulting to available security protocols."
}

# Standard Target Directories
$ScriptDir = 'C:\osdcloud\Scripts\SetupComplete'
$TempDir   = 'C:\Windows\Temp'

# Ensure base working directories exist
if (-not (Test-Path -LiteralPath $ScriptDir)) {
    New-Item -Path $ScriptDir -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
}

function Write-Step {
    param([string]$Message)
    $timestamp = Get-Date -Format 'HH:mm:ss'
    Write-Host "[$timestamp] $Message" -ForegroundColor Cyan
}

# Resilient Step Execution Wrapper: Catches any terminating error and continues
function Invoke-SafeStep {
    param(
        [Parameter(Mandatory = $true)][string]$StepName,
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock
    )
    $timestamp = Get-Date -Format 'HH:mm:ss'
    Write-Host "[$timestamp] >>> Starting: $StepName" -ForegroundColor Cyan
    try {
        & $ScriptBlock
        Write-Host "[$timestamp] [OK] Completed: $StepName" -ForegroundColor Green
    } catch {
        Write-Warning "[$timestamp] [WARNING] Non-fatal error during [$StepName]: $_"
        Write-Host "[$timestamp] Continuing to next deployment task..." -ForegroundColor Yellow
    }
}

function Invoke-ScriptDownload {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$OutFile
    )
    $parent = Split-Path -Path $OutFile -Parent
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -Path $parent -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
    }
    Write-Step "Downloading: $(Split-Path $OutFile -Leaf)..."
    Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing -ErrorAction Stop
}

# -------------------------------------------------------------------------
# 1. Disable Sleep / Power Settings (Continues on Error)
# -------------------------------------------------------------------------
Invoke-SafeStep -StepName 'Disable Sleep Settings' -ScriptBlock {
    $disableSleepScript = Join-Path $ScriptDir 'disable_sleep.ps1'
    Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/disable_sleep.ps1' -OutFile $disableSleepScript
    & $disableSleepScript
}

# -------------------------------------------------------------------------
# 2. DNSFilter Agent Installation (Continues on Error)
# -------------------------------------------------------------------------
Invoke-SafeStep -StepName 'DNSFilter Agent MSI Installation' -ScriptBlock {
    $dnsMsiPath = Join-Path $TempDir 'DNSFilter_Agent_Setup.msi'
    Invoke-ScriptDownload -Uri 'https://download.dnsfilter.com/User_Agent/Windows/DNSFilter_Agent_Setup.msi' -OutFile $dnsMsiPath

    $dnsArgs = @(
        '/i',
        "`"$dnsMsiPath`"",
        '/qn',
        'NKEY="423ffc54341e60e1f87fa94d"'
    )
    $dnsProcess = Start-Process -FilePath 'msiexec.exe' -ArgumentList $dnsArgs -Wait -PassThru
    if ($dnsProcess.ExitCode -notin @(0, 3010)) {
        Write-Warning "DNSFilter MSI exited with code $($dnsProcess.ExitCode) (Non-fatal, continuing)"
    }
}

# -------------------------------------------------------------------------
# 3. Windows Update (Continues on Error)
# -------------------------------------------------------------------------
Invoke-SafeStep -StepName 'Windows Update Script' -ScriptBlock {
    $winUpdateScript = Join-Path $ScriptDir 'Windows_update.ps1'
    if (Test-Path -LiteralPath $winUpdateScript) {
        & $winUpdateScript
    } else {
        Write-Warning "Windows update script not found at $winUpdateScript, skipping."
    }
}

# -------------------------------------------------------------------------
# 4. JumpCloud Agent Installation (Continues on Error)
# -------------------------------------------------------------------------
Invoke-SafeStep -StepName 'JumpCloud Windows Agent Enrollment' -ScriptBlock {
    $jcScriptPath = Join-Path $env:TEMP 'InstallWindowsAgent.ps1'
    Invoke-RestMethod -Uri 'https://raw.githubusercontent.com/TheJumpCloud/support/master/scripts/windows/InstallWindowsAgent.ps1' -OutFile $jcScriptPath

    $jcConnectKey = 'jcc_eyJwdWJsaWNLaWNrc3RhcnRVcmwiOiJodHRwczovL2tpY2tzdGFydC5qdW1wY2xvdWQuY29tIiwicHJpdmF0ZUtpY2tzdGFydFVybCI6Imh0dHBzOi8vcHJpdmF0ZS1raWNrc3RhcnQuanVtcGNsb3VkLmNvbSIsImNvbm5lY3RLZXkiOiIzYzZmZTU3MDA3ZWVmNzNmOTg2NmM4MTcxNTU0Y2E2MWRkYzViNmM0In0g'
    & $jcScriptPath -JumpCloudConnectKey $jcConnectKey

    Write-Step 'Waiting 190 seconds for JumpCloud agent daemon to initialize...'
    Start-Sleep -Seconds 190
}

# -------------------------------------------------------------------------
# 5. SentinelOne EDR Installation (Continues on Error)
# -------------------------------------------------------------------------
Invoke-SafeStep -StepName 'SentinelOne EDR Deployment' -ScriptBlock {
    $s1Script = Join-Path $ScriptDir 'Download_S1.ps1'
    Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/Download_S1.ps1' -OutFile $s1Script
    & $s1Script

    $s1Installer = Join-Path $TempDir 'SentinelOneInstaller.exe'
    if (Test-Path -LiteralPath $s1Installer) {
        $s1Token = 'eyJ1cmwiOiAiaHR0cHM6Ly91c2VhMS0wMTguc2VudGluZWxvbmUubmV0IiwgInNpdGVfa2V5IjogIjY3ODVmZjg0MGEwZDMzODYifQ=='
        Start-Process -FilePath $s1Installer -ArgumentList @('-q', '-t', $s1Token) -Wait
    } else {
        Write-Warning "SentinelOne installer not found at $s1Installer"
    }
}

# -------------------------------------------------------------------------
# 6. Secondary Deployment Scripts & RunOnce Registration (Continues on Error)
# -------------------------------------------------------------------------
Invoke-SafeStep -StepName 'Secondary Scripts & RunOnce Registration' -ScriptBlock {
    Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/Join-TurnerDomain_second_try.ps1' -OutFile (Join-Path $ScriptDir 'Join-TurnerDomain_second_try.ps1')
    Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/Join-TurnerDomain_second_try.bat' -OutFile (Join-Path $ScriptDir 'Join-TurnerDomain_second_try.bat')

    $scriptPart5 = Join-Path $ScriptDir 'ScriptPart5.ps1'
    Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/ScriptPart5.ps1' -OutFile $scriptPart5

    # RunOnce must call powershell.exe with -ExecutionPolicy Bypass to execute .ps1 scripts
    $runOnceCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$scriptPart5`""
    $runOncePath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
    Set-ItemProperty -Path $runOncePath -Name 'MyScriptPart5' -Value $runOnceCmd -Type String -Force -ErrorAction SilentlyContinue
    Write-Step "RunOnce post-reboot entry created: MyScriptPart5 (PowerShell .ps1)"
}

# -------------------------------------------------------------------------
# 7. Domain Join Decision (Interactive or Unattended)
# -------------------------------------------------------------------------
$doJoinDomain = $false

if ($JoinDomain) {
    $doJoinDomain = $true
} elseif ($SkipDomainJoin) {
    $doJoinDomain = $false
} else {
    Write-Host ''
    Write-Host '===================================================' -ForegroundColor Yellow
    Write-Host ' TURNER INDUSTRIES DOMAIN JOIN CONFIGURATION' -ForegroundColor Yellow
    Write-Host '===================================================' -ForegroundColor Yellow
    try {
        $response = Read-Host -Prompt 'Do you want to join to the domain? (Y/N)'
        if ($response -match '^[Yy]') {
            $doJoinDomain = $true
        }
    } catch {
        Write-Warning "Could not read user response (unattended console). Defaulting to JumpCloud-only."
    }
}

# -------------------------------------------------------------------------
# 8. Execution Path: YES (Full Domain) vs NO (JC Only) (Continues on Error)
# -------------------------------------------------------------------------
if ($doJoinDomain) {
    Write-Host 'Selection: Joining Turner Domain (Full JumpCloud Managed)...' -ForegroundColor Green
    
    Invoke-SafeStep -StepName 'Add Computer to Full JC Managed' -ScriptBlock {
        $fullJcScript = Join-Path $ScriptDir 'add_computer_to_full_JC_managed.ps1'
        Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/add_computer_to_full_JC_managed.ps1' -OutFile $fullJcScript
        & $fullJcScript
    }

    Invoke-SafeStep -StepName 'Join Domain with LAPS' -ScriptBlock {
        $domainScript = Join-Path $ScriptDir 'Jointodomainwithladps.ps1'
        Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/Jointodomainwithladps.ps1' -OutFile $domainScript
        & $domainScript
    }

    Write-Step 'Waiting 45 seconds for domain synchronization...'
    Start-Sleep -Seconds 45

    Invoke-SafeStep -StepName 'Provision Default User VPN Phonebook (.pbk)' -ScriptBlock {
        $pbkDir = 'C:\Users\Default\AppData\Roaming\Microsoft\Network\Connections\Pbk'
        if (-not (Test-Path -LiteralPath $pbkDir)) {
            New-Item -Path $pbkDir -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
        }
        Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/rasphone.pbk' -OutFile (Join-Path $pbkDir 'rasphone.pbk')
    }

    # Cleanup sensitive temporary domain scripts
    Write-Step 'Cleaning up temporary provisioning scripts...'
    Remove-Item -Path (Join-Path $ScriptDir 'add_computer_to_full_JC_managed.ps1') -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path $ScriptDir 'Jointodomainwithladps.ps1') -Force -ErrorAction SilentlyContinue

} else {
    Write-Host 'Selection: JumpCloud Only Managed (No Domain Join)...' -ForegroundColor Yellow
    
    Invoke-SafeStep -StepName 'Add to JC Only Managed' -ScriptBlock {
        $jcOnlyScript = Join-Path $ScriptDir 'add_to_jc_only_managed.ps1'
        Invoke-ScriptDownload -Uri 'https://raw.githubusercontent.com/snwaters/test/refs/heads/main/add_to_jc_only_managed.ps1' -OutFile $jcOnlyScript
        & $jcOnlyScript
    }
}

# -------------------------------------------------------------------------
# 9. Reboot (Guaranteed to execute even if prior steps logged warnings)
# -------------------------------------------------------------------------
if ($SkipReboot) {
    Write-Step 'SkipReboot flag detected. SetupComplete finished without reboot.'
} else {
    Write-Host 'SetupComplete sequence complete. System is rebooting now...' -ForegroundColor Green
    Restart-Computer -Force -ErrorAction SilentlyContinue
}

# SIG # Begin signature block
# MIIQEQYJKoZIhvcNAQcCoIIQAjCCD/4CAQExCzAJBgUrDgMCGgUAMGkGCisGAQQB
# gjcCAQSgWzBZMDQGCisGAQQBgjcCAR4wJgIDAQAABBAfzDtgWUsITrck0sYpfvNR
# AgEAAgEAAgEAAgEAAgEAMCEwCQYFKw4DAhoFAAQUvTXs/W6BbD4znPJiNk96ZAul
# YZGggg1nMIIGjTCCBHWgAwIBAgITQAAAAAMQxDHIQxT7dAAAAAAAAzANBgkqhkiG
# 9w0BAQsFADAhMR8wHQYDVQQDExZUdXJuZXJJbmR1c3RyaWVzUm9vdENBMB4XDTI1
# MDMwNjIzNDAxMVoXDTM1MDMwNjIzNTAxMVowXDETMBEGCgmSJomT8ixkARkWA2Nv
# bTEhMB8GCgmSJomT8ixkARkWEXR1cm5lci1pbmR1c3RyaWVzMSIwIAYDVQQDExlU
# dXJuZXJJbmR1c3RyaWVzSXNzdWluZ0NBMIICIjANBgkqhkiG9w0BAQEFAAOCAg8A
# MIICCgKCAgEA07GaQ2rBB/SYziXBrNHRFXLtbJYXQq1o+RTqVTeKbaPOtqULgHEj
# D7gVe4FTz9KnIL6xk9XgOdOFeCWBrxZ5Q72ZCii7uJDujQn0weGjJJO1keHZB4H+
# l+awEC2AyclM1OBJyksJdko4A0xbZAwOuuSRqHOkoqiqS+oCWhUF12y5TlvOO8c9
# Aa+JTCegqhyu2J+ZVPnY/1Gp+mhN8cvElWROGpQP3/pRdX32ZWwJYk3W3YvHc4tf
# 8jrOlIZpU35ZdLqHxXehmOI4H/ha+kYhZyGyDAroHC3ZwnfzoNR/wzdQMnb+mStW
# KnuVtEMGxqfCTjdNvSjHsn9HhzDEwTVyp4bNjN03gFa7a4yx6QbGcCVZ9p3TZmY8
# JPFFU8ktYiDMixQ8zfDyyPWzwReQMqvgixkgSkG1T1X6hmMQ8bpezFsjM3DvWLQR
# pJs/F9I862Wphp7406CfbBpJEoj1vjsU+sjpz113aObTuBeuNO0SZyHLc0yPiDEp
# 4XkAKGgfjV4rbWu3fGmNS5EGkRYjZ37UVBo7REM5oJnU7iXoImJyCMq8vi4TWbBl
# Py+xu/ztppUgoHT3ygztGrRFbFTAKIQ1tOpmzND+1ba3jZKhtxmDsSLTX3ht0/xM
# 6NRJt1tCYwpQV4esT90I8TmtlUFQznwL9re8DhWboMNjnvVpJUTEwwECAwEAAaOC
# AYEwggF9MBAGCSsGAQQBgjcVAQQDAgEBMCMGCSsGAQQBgjcVAgQWBBR8O7wSyqRZ
# HtpdbuX9iiKEqnK0sjAdBgNVHQ4EFgQUCGFdaqNF+yzmIMhSP77NnTs9eVUwGQYJ
# KwYBBAGCNxQCBAweCgBTAHUAYgBDAEEwCwYDVR0PBAQDAgGGMA8GA1UdEwEB/wQF
# MAMBAf8wHwYDVR0jBBgwFoAUfbLKqwCLdyUZaZTUb2pB4M9R7nUwVwYDVR0fBFAw
# TjBMoEqgSIZGaHR0cDovL3BraS50dXJuZXItaW5kdXN0cmllcy5jb20vQ2VydEVu
# cm9sbC9UdXJuZXJJbmR1c3RyaWVzUm9vdENBLmNybDByBggrBgEFBQcBAQRmMGQw
# YgYIKwYBBQUHMAKGVmh0dHA6Ly9wa2kudHVybmVyLWluZHVzdHJpZXMuY29tL0Nl
# cnRFbnJvbGwvbXNmdC1ic3ItcHJvZDAxX1R1cm5lckluZHVzdHJpZXNSb290Q0Eu
# Y3J0MA0GCSqGSIb3DQEBCwUAA4ICAQAoGT+hr4fzbuXBNOmP3YWqt+E9m80oy3gj
# EV19OyfORA8QAAusFOJMvvj9jBWP0ABJ9j4ZhbYCv0X8BJvS/ynuZaRYGSd520eC
# iMei1HXFvjd2samKHWGx/PUVYTDN7GBecsT/jvmwVhoN1Z52/vQR/296jomqC1lK
# RHvEbjTAZkSNHutKYWC6KVs2FgQGvTqPFWGeJGYtUkxNms92SJ+sDjUNdysvOQuf
# bTMvxcNYtHzUf5P+A5CQDT9Mt1TniJW6+tWsadm47QkVQ39YS5sqO0H/SwNY7RWD
# a4wCUo4pP+3XC0SmlO7alM9IsBn0BlnEr/tZVdZGgqJ6oxCM35eaiysoPT1qdyfb
# 4tJDWujFc9k6mBwIb6aZ0A8Sg5/ayDOyilshhdHqmPDQLI7TMlerU5HBE7e0ZCgJ
# 4El/DGiySClDsXVqTQkP+wHpdXBXUq5mj7LVw6AMxtmIRVXQsXAwGMdaMB95uGUd
# acA8Cf9RrucIU6Le5lMU1LVy3ehwzVI4KHxHkRwViq6eTE0xo4Q1LST4rHV9JFv8
# 0KE8WbR5uxP5pLcjdFRRoBn4dK9LN6CO35S3lhFyzD475NH/N61mbxWBBZTGXiXW
# w8dt3dVOFmdb2JqjiaS4MOVymRAiLrHPSYvv/ibURZHEy6ABaJw2A+4riXTmObAL
# ctCZb0+WNTCCBtIwggS6oAMCAQICE1IABUx+OTYQ1nUOPSMAAQAFTH4wDQYJKoZI
# hvcNAQELBQAwXDETMBEGCgmSJomT8ixkARkWA2NvbTEhMB8GCgmSJomT8ixkARkW
# EXR1cm5lci1pbmR1c3RyaWVzMSIwIAYDVQQDExlUdXJuZXJJbmR1c3RyaWVzSXNz
# dWluZ0NBMB4XDTI2MTExMjE5NTE1OFoXDTI4MTExMTE5NTE1OFowfDETMBEGCgmS
# JomT8ixkARkWA2NvbTEhMB8GCgmSJomT8ixkARkWEXR1cm5lci1pbmR1c3RyaWVz
# MRIwEAYDVQQLDAlBbGxfVXNlcnMxFDASBgNVBAsTC0JhdG9uIFJvdWdlMRgwFgYD
# VQQDEw9TaGF3biBOLiBXYXRlcnMwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEK
# AoIBAQCpfZaSyGEcUxEePUJqZD737HgVlTkg3UblvFVVUwi0FL5NIojSRwxDSWs1
# +zfG6VLRSFbe12EmdE2pOUttpfP+6Bj4zZm73K3fKidfwd/bFS/DhvXY4L7CL6Ib
# 5mnhxThoEMnrzF4QyISgdnvFAmIP1dnJ4nqdEPR0wdxIDBNQmBvwoNJFE3wK55hD
# ++vIf951H5W3wGLgRGbU0JEzCtevziK3F5ZbhgPspg0rtBPW44ru73wsDUX1OTYf
# QQq6SEBuhbGS2cuXeJhD77Ffl51cyCaQawNvD5K03+uplF8w5QE7r/h0zrktw2nN
# 503IRU7S0+iH09zID6v8RSZC7D3FAgMBAAGjggJrMIICZzA5BgkrBgEEAYI3FQcE
# LDAqBiIrBgEEAYI3FQiGoqIBhbfTXYOBmzOF0sYGdzWE3dB+/dJRAgFkAgEDMBMG
# A1UdJQQMMAoGCCsGAQUFBwMDMAsGA1UdDwQEAwIHgDAbBgkrBgEEAYI3FQoEDjAM
# MAoGCCsGAQUFBwMDMB0GA1UdDgQWBBSTIA52LF2eWH/XC2ckKZvm22Ke+jAfBgNV
# HSMEGDAWgBQIYV1qo0X7LOYgyFI/vs2dOz15VTBaBgNVHR8EUzBRME+gTaBLhklo
# dHRwOi8vcGtpLnR1cm5lci1pbmR1c3RyaWVzLmNvbS9DZXJ0RW5yb2xsL1R1cm5l
# ckluZHVzdHJpZXNJc3N1aW5nQ0EuY3JsMIHDBggrBgEFBQcBAQSBtjCBszB+Bggr
# BgEFBQcwAoZyaHR0cDovL3BraS50dXJuZXItaW5kdXN0cmllcy5jb20vQ2VydEVu
# cm9sbC9tc2Z0LWJzcy1wcm9kMDEudHVybmVyLWluZHVzdHJpZXMuY29tX1R1cm5l
# ckluZHVzdHJpZXNJc3N1aW5nQ0EoMSkuY3J0MDEGCCsGAQUFBzABhiVodHRwOi8v
# cGtpLnR1cm5lci1pbmR1c3RyaWVzLmNvbS9vY3NwMDkGA1UdEQQyMDCgLgYKKwYB
# BAGCNxQCA6AgDB5zbndhdGVyc0B0dXJuZXItaW5kdXN0cmllcy5jb20wTgYJKwYB
# BAGCNxkCBEEwP6A9BgorBgEEAYI3GQIBoC8ELVMtMS01LTIxLTk1ODY2Nzg0Ny0x
# NTEzNDg5NTYwLTIzOTIxMDg1NC0yNzUzNzANBgkqhkiG9w0BAQsFAAOCAgEADMNY
# +Xtakg+2ZltkknL5OWpIFotrCyjbqKN8akwcfK4PM1INACpQc0OJfq3CNOX1Sye1
# sLKKWG9FSt9Jdd9FZrAC+o5Yzt1nSIZj+N1dK6gzO0b/EP34HpMir2LVi9w3Cbqi
# EouI+fZjeKBKbBSAK/5KPGwliicrdXdR45CYsIDhZ0iuyR89svTZJ3YqafwHv3+R
# hverx26RFaNY4H8akSj5vaHYJRIGUyMFtn8k0IlbRDCp2tzhdJpjwOApJ8ykw0p2
# 8sSjZdDOh9xjncBxfSeoFtCVMWBytwAlbfYpj/S1JnoL8zF0RCifiYG8ZGjBV4/r
# EKXrDu8jChfJqTWV+G/GpZP+CONOYXa7Rb8yPvwyc9vN/t8cgPRaIR6hK+YliXsY
# JkC8hrsIJkF6jFepv52T8Mu+7fA1C0LEEQm7v7jC8jw5K9eSb9HWwPyu+drJ29fJ
# A0eVoBi90OV7vcypMEvcZ5aCqP4iNDRqXKJT19o3190Am5lQZOm4BnTxeehsCU4C
# Yj7y745PRzfEyhU9KzBbYwaiPjkSeoTfiKhOMftExbH6s1h5cF1VZS+pMbr0j2Z7
# mNEU8+5LxUnhUezB32A1djxZctZk2H2/zp641cSuSc1s23IQvpTHT6jJna7r8i1z
# Yl+p27S7rmY6BO1nYG/seZkTYeYjRYKwAB5pa1cxggIUMIICEAIBATBzMFwxEzAR
# BgoJkiaJk/IsZAEZFgNjb20xITAfBgoJkiaJk/IsZAEZFhF0dXJuZXItaW5kdXN0
# cmllczEiMCAGA1UEAxMZVHVybmVySW5kdXN0cmllc0lzc3VpbmdDQQITUgAFTH45
# NhDWdQ49IwABAAVMfjAJBgUrDgMCGgUAoHgwGAYKKwYBBAGCNwIBDDEKMAigAoAA
# oQKAADAZBgkqhkiG9w0BCQMxDAYKKwYBBAGCNwIBBDAcBgorBgEEAYI3AgELMQ4w
# DAYKKwYBBAGCNwIBFTAjBgkqhkiG9w0BCQQxFgQUosW87O/rCFTmYePaxnzkqaLz
# ldkwDQYJKoZIhvcNAQEBBQAEggEAOfFPQULEHjA+YJb1VI3Uryj6OhyWmHJbNpBC
# ANfvenoPiMnghOe4bdgIS8D33UzWis91kjjtzAG9H1Ad2kUGxrAX1Ry+Z5ISDAbN
# QK+5C0a3IizjaH5MxEjFimOclAxSZ78KiiJA4xGGiCnqJs6ytD2RJd/4V9OND2c/
# x6FP7RLu+noyPJSx/F8j4AqKoNcBlNezV6jFJUjBxFppNXN9kLz4KdCh26bGfpTl
# 8LcHf+DWR8/FWBZJbj6lmPtL3dIMlhUCuGQyEHaAw5If6CvRBiwZ3hciqdiPNSPg
# K8xmeJa3ExAVSIdmwKXXxrkCduJVIcEEPt8NSMHUAY/WmhPUnQ==
# SIG # End signature block
