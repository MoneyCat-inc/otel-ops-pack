# SigNoz Stack Startup Script (PowerShell)
# Ensures proper initialization order and schema migration

Write-Host "Starting SigNoz Observability Stack..." -ForegroundColor Green

# docker-compose.yml requires SIGNOZ_JWT_SECRET and ships no default (the old default was public).
# On first start this writes a random value into .env next to the compose file; an existing value
# is kept. On a host with a SigNoz before 0.143.0 a new value signs every session out (a rotation).
& (Join-Path $PSScriptRoot 'BRAV/SCPT/security/ensure-signoz-signing-key.ps1') -EnvFile (Join-Path $PSScriptRoot '.env')

# Never change the SigNoz version of existing data here: that is upgrade-signoz-stack.ps1's work.
$composeFile = Join-Path $PSScriptRoot 'docker-compose.yml'
Import-Module (Join-Path $PSScriptRoot 'BRAV/SCPT/lib/SignozUpgradePath.psm1') -Force
try {
    Confirm-SignozStart -ComposeFile $composeFile
} catch {
    Write-Host "STOP: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# Start core services
Write-Host "Starting ZooKeeper and ClickHouse..." -ForegroundColor Yellow
docker-compose -f docker-compose.yml up -d signoz-zookeeper signoz-clickhouse

# Wait for ClickHouse to be ready
Write-Host "Waiting for ClickHouse to be ready..." -ForegroundColor Yellow
do {
    try {
        docker exec signoz-clickhouse clickhouse-client --query "SELECT 1" *> $null
        if ($LASTEXITCODE -eq 0) { break }
    } catch {}
    Write-Host "   ClickHouse not ready yet, waiting..." -ForegroundColor Gray
    Start-Sleep -Seconds 5
} while ($true)

Write-Host "ClickHouse is ready!" -ForegroundColor Green

# Run schema migration
Write-Host "Running SigNoz schema migration (sync)..." -ForegroundColor Yellow
docker-compose -f docker-compose.yml run --rm signoz-telemetrystore-migrator
if ($LASTEXITCODE -ne 0) {
    Write-Error "Schema migration failed. Check docker compose output above."
    exit $LASTEXITCODE
}

Write-Host "Schema migration completed!" -ForegroundColor Green

# Start remaining services
Write-Host "Starting SigNoz collector and frontend..." -ForegroundColor Yellow
docker-compose -f docker-compose.yml up -d
if ($LASTEXITCODE -ne 0) {
    Write-Host "STOP: the stack did not start. Check the docker compose output above." -ForegroundColor Red
    exit $LASTEXITCODE
}

# Wait for services to be healthy
Write-Host "Waiting for services to be healthy..." -ForegroundColor Yellow
Start-Sleep -Seconds 10

# Verify services
Write-Host "Verifying services..." -ForegroundColor Yellow
docker-compose -f docker-compose.yml ps

Write-Host "SigNoz stack is ready!" -ForegroundColor Green
Write-Host "   - SigNoz UI: http://localhost:8080" -ForegroundColor Cyan
Write-Host "   - OTLP gRPC: localhost:4317" -ForegroundColor Cyan
Write-Host "   - OTLP HTTP: localhost:4318" -ForegroundColor Cyan
Write-Host "   - ClickHouse: http://localhost:8123" -ForegroundColor Cyan
