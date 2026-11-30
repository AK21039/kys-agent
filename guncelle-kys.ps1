# ============================================================
#  KYS Agent - on-prem sunucuyu GitHub'daki son main koduna gecirir
#  (PaktenCare'deki "git pull + start-onprem.ps1 -Restart" karsiligi)
#  Kullanim:  & 'C:\Users\bakim\PaktenCare\_tools\pwsh\pwsh.exe' -File .\guncelle-kys.ps1
#
#  1. git pull --ff-only (yerelde ayrisma varsa durur, birlestirme yapmaz)
#  2. backend/pyproject.toml degistiyse: pip install -e backend[server]
#  3. src/ veya web derleme dosyalari degistiyse: arayuz yeniden derlenir (dist/)
#     package.json/package-lock.json degistiyse durur: yeni npm paketi elle kurulmali
#  4. KYS-Server gorevi durdurulup yeniden baslatilir, /qa/api/health beklenir
#  Cloud Run'in kodu GitHub push'u ile kendisi guncellenir; verisi gece KYS-Publish ile.
# ============================================================
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
Set-Location $here
$port = if ($env:KYS_PORT) { $env:KYS_PORT } else { '3007' }

$before = (git rev-parse HEAD).Trim()
git fetch origin main
if ($LASTEXITCODE -ne 0) { throw "git fetch basarisiz" }
git pull --ff-only origin main
if ($LASTEXITCODE -ne 0) { throw "git pull --ff-only basarisiz (yerel degisiklik ya da ayrisma var); elle bakilmali" }
$after = (git rev-parse HEAD).Trim()
if ($before -eq $after) { Write-Host "Kod zaten guncel ($after)." -ForegroundColor Yellow }
$changed = if ($before -ne $after) { git diff --name-only $before $after } else { @() }

if ($changed -match '^(package\.json|package-lock\.json)$') {
    throw "npm bagimliliklari degismis; once node_modules guncellenmeli (bu betik npm install calistirmaz). Sunucu yeniden baslatilmadi."
}
if ($changed -contains 'backend/pyproject.toml') {
    Write-Host "Python bagimliliklari guncelleniyor..." -ForegroundColor Cyan
    & (Join-Path $here '.venv\Scripts\python.exe') -m pip install -q -e "backend[server]"
    if ($LASTEXITCODE -ne 0) { throw "pip install basarisiz" }
}
if ($changed -match '^(src/|index\.html|vite\.config\.ts|tsconfig)') {
    Write-Host "Arayuz derleniyor (dist/)..." -ForegroundColor Cyan
    $env:ComSpec = (Get-Process -Id $PID).Path   # cmd.exe kapali; vite sonunda ComSpec'i cagirir
    node node_modules\vite\bin\vite.js build
    if ($LASTEXITCODE -ne 0) { throw "vite build basarisiz" }
}

Write-Host "KYS-Server yeniden baslatiliyor..." -ForegroundColor Cyan
Stop-ScheduledTask -TaskName 'KYS-Server' -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and
        ( $_.CommandLine -like '*start-kys.ps1*' -or
          ( $_.CommandLine -like '*kys.exe*' -and $_.CommandLine -like "*serve*--port $port*" ) ) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 2
Remove-Item (Join-Path $env:TEMP 'kys-server.lock') -ErrorAction SilentlyContinue
Start-ScheduledTask -TaskName 'KYS-Server'

for ($i = 0; $i -lt 60; $i++) {
    try {
        $r = Invoke-WebRequest "http://localhost:$port/qa/api/health" -UseBasicParsing -TimeoutSec 3
        if ($r.StatusCode -eq 200) { Write-Host "HAZIR: $after" -ForegroundColor Green; return }
    } catch {}
    Start-Sleep -Seconds 1
}
throw "KYS 60 sn icinde yanit vermedi; kys-runtime.err.log'a bakin."
