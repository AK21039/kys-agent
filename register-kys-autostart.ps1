# ============================================================
#  KYS Agent - sunucuyu Gorev Zamanlayici'ya kaydeder (admin GEREKMEZ)
#  PaktenCare'in register-autostart.ps1 desenidir (ayni ayarlar, SETUP SS9.4-9.5).
#
#  Kullanim (SUNUCU PC'DE, kendi kullanicinizla):
#    pwsh -ExecutionPolicy Bypass -File .\register-kys-autostart.ps1
#  Kaldirmak:  Unregister-ScheduledTask -TaskName "KYS-Server" -Confirm:$false
#  Elle baslatmak/durdurmak:  Start-ScheduledTask -TaskName "KYS-Server"
#
#  Bu betik gorevi YALNIZ KAYDEDER; baslatmaz. Baslatmak icin yukaridaki Start-ScheduledTask
#  ya da oturumu yeniden acmak gerekir (sunucu yasam dongusu kullaniciya aittir).
#  NOT: schtasks.exe /create bu makinede "Erisim engellendi" verir; Register-ScheduledTask calisir.
# ============================================================
param([string]$Pwsh)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

# PowerShell secimi: -Pwsh ile verilen > PaktenCare'in tasinabilir pwsh'i > bu oturumun pwsh'i.
# (Store surumu guncellenince yolu silinir ve calisan surecleri kapatir - SETUP SS9.1.2.)
if (-not $Pwsh) {
    $candidate = Join-Path (Split-Path $here -Parent) 'PaktenCare\_tools\pwsh\pwsh.exe'
    $Pwsh = if (Test-Path $candidate) { $candidate } else { (Get-Process -Id $PID).Path }
}
if (-not (Test-Path $Pwsh)) { throw "pwsh bulunamadi: $Pwsh" }

$script = Join-Path $here 'start-kys.ps1'
if (-not (Test-Path $script)) { throw "start-kys.ps1 bulunamadi: $script" }

$taskName = 'KYS-Server'

# conhost --headless: hic pencere acmaz (SETUP SS9.5/9)
$action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" `
    -Argument "--headless `"$Pwsh`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`"" `
    -WorkingDirectory $here

$trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$trigger.Delay = 'PT30S'   # PaktenCare-Server'dan (15 sn) sonra baslasin

# Yukseltme YOK, yalniz kullanici oturumu aciksa calisir
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType Interactive -RunLevel Limited

# ExecutionTimeLimit SIFIR sart: varsayilan 72 saat gorevi oldurur (SETUP SS9.5/3)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings `
    -Description 'KYS Agent sorgu servisi (web+API, port 3007, yazilabilir)' -Force | Out-Null
Write-Host "Kaydedildi: $taskName  (pwsh: $Pwsh)" -ForegroundColor Green
Write-Host "Baslatmak icin: Start-ScheduledTask -TaskName '$taskName'" -ForegroundColor Cyan
