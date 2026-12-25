# SignozUpgradePath.psm1 - may docker-compose.yml's SigNoz version start on this host's data?
# Data: DELT/CONF/signoz-upgrade-path.json. Pins: docker-compose.yml.
#
# SigNoz names releases that every upgrade has to stop at, because later ones depend on their
# migrations or breaking changes (https://signoz.io/upgrade-path/). `docker compose up -d` does
# not know them: it goes straight to the pinned version. So the start scripts ask here first and
# never change the version of existing data; scripts/windows/upgrade-signoz-stack.ps1 does that,
# from stop to stop.

Set-StrictMode -Version Latest

function Invoke-SignozDocker {
    # Output lines of a docker command that starts nothing; throws when docker is missing or the
    # command fails, so that "docker did not answer" is never read as "there is nothing here".
    # compose refuses even to list containers while SIGNOZ_JWT_SECRET is unset, so it gets a
    # placeholder for the time of this call.
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'docker was not found on PATH.' }
    $keyMissing = -not $env:SIGNOZ_JWT_SECRET
    if ($keyMissing) { $env:SIGNOZ_JWT_SECRET = 'unused' }
    try {
        $all = @(& docker @Arguments 2>&1)
        $code = $LASTEXITCODE
    } finally {
        if ($keyMissing) { Remove-Item -Path Env:SIGNOZ_JWT_SECRET }
    }
    if ($code -ne 0) {
        $said = @($all | ForEach-Object { [string]$_ }) -join ' '
        throw "docker $($Arguments -join ' ') failed (exit $code): $said"
    }
    $all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } |
        ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }
}

function ConvertTo-SignozVersion {
    # 'signoz/signoz:v0.138.0', 'v0.138.0' or '0.138.0' as a [version].
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    $match = [regex]::Match($Text.Trim(), '^(?:[^\s@]+:)?v?(\d+\.\d+\.\d+)$')
    if (-not $match.Success) { throw "Cannot read a SigNoz version from '$Text'." }
    [version]$match.Groups[1].Value
}

function Get-SignozUpgradePath {
    <#
    .SYNOPSIS
        The upgrade path of DELT/CONF/signoz-upgrade-path.json, versions as [version].
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $file = Join-Path $RepoRoot 'DELT/CONF/signoz-upgrade-path.json'
    $raw = Get-Content -LiteralPath $file -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    [pscustomobject]@{
        From          = ConvertTo-SignozVersion $raw.from
        FromCollector = ConvertTo-SignozVersion $raw.fromCollector
        Steps         = @($raw.steps | ForEach-Object {
                [pscustomobject]@{
                    SigNoz       = ConvertTo-SignozVersion $_.signoz
                    Collector    = ConvertTo-SignozVersion $_.collector
                    RequiredStop = [bool]$_.requiredStop
                    Guide        = [string]$_.guide
                    Before       = [string]$_.before
                    After        = [string]$_.after
                }
            })
    }
}

function Get-SignozPin {
    <#
    .SYNOPSIS
        The SigNoz and collector versions that a compose file pins.
    #>
    param([Parameter(Mandatory = $true)][string]$ComposeFile)
    $text = Get-Content -LiteralPath $ComposeFile -Raw -Encoding UTF8 -ErrorAction Stop
    $found = @{}
    foreach ($image in 'signoz', 'signoz-otel-collector') {
        $pattern = '(?m)^\s+image:\s*signoz/' + $image + ':(\S+)\s*$'
        $found[$image] = @([regex]::Matches($text, $pattern) | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        if ($found[$image].Count -ne 1) {
            throw "Expected one version of signoz/$image in $ComposeFile, found $($found[$image].Count)."
        }
    }
    [pscustomobject]@{
        SigNoz    = ConvertTo-SignozVersion $found['signoz'][0]
        Collector = ConvertTo-SignozVersion $found['signoz-otel-collector'][0]
    }
}

function Get-SignozMarkerPath {
    # Which version last ran, for the time after `docker compose down`. logs/ is gitignored.
    param([Parameter(Mandatory = $true)][string]$ComposeFile)
    Join-Path (Split-Path -Parent $ComposeFile) 'logs/signoz-last-version.txt'
}

function Get-SignozVolume {
    # The name of the signoz_data volume that compose would use here, if it exists. Compose goes by
    # the name; a volume restored by hand has no label. --no-interpolate keeps the signing key out.
    param([Parameter(Mandatory = $true)][string]$ComposeFile)
    $config = Invoke-SignozDocker @('compose', '-f', $ComposeFile, 'config', '--no-interpolate', '--format', 'json')
    $name = ($config -join "`n" | ConvertFrom-Json).volumes.signoz_data.name
    Invoke-SignozDocker @('volume', 'ls', '-q', '--filter', "name=$name") | Where-Object { $_ -eq $name }
}

function Get-SignozDataVersion {
    <#
    .SYNOPSIS
        The SigNoz version that last ran on this host's data, or nothing on a host without data.
    #>
    param([Parameter(Mandatory = $true)][string]$ComposeFile)
    $id = Invoke-SignozDocker @('compose', '-f', $ComposeFile, 'ps', '-a', '-q', 'signoz') | Select-Object -First 1
    if ($id) {
        $image = Invoke-SignozDocker @('inspect', '--format', '{{.Config.Image}}', $id) | Select-Object -First 1
        return ConvertTo-SignozVersion ([string]$image)
    }
    $volume = Get-SignozVolume -ComposeFile $ComposeFile
    if (-not $volume) { return }
    $marker = Get-SignozMarkerPath -ComposeFile $ComposeFile
    if (Test-Path -LiteralPath $marker) {
        return ConvertTo-SignozVersion ([string](Get-Content -LiteralPath $marker -TotalCount 1))
    }
    throw ("The volume $volume holds SigNoz data, but there is no signoz container, so the version that last " +
        "used it is unknown. Write that version into $marker (one line, for example 0.138.0) and start again.")
}

function Save-SignozDataVersion {
    <#
    .SYNOPSIS
        Remember the version that uses the data, for the time after `docker compose down`. Without
        -Version it is the one of the signoz container.
    #>
    param([Parameter(Mandatory = $true)][string]$ComposeFile, [version]$Version)
    $marker = Get-SignozMarkerPath -ComposeFile $ComposeFile
    if (-not $Version) { $Version = Get-SignozDataVersion -ComposeFile $ComposeFile }
    if (-not $Version) { return }
    New-Item -ItemType Directory -Path (Split-Path -Parent $marker) -Force | Out-Null
    Set-Content -LiteralPath $marker -Value ([string]$Version) -Encoding ASCII
}

function Get-SignozRefusal {
    <#
    .SYNOPSIS
        Why the pinned version must not simply start, or nothing when it may: on a host without
        data, or when that version is the one that last used the data.
    #>
    param(
        [version]$DataVersion,
        [Parameter(Mandatory = $true)][version]$Pin,
        [Parameter(Mandatory = $true)]$Path
    )
    if ($null -eq $DataVersion -or $DataVersion -eq $Pin) { return }
    $between = "SigNoz data on this host was last used by $DataVersion; docker-compose.yml pins $Pin."
    if ($DataVersion -gt $Pin) {
        return ("$between An older SigNoz cannot use newer data: update this checkout, or go back with " +
            'scripts/windows/upgrade-signoz-stack.ps1 -Restore <folder below backups/signoz-upgrade>.')
    }
    if ($DataVersion -lt $Path.From -or $Path.Steps[-1].SigNoz -ne $Pin) {
        return ("$between DELT/CONF/signoz-upgrade-path.json goes from $($Path.From) to $($Path.Steps[-1].SigNoz). " +
            'Ask https://signoz.io/upgrade-path/ for the missing stops and add them there first.')
    }
    $next = $Path.Steps | Where-Object { $_.SigNoz -gt $DataVersion } | Select-Object -First 1
    "$between The next version on the way is $($next.SigNoz). See the way with: pwsh -File scripts/windows/upgrade-signoz-stack.ps1"
}

function Confirm-SignozStart {
    <#
    .SYNOPSIS
        Throw when starting the pinned SigNoz would change the version of existing data. Otherwise
        note that version: from this start on, the data belongs to it.
    #>
    param([Parameter(Mandatory = $true)][string]$ComposeFile)
    $pin = (Get-SignozPin -ComposeFile $ComposeFile).SigNoz
    $refusal = Get-SignozRefusal -DataVersion (Get-SignozDataVersion -ComposeFile $ComposeFile) -Pin $pin `
        -Path (Get-SignozUpgradePath -RepoRoot (Split-Path -Parent $ComposeFile))
    if ($refusal) { throw $refusal }
    Save-SignozDataVersion -ComposeFile $ComposeFile -Version $pin
}

Export-ModuleMember -Function Get-SignozUpgradePath, Get-SignozPin, Get-SignozDataVersion, Save-SignozDataVersion,
    Get-SignozRefusal, Confirm-SignozStart, Invoke-SignozDocker, ConvertTo-SignozVersion
