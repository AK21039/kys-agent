# ============================================================
#  KYS Agent - on-prem sunucu baslatici + gozetmen (PowerShell)
#  PaktenCare'in start-onprem.ps1 desenini izler (docs/SETUP.md SS9 - PaktenCare deposu).
#
#  Ne yapar: `kys serve` surecini (web + API + MCP) PORT 3007'de, yazilabilir veritabaniyla
#  calistirir; cokerse 5 sn sonra yeniden baslatir. Gorev Zamanlayici gorevi
#  (register-kys-autostart.ps1) bunu oturum acilisinda baslatir.
#  Elle calistirmaya GEREK YOK (gorev zaten calistirir; ikinci kopya portu cakistirir).
#
#  CALISAN KAZANIR: canli bir gozetmen varsa bu betik hicbir seyi oldurmez, cikar.
#  Yeniden baslatma:  .\start-kys.ps1 -Restart     (eski gozetmen + sunucuyu kapatip yeniden baslatir)
#
#  Ayarlar (hepsi istege bagli, ortam degiskeniyle degistirilir):
#    KYS_PORT      varsayilan 3007 (PaktenCare port tablosunda bos numara)
#    KYS_BIND      varsayilan 0.0.0.0 (sirket aginda erisim; yalniz bu makine icin 127.0.0.1)
#    KYS_DB_PATH   varsayilan <depo>\data\kys-agent\kys.db
#    KYS_WEB_DIR   varsayilan <depo>\dist (derlenmis arayuz; index.html yoksa arayuz acilmaz)
#  KYS_WRITABLE=1 bu betikte sabit acilir (bulgu durumu yazilabilsin).
# ============================================================
param([switch]$Restart)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

$port = if ($env:KYS_PORT) { $env:KYS_PORT } else { '3007' }
$bind = if ($env:KYS_BIND) { $env:KYS_BIND } else { '0.0.0.0' }
$db   = if ($env:KYS_DB_PATH) { $env:KYS_DB_PATH } else { Join-Path $here 'data\kys-agent\kys.db' }
$webDir = if ($env:KYS_WEB_DIR) { $env:KYS_WEB_DIR } else { Join-Path $here 'dist' }
$kysExe = Join-Path $here '.venv\Scripts\kys.exe'

if (-not (Test-Path $kysExe)) { throw "kys.exe bulunamadi: $kysExe  (depo kokundeki .venv kurulu olmali)" }
if (-not (Test-Path $db))     { throw "Veritabani bulunamadi: $db" }

$logFile   = Join-Path $here 'kys-watchdog.log'
$stdoutLog = Join-Path $here 'kys-runtime.log'
$stderrLog = Join-Path $here 'kys-runtime.err.log'
function Write-WLog($msg) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg"
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

# --- Tek gozetmen kilidi ("PID|baslama") ---
$lockFile = Join-Path $env:TEMP 'kys-server.lock'
$myStart = $null
try { $myStart = (Get-Process -Id $PID).StartTime.ToString('o') } catch {}

function Get-LockOwner {
    try {
        if (-not (Test-Path $lockFile)) { return $null }
        $parts = ((Get-Content -Path $lockFile -Raw -ErrorAction Stop).Trim()) -split '\|'
        if ($parts.Count -lt 2) { return $null }
        $p = Get-Process -Id ([int]$parts[0]) -ErrorAction SilentlyContinue
        if (-not $p) { return $null }
        if ($p.StartTime.ToString('o') -ne $parts[1]) { return $null }   # PID baska surece gecmis
        return [int]$parts[0]
    } catch { return $null }
}

# Yalniz bu betigin kendi komut satirini tasiyan surecler (kendimiz haric - SETUP SS9.5/5)
function Get-KysProcesses {
    Get-CimInstance Win32_Process |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and
            ( $_.CommandLine -like '*start-kys.ps1*' -or
              ( $_.CommandLine -like '*kys.exe*' -and $_.CommandLine -like "*serve*--port $port*" ) ) }
}

$owner = Get-LockOwner
if ($owner -and $owner -ne $PID) {
    if (-not $Restart) {
        Write-WLog "Canli gozetmen var (PID $owner). Hicbir sey yapilmadi. Yeniden baslatmak icin: .\start-kys.ps1 -Restart"
        return
    }
    Write-WLog "-Restart: eski gozetmen ve sunucu kapatiliyor."
    Get-KysProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
}
Set-Content -Path $lockFile -Value "$PID|$myStart"

# --- Ortam ---
$env:KYS_WRITABLE = '1'
$env:KYS_DB_PATH  = $db
if (Test-Path (Join-Path $webDir 'index.html')) { $env:KYS_WEB_DIR = $webDir }
else { Write-WLog "UYARI: arayuz derlemesi yok ($webDir\index.html). Yalniz API calisir." }

Write-WLog "KYS baslatiliyor: port=$port bind=$bind db=$db writable=1"

try {
    while ($true) {
        # Onceki calismanin gunlugunu sakla (tek yedek)
        if (Test-Path $stderrLog) { Copy-Item $stderrLog "$stderrLog.prev" -Force -ErrorAction SilentlyContinue }
        if (Test-Path $stdoutLog) { Copy-Item $stdoutLog "$stdoutLog.prev" -Force -ErrorAction SilentlyContinue }

        # -NoNewWindow KULLANMA: dosyaya yonlendir (SETUP SS9.5/4)
        # Start-Process argumanlari tirnaklamaz; yol bosluk iceriyor ("KYS Agent")
        $proc = Start-Process -FilePath $kysExe `
            -ArgumentList @('serve', '--port', $port, '--host', $bind, '--db', "`"$db`"") `
            -WorkingDirectory $here -WindowStyle Hidden `
            -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
            -PassThru -Wait
        Write-WLog "Sunucu sona erdi, cikis kodu=$($proc.ExitCode). 5 sn sonra yeniden baslatilacak."
        Start-Sleep -Seconds 5
    }
} finally {
    if ((Get-LockOwner) -eq $PID) { Remove-Item $lockFile -Force -ErrorAction SilentlyContinue }
}
