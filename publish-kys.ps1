# ============================================================
#  KYS Agent - yerel veritabanini Cloud Run (kys-qa) sorgu servisine yayinlar
#  Gece gorevi "KYS-Publish" (register-kys-publish.ps1) bunu her gun 03:30'da calistirir.
#  Elle:  & 'C:\Users\bakim\PaktenCare\_tools\pwsh\pwsh.exe' -File .\publish-kys.ps1 [-Force]
#
#  Adimlar:
#   1. kys publish --pages  -> salt okunur kopya (kys-query.db) + PDF sayfa goruntuleri (yalniz yeniler)
#   2. Kopya son yuklenenle aynıysa durur (yeni revizyon acilmaz); -Force ile yine de yukler
#   3. Bucket'taki mevcut kys.db -> yedek/gece-<zaman>.db (son 14 gece-* yedegi tutulur)
#   4. kys.db + pages/ yuklenir, Cloud Run'da yeni revizyon baslatilir (KYS_DB_REV)
#
#  gcloud: PaktenCare'in tasinabilir SDK'si, AYRI "kys" yapilandirmasiyla (azekaleoglu hesabi);
#  PaktenCare'in "default" yapilandirmasi (aydinkaleoglu) degismez.
#  `kys publish --upload` KULLANILMAZ: gcloud'u eski powershell.exe ile cagirir, bu makinede engelli.
# ============================================================
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

$bucket  = 'gs://kys-agent-qa-data-268170449963'
$service = 'kys-qa'
$region  = 'europe-west1'
$keepBackups = 14

$kysExe = Join-Path $here '.venv\Scripts\kys.exe'
$db     = Join-Path $here 'data\kys-agent\kys.db'
$outDir = Join-Path $env:LOCALAPPDATA 'kys-agent\publish'
$outDb  = Join-Path $outDir 'kys-query.db'
$pages  = Join-Path $outDir 'pages'
$hashFile = Join-Path $outDir 'son-yukleme.sha256'
$gcloud = Join-Path (Split-Path $here -Parent) 'PaktenCare\_tools\google-cloud-sdk\bin\gcloud.ps1'
$logFile = Join-Path $here 'publish-kys.log'
$shareInbox = '\\10.10.10.25\Proje\KYS Agent\data\inbox'

function Write-PLog($msg) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg"
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}
function Invoke-GCloud {
    $out = & $gcloud @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "gcloud $($args[0..2] -join ' ') basarisiz (kod $LASTEXITCODE): $($out | Select-Object -Last 5 | Out-String)" }
    return $out
}

try {
    foreach ($p in $kysExe, $db, $gcloud) { if (-not (Test-Path $p)) { throw "Bulunamadi: $p" } }
    $env:CLOUDSDK_PYTHON = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
    $env:CLOUDSDK_ACTIVE_CONFIG_NAME = 'kys'
    $env:KYS_DB_PATH = $db

    # Kaynak PDF'ler ag paylasiminda (DB'de "data\inbox\..." goreli yol); sayfa goruntusu icin yerele kopyalanir.
    # Yalniz yeni/degisen PDF'ler; yerelde silme yok. Paylasima ulasilamazsa yayin yine surer.
    if (Test-Path $shareInbox) {
        robocopy $shareInbox (Join-Path $here 'data\inbox') *.pdf /E /XO /R:1 /W:1 /NP /NJH /NJS /NFL /NDL | Out-Null
        if ($LASTEXITCODE -ge 8) { Write-PLog "UYARI: PDF kopyalama hatasi (robocopy $LASTEXITCODE)" }
    } else { Write-PLog "UYARI: paylasim yok ($shareInbox); sayfa goruntuleri guncellenmeyebilir" }

    Write-PLog "Yayin kopyasi uretiliyor ($db)"
    Push-Location $here
    try { & $kysExe publish --out $outDb --pages $pages 2>&1 | ForEach-Object { Write-PLog "  $_" } }
    finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "kys publish basarisiz (kod $LASTEXITCODE)" }

    # Sayfa goruntuleri DB'den bagimsiz: rsync yalniz farki yukler, revizyon gerektirmez
    if (Test-Path $pages) { Invoke-GCloud storage rsync $pages "$bucket/pages" --recursive | Out-Null }

    $hash = (Get-FileHash $outDb -Algorithm SHA256).Hash
    $last = if (Test-Path $hashFile) { (Get-Content $hashFile -Raw).Trim() } else { '' }
    if ($hash -eq $last -and -not $Force) {
        Write-PLog "Veri son yuklemeden beri degismedi; yukleme yapilmadi."
        return
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    Write-PLog "Bulut yedegi: $bucket/yedek/gece-$stamp.db"
    Invoke-GCloud storage cp "$bucket/kys.db" "$bucket/yedek/gece-$stamp.db" | Out-Null

    Write-PLog "Yukleniyor: kys.db"
    Invoke-GCloud storage cp $outDb "$bucket/kys.db" | Out-Null

    Write-PLog "Cloud Run yeni revizyon: $service"
    Invoke-GCloud run services update $service --region $region --update-env-vars "KYS_DB_REV=$([DateTimeOffset]::Now.ToUnixTimeSeconds())" --quiet | Out-Null
    Set-Content -Path $hashFile -Value $hash

    # Eski gece yedekleri (yalniz bu betigin "gece-" yedekleri; elle alinanlara dokunulmaz)
    $old = Invoke-GCloud storage ls "$bucket/yedek/gece-*.db" | Where-Object { $_ -like 'gs://*' } | Sort-Object -Descending | Select-Object -Skip $keepBackups
    foreach ($o in $old) { Invoke-GCloud storage rm $o | Out-Null; Write-PLog "Eski yedek silindi: $o" }

    Write-PLog "TAMAM"
} catch {
    Write-PLog "HATA: $($_.Exception.Message)"
    exit 1
}
