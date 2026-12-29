#Requires -Version 5.1

$ErrorActionPreference = 'Stop'

Write-Host "[stop-all] Stopping OTel Windows -> SigNoz Kit" -ForegroundColor Yellow

# Stop Windows OTel Collector service
Write-Host "[stop-all] Stopping Windows OTel Collector service..." -ForegroundColor Yellow
try {
    Stop-Service -Name "otelcol-contrib" -Force -ErrorAction Stop
    Write-Host "[stop-all] OK Windows OTel Collector service stopped" -ForegroundColor Green
} catch {
    Write-Host "[stop-all] WARN Windows OTel Collector service stop failed: $_" -ForegroundColor Yellow
}
$service = Get-Service -Name "otelcol-contrib" -ErrorAction SilentlyContinue # nothing on a machine without it

# Stop Docker stack. "stop" keeps the containers, "down" would remove them: the start scripts read from
# them which SigNoz version the data belongs to. Docker may start them again when it starts itself
# (restart: always in docker-compose.yml).
Write-Host "[stop-all] Stopping SigNoz Docker stack..." -ForegroundColor Yellow
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Host "[stop-all] ERROR docker was not found on PATH" -ForegroundColor Red
    exit 1
}
$ErrorActionPreference = 'Continue' # docker writes its progress to the error stream
docker compose -f (Join-Path $repoRoot 'docker-compose.yml') stop

if ($LASTEXITCODE -ne 0) {
    Write-Host "[stop-all] ERROR Failed to stop Docker stack" -ForegroundColor Red
    exit 1
}

if ($service -and $service.Status -ne 'Stopped') {
    Write-Host "[stop-all] WARN SigNoz is stopped, the Windows OTel Collector service is not" -ForegroundColor Yellow
    exit 1
}

Write-Host "[stop-all] OK All services stopped successfully!" -ForegroundColor Green