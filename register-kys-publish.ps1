# ============================================================
#  KYS Agent - gece yayin gorevini (KYS-Publish, her gun 03:30) Gorev Zamanlayici'ya kaydeder
#  register-kys-autostart.ps1 ile ayni desen (admin GEREKMEZ, conhost --headless, tasinabilir pwsh).
#  Kullanim:  pwsh -ExecutionPolicy Bypass -File .\register-kys-publish.ps1
#  Kaldirmak: Unregister-ScheduledTask -TaskName "KYS-Publish" -Confirm:$false
# ============================================================
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

$Pwsh = Join-Path (Split-Path $here -Parent) 'PaktenCare\_tools\pwsh\pwsh.exe'
if (-not (Test-Path $Pwsh)) { $Pwsh = (Get-Process -Id $PID).Path }
$script = Join-Path $here 'publish-kys.ps1'
if (-not (Test-Path $script)) { throw "publish-kys.ps1 bulunamadi: $script" }

$taskName = 'KYS-Publish'
$action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" `
    -Argument "--headless `"$Pwsh`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`"" `
    -WorkingDirectory $here
$trigger = New-ScheduledTaskTrigger -Daily -At '03:30'   # PaktenCare-Backup 03:00'ten sonra
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings `
    -Description 'KYS Agent: yerel veritabanini Cloud Run kys-qa servisine yayinlar (gece 03:30)' -Force | Out-Null
Write-Host "Kaydedildi: $taskName (her gun 03:30)" -ForegroundColor Green
