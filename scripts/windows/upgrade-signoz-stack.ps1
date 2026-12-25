<#
.SYNOPSIS
    Move the SigNoz stack to its next version, one stop of SigNoz's upgrade path per run.
.DESCRIPTION
    Without -Apply this only reads: it prints the version that this host's data was last used by,
    what runs right now, the versions up to the one that docker-compose.yml pins, and the way back.

    With -Apply it does the next stop and ends:
      1. pull the images of that stop
      2. stop signoz and the collector (senders with a queue, like the Windows collector, deliver later)
      3. copy /var/lib/signoz (users, rules, dashboards) to backups/signoz-upgrade/
      4. run that stop's telemetry store migrations and check that they are complete
      5. start the stack with that stop's images, and wait until SigNoz answers with that version
         and the collector is healthy
    Then look at SigNoz, and run it again for the next stop. After `docker compose down` the first
    run only starts the version again that the data belongs to.

    A failure before step 5 starts the previous containers again. Until then the metastore is
    untouched, and the telemetry store migrations on this path drop nothing. After that the new
    version may have changed the metastore, so the way back is -Restore with the folder of step 3.

    ClickHouse (traces, logs, metrics) is neither copied nor restored here. Copy it once, before the
    first stop: stop signoz-otel-collector, signoz, signoz-clickhouse and signoz-zookeeper, archive
    the volumes clickhouse_data and signoz_zookeeper_data together, because replicated tables keep
    part of their state in ZooKeeper, and start the containers again with `docker compose start`.
.PARAMETER Apply
    Do the next stop. Without it nothing is changed.
.PARAMETER Restore
    A folder below backups/signoz-upgrade/. Puts the metastore of that folder back and starts the
    version it came from. What changed in SigNoz since then is lost there; the metastore that gets
    replaced is copied into the same folder first.

    ClickHouse stays as it is, and the older version runs with the newer tables. But once 0.150.0 has
    migrated them, the search for traces by attribute in 0.138.0 ends with an error. To go back that
    far, first put your copies of ClickHouse and ZooKeeper back.
.PARAMETER TimeoutSeconds
    How long to wait each time: for ClickHouse, for a SigNoz that compose no longer waits for, and
    for the collector (default: 600).
.EXAMPLE
    pwsh -File scripts/windows/upgrade-signoz-stack.ps1
.EXAMPLE
    pwsh -File scripts/windows/upgrade-signoz-stack.ps1 -Apply
.EXAMPLE
    pwsh -File scripts/windows/upgrade-signoz-stack.ps1 -Restore backups/signoz-upgrade/<folder>
.NOTES
    Exit codes: 0 = plan printed, stop done, restored, or nothing to do; 1 = refused or failed.
#>
[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(ParameterSetName = 'Apply', Mandatory = $true)][switch]$Apply,
    [Parameter(ParameterSetName = 'Restore', Mandatory = $true)][string]$Restore,
    [int]$TimeoutSeconds = 600
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$composeFile = Join-Path $repoRoot 'docker-compose.yml'
Import-Module (Join-Path $repoRoot 'BRAV/SCPT/lib/SignozUpgradePath.psm1') -Force
Import-Module (Join-Path $repoRoot 'BRAV/SCPT/lib/OtelPorts.psm1') -Force
$signozUrl = "http://127.0.0.1:$((Get-OtelPorts -RepoRoot $repoRoot).SignozUiHttp)"
$signingKey = Join-Path $repoRoot 'BRAV/SCPT/security/ensure-signoz-signing-key.ps1'
$envFile = Join-Path $repoRoot '.env'
$backups = Join-Path $repoRoot 'backups/signoz-upgrade'

function Write-Plan {
    # The versions that are left; for the first one also what to do before it.
    param($Steps)
    if (-not $Steps) {
        Write-Host 'docker-compose.yml pins that version, so no stop is left.' -ForegroundColor Green
        return
    }
    Write-Host 'Still to do, one run each:'
    foreach ($step in $Steps) {
        $kind = if ($step.RequiredStop) { 'required stop' } else { 'target' }
        Write-Host "  $($step.SigNoz) with collector $($step.Collector) ($kind) $($step.Guide)"
    }
    if ($Steps[0].Before) { Write-Host "Before $($Steps[0].SigNoz): $($Steps[0].Before)" -ForegroundColor Yellow }
}

function Invoke-Compose {
    # docker compose with the given files; output goes to the console, a failure ends the run.
    param([string[]]$Files, [string[]]$Arguments)
    $fileArguments = @($Files | ForEach-Object { '-f', $_ })
    & docker compose @fileArguments @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "docker compose $($Arguments -join ' ') failed (exit $LASTEXITCODE)." }
}

function Write-ImageFile {
    # A compose file that replaces the three SigNoz images of docker-compose.yml.
    param([string]$File, [version]$SigNoz, [version]$Collector)
    New-Item -ItemType Directory -Path (Split-Path -Parent $File) -Force | Out-Null
    Set-Content -LiteralPath $File -Encoding ASCII -Value @(
        'services:'
        "  signoz:`n    image: signoz/signoz:v$SigNoz"
        "  signoz-telemetrystore-migrator:`n    image: signoz/signoz-otel-collector:v$Collector"
        "  signoz-otel-collector:`n    image: signoz/signoz-otel-collector:v$Collector"
    )
}

function Get-ContainerId {
    # The id of a service's container, running or not; nothing after `docker compose down`.
    param([string]$Service)
    Invoke-SignozDocker @('compose', '-f', $composeFile, 'ps', '-a', '-q', $Service) | Select-Object -First 1
}

function Get-ContainerState {
    # 'healthy', 'starting' or 'unhealthy' for a running container, otherwise its status ('exited',
    # 'created') or 'missing'. Docker calls a stopped container unhealthy too, so ask for Running first.
    param([string]$Service)
    $id = Get-ContainerId $Service
    if (-not $id) { return 'missing' }
    Invoke-SignozDocker @('inspect', '--format', '{{if and .State.Running .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $id)
}

function Get-StackState {
    # What runs right now, for example 'SigNoz 0.138.0, collector healthy'.
    $version = try {
        ConvertTo-SignozVersion ([string](Invoke-RestMethod -Uri "$signozUrl/api/v1/version" -TimeoutSec 5).version)
    } catch { 'silent' }
    "SigNoz $version, collector $(Get-ContainerState 'signoz-otel-collector')"
}

function Invoke-UpAndWait {
    # Start the stack, then wait until SigNoz answers with that version and the collector is healthy.
    param([string[]]$Files, [version]$Version)
    try {
        Invoke-Compose $Files @('up', '-d')
    } catch {
        # compose gives up once SigNoz counts as unhealthy, after about three minutes, and has not
        # started the collector then. As long as SigNoz is still at work, wait for it and try again.
        $failure = $_.Exception.Message
        $notice = "compose gave up, but SigNoz may only be slow. Leave this window open: the script waits up to $TimeoutSeconds s more for it."
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while (($health = Get-ContainerState 'signoz') -ne 'healthy') {
            if ($health -notin 'starting', 'unhealthy' -or (Get-Date) -ge $deadline) { throw "$failure SigNoz is $health." }
            if ($notice) { Write-Host $notice -ForegroundColor Yellow }
            $notice = ''
            Start-Sleep -Seconds 3
        }
        Invoke-Compose $Files @('up', '-d')
    }
    $expected = "SigNoz $Version, collector healthy"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while (($state = Get-StackState) -ne $expected) {
        if ((Get-Date) -ge $deadline) { throw "After $TimeoutSeconds s: $state. Expected: $expected." }
        Start-Sleep -Seconds 3
    }
}

function Copy-Metastore {
    # /var/lib/signoz as a whole: the newest changes are in signoz.db-wal, not in signoz.db.
    param([string]$To)
    New-Item -ItemType Directory -Path $To -Force | Out-Null
    Invoke-SignozDocker @('cp', "$(Get-ContainerId 'signoz'):/var/lib/signoz", $To) | Out-Null
}

function Write-WayBack {
    # The newest copy that was taken before the data moved to version $Current.
    param([version]$Current)
    $copy = Get-ChildItem -Path $backups -Directory -ErrorAction SilentlyContinue | Sort-Object -Property Name | Where-Object {
        $_.Name -match '-from-(\d+\.\d+\.\d+)$' -and [version]$Matches[1] -lt $Current -and
        (Test-Path -LiteralPath (Join-Path $_.FullName 'signoz/signoz.db'))
    } | Select-Object -Last 1
    if ($copy) {
        Write-Host "The way back to $($copy.Name -replace '^.*-from-'): pwsh -File scripts/windows/upgrade-signoz-stack.ps1 -Restore `"$($copy.FullName)`"" -ForegroundColor Yellow
    }
}

function Resume-SameVersion {
    # After `docker compose down` there is data but no container: start the version it belongs to.
    param([version]$Version, [version]$Collector)
    if (-not $Collector) { throw "There is no signoz container, and no collector is known for $Version. Start that version first." }
    Write-Host "There is no signoz container. Starting $Version, the version that the data belongs to." -ForegroundColor Cyan
    & $signingKey -EnvFile $envFile
    $file = Join-Path $backups "docker-compose.$Version.yml"
    Write-ImageFile -File $file -SigNoz $Version -Collector $Collector
    Invoke-UpAndWait -Files @($composeFile, $file) -Version $Version
    Write-Host "SigNoz $Version runs again. Look at it, then run the same command once more." -ForegroundColor Green
}

function Restore-Signoz {
    # Back to the version that the copy in $Folder was taken from.
    param([string]$Folder)
    $copy = Join-Path $Folder 'signoz'
    $files = @($composeFile, (Join-Path $Folder 'docker-compose.before.yml'))
    foreach ($needed in $files[1], (Join-Path $copy 'signoz.db')) {
        if (-not (Test-Path -LiteralPath $needed)) { throw "$needed is missing, so this folder is no way back." }
    }
    $before = (Get-SignozPin -ComposeFile $files[1]).SigNoz
    & $signingKey -EnvFile $envFile
    # Step 2 reads from the container. After `docker compose down`, create one without starting it.
    Invoke-Compose $files @('create', '--no-recreate', 'signoz')

    Write-Host '[1/4] Stopping signoz and the collector' -ForegroundColor Cyan
    Invoke-Compose $files @('stop', 'signoz-otel-collector', 'signoz')

    $aside = Join-Path $Folder "replaced-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Write-Host "[2/4] Copying the metastore that gets replaced to $aside" -ForegroundColor Cyan
    Copy-Metastore -To $aside

    # First the copy goes beside the old files, so that nothing is deleted when it cannot be read. Then
    # everything named signoz.db* goes: a newer signoz.db-wal beside an older signoz.db would damage it.
    Write-Host "[3/4] Putting the metastore of $before back" -ForegroundColor Cyan
    Invoke-Compose $files @('run', '--rm', '--no-deps', '--volume', "${copy}:/copy:ro", '--entrypoint', 'sh', 'signoz', '-c',
        'cd /var/lib/signoz && rm -rf back && mkdir back && cp /copy/signoz.db* back/ && rm -f signoz.db* && mv back/* . && rmdir back')

    Write-Host "[4/4] Starting SigNoz $before" -ForegroundColor Cyan
    Save-SignozDataVersion -ComposeFile $composeFile -Version $before
    Invoke-UpAndWait -Files $files -Version $before
    Write-Host "SigNoz $before runs with the metastore from before the upgrade." -ForegroundColor Green
}

try {
    if ($Restore) {
        Restore-Signoz -Folder (Resolve-Path -LiteralPath $Restore).Path
        exit 0
    }

    $path = Get-SignozUpgradePath -RepoRoot $repoRoot
    $pin = Get-SignozPin -ComposeFile $composeFile
    $target = $path.Steps[-1]
    if ($target.SigNoz -ne $pin.SigNoz -or $target.Collector -ne $pin.Collector) {
        throw "DELT/CONF/signoz-upgrade-path.json ends at $($target.SigNoz) with $($target.Collector), docker-compose.yml pins $($pin.SigNoz) with $($pin.Collector)."
    }

    $current = Get-SignozDataVersion -ComposeFile $composeFile
    if (-not $current) {
        Write-Host 'There is no SigNoz data on this host. A fresh install needs no stops: pwsh -File start-signoz.ps1'
        exit 0
    }
    if ($current -lt $path.From -or $current -gt $pin.SigNoz) {
        throw (Get-SignozRefusal -DataVersion $current -Pin $pin.SigNoz -Path $path)
    }
    $left = @($path.Steps | Where-Object { $_.SigNoz -gt $current })
    $state = Get-StackState
    Write-Host "SigNoz data on this host was last used by $current. Right now: $state."
    Write-Plan -Steps $left
    if (-not $Apply) {
        Write-WayBack -Current $current
        if ($left) { Write-Host 'Nothing was changed. Do the next stop with: pwsh -File scripts/windows/upgrade-signoz-stack.ps1 -Apply' }
        exit 0
    }

    if (-not (Get-ContainerId 'signoz')) {
        $collector = if ($current -eq $path.From) { $path.FromCollector }
        else { $path.Steps | Where-Object { $_.SigNoz -eq $current } | ForEach-Object { $_.Collector } }
        Resume-SameVersion -Version $current -Collector $collector
        exit 0
    }

    # A stop counts as done only when that version works, so never build on one that does not.
    if ($state -ne "SigNoz $current, collector healthy") {
        throw "The stack does not work as $current ($state, asked on $signozUrl). Mend that first. 'docker compose start' starts the containers as they are."
    }
    Save-SignozDataVersion -ComposeFile $composeFile -Version $current
    if (-not $left) { exit 0 }

    $step = $left[0]
    & $signingKey -EnvFile $envFile
    $folder = Join-Path $backups "$(Get-Date -Format 'yyyyMMdd-HHmmss')-from-$current"
    $collector = Invoke-SignozDocker @('inspect', '--format', '{{.Config.Image}}', (Get-ContainerId 'signoz-otel-collector'))
    Write-ImageFile -File (Join-Path $folder 'docker-compose.before.yml') -SigNoz $current `
        -Collector (ConvertTo-SignozVersion $collector)

    # The last stop is docker-compose.yml itself; every other one replaces its three images.
    $files = @($composeFile)
    if ($step.SigNoz -ne $pin.SigNoz) {
        $files += Join-Path $folder "docker-compose.$($step.SigNoz).yml"
        Write-ImageFile -File $files[1] -SigNoz $step.SigNoz -Collector $step.Collector
    }

    Write-Host "[1/5] Pulling the images of $($step.SigNoz)" -ForegroundColor Cyan
    Invoke-Compose $files @('pull', 'signoz', 'signoz-telemetrystore-migrator', 'signoz-otel-collector')

    try {
        Write-Host '[2/5] Stopping signoz and the collector' -ForegroundColor Cyan
        Invoke-Compose $files @('stop', 'signoz-otel-collector', 'signoz')

        Write-Host "[3/5] Copying /var/lib/signoz to $folder" -ForegroundColor Cyan
        Copy-Metastore -To $folder
        $copy = Get-Item -LiteralPath (Join-Path $folder 'signoz/signoz.db') -ErrorAction SilentlyContinue
        if (-not $copy -or $copy.Length -eq 0) { throw "The copy in $folder holds no signoz.db." }

        Write-Host "[4/5] Migrating the telemetry store with collector $($step.Collector)" -ForegroundColor Cyan
        Invoke-Compose $files @('up', '-d', '--wait', '--wait-timeout', "$TimeoutSeconds", 'signoz-zookeeper', 'signoz-clickhouse')
        Invoke-Compose $files @('run', '--rm', 'signoz-telemetrystore-migrator')
        Invoke-Compose $files @('run', '--rm', 'signoz-telemetrystore-migrator',
            '/signoz-otel-collector migrate sync check && /signoz-otel-collector migrate async check')
    } catch {
        $reason = $_.Exception.Message
        Write-Host "Failed before SigNoz itself was touched. Starting $current again." -ForegroundColor Yellow
        & docker compose -f $composeFile start signoz signoz-otel-collector | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host "$current did not start either (exit $LASTEXITCODE). Its containers and its metastore are unchanged: docker compose start" -ForegroundColor Red
        }
        throw $reason
    }

    try {
        Write-Host "[5/5] Starting SigNoz $($step.SigNoz) and waiting for it and the collector" -ForegroundColor Cyan
        # Noted before the start: from here on the data may belong to the new version.
        Save-SignozDataVersion -ComposeFile $composeFile -Version $step.SigNoz
        Invoke-UpAndWait -Files $files -Version $step.SigNoz
    } catch {
        Write-Host "SigNoz $($step.SigNoz) may have changed the metastore already, so $current must not simply start again." -ForegroundColor Yellow
        Write-Host 'Look at: docker compose ps signoz, and docker compose logs signoz signoz-otel-collector' -ForegroundColor Yellow
        Write-Host "If SigNoz is healthy after all: docker compose start. Then this script without a switch shows whether $($step.SigNoz) works." -ForegroundColor Yellow
        Write-WayBack -Current $step.SigNoz
        throw
    }

    Write-Host "SigNoz $($step.SigNoz) runs." -ForegroundColor Green
    if ($step.After) { Write-Host "Look now: $($step.After)" -ForegroundColor Yellow }
    Write-WayBack -Current $step.SigNoz
    Write-Plan -Steps @($left | Select-Object -Skip 1)
    exit 0
} catch {
    Write-Host "STOP: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
