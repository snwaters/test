# 1. Run Windows Update Script
#Write-Host "[1/1] Executing Windows Update script..." -ForegroundColor Yellow
#$updateScript = "C:\osdcloud\Scripts\SetupComplete\Windows_update.ps1"
#if (Test-Path -Path $updateScript) {
#    & $updateScript
#} else {
#    Write-Warning "Windows update script not found: $updateScript"
#}

Restart-Computer -Force
