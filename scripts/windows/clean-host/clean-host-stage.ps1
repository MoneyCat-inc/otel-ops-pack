<#
.SYNOPSIS
  Guest-side stages of the clean-host E2E drill, one per numbered launcher.

.DESCRIPTION
  Started by 1-NETWORK.cmd, 2-PHASE0.cmd, 3-GATE.cmd and 4-RESULT.cmd, which
  push-clean-host-drill.ps1 copies into the guest next to this file. Each stage
  checks what it needs first and stops with one plain line when it is missing,
  so the operator types nothing in the guest.

  ASCII-only. Runs under Windows PowerShell 5.1 (PowerShell 7 exists on the
  guest only after Phase 0). Runbook: docs/runbooks/clean-host-e2e.md

.PARAMETER Stage
  network | phase0 | gate | result

.PARAMETER DrillRoot
  Folder holding drill-config.json, phase0\ and gate\. Default: this folder.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('network', 'phase0', 'gate', 'result')]
    [string]$Stage,
    [string]$DrillRoot = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
$RepoPath = 'C:\otel'
$DonePath = 'C:\Phase0\DONE.json'

function Write-Line([string]$Message, [string]$Color = 'Gray') {
    Write-Host $Message -ForegroundColor $Color
}

function Exit-Stage([string]$Message, [int]$Code = 1) {
    Write-Host ''
    if ($Code -eq 0) {
        Write-Host "OK: $Message" -ForegroundColor Green
    } else {
        Write-Host "STOP: $Message" -ForegroundColor Red
    }
    exit $Code
}

function Get-DrillConfig {
    $path = Join-Path $DrillRoot 'drill-config.json'
    if (-not (Test-Path $path)) {
        Exit-Stage "drill-config.json is missing in $DrillRoot. Run push-clean-host-drill.ps1 on the host again."
    }
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}

function Test-Outbound {
    # Name lookup plus a TCP connection: both must work for winget, the MSI download and docker pull.
    try {
        [void][System.Net.Dns]::GetHostAddresses('github.com')
    } catch {
        return $false
    }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $pending = $client.BeginConnect('github.com', 443, $null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne(5000)) { return $false }
        $client.EndConnect($pending)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function ConvertTo-SubnetMask([int]$PrefixLength) {
    $bits = ('1' * $PrefixLength).PadRight(32, '0')
    return ((0..3 | ForEach-Object { [Convert]::ToInt32($bits.Substring($_ * 8, 8), 2) }) -join '.')
}

function Resolve-Tool([string]$Name, [string]$Fallback) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if (Test-Path $Fallback) { return $Fallback }
    return $null
}

function Get-Phase0Done([string]$Pin) {
    # Returns the parsed DONE.json, or stops when Phase 0 did not install the pinned collector.
    if (-not (Test-Path $DonePath)) {
        Exit-Stage "$DonePath is missing. Run 2-PHASE0.cmd first."
    }
    $done = Get-Content -LiteralPath $DonePath -Raw | ConvertFrom-Json
    if ([string]$done.collector_version -ne $Pin) {
        Exit-Stage "Phase 0 installed collector $($done.collector_version), the pin is $Pin. Run 2-PHASE0.cmd (not an older copy of the script)."
    }
    if ([string]$done.version_output -notmatch [regex]::Escape($Pin)) {
        Exit-Stage "The installed collector reports '$($done.version_output)', the pin is $Pin. Run 2-PHASE0.cmd again."
    }
    return $done
}

function Test-DockerUp([string]$Docker) {
    # Windows PowerShell turns native stderr into errors when it is redirected; keep that local.
    $ErrorActionPreference = 'Continue'
    & $Docker info *> $null
    return ($LASTEXITCODE -eq 0)
}

# ---------------------------------------------------------------------------

function Invoke-NetworkStage($Config) {
    Write-Line '=== 1/4 Network ===' 'Cyan'
    if (Test-Outbound) { Exit-Stage 'github.com resolves and answers on 443. Nothing changed. Next: 2-PHASE0.cmd' 0 }

    $nic = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
    if (-not $nic) { Exit-Stage 'No network adapter is up in this guest. Check the VM is connected to the Default Switch.' }

    $mask = ConvertTo-SubnetMask ([int]$Config.prefix_length)
    Write-Line "No way out. Setting a fixed address on '$($nic.Name)': $($Config.guest_address) mask $mask gateway $($Config.gateway)" 'Yellow'
    & netsh interface ip set address $nic.Name static $Config.guest_address $mask $Config.gateway | Out-Host

    foreach ($dns in @([string]$Config.gateway, '1.1.1.1')) {
        Write-Line "Trying DNS server $dns ..."
        & netsh interface ip set dns $nic.Name static $dns | Out-Host
        & ipconfig /flushdns | Out-Null
        Start-Sleep -Seconds 4
        if (Test-Outbound) { Exit-Stage "Network is up with a fixed address (DNS $dns). Next: 2-PHASE0.cmd" 0 }
    }
    Exit-Stage "Still no way out with the fixed address. The host's Default Switch is not routing; that is a host-side repair."
}

function Invoke-Phase0Stage($Config) {
    Write-Line '=== 2/4 Phase 0 (outside the gate clock) ===' 'Cyan'
    if (-not (Test-Outbound)) { Exit-Stage 'No network. Run 1-NETWORK.cmd first.' }

    $setup = Join-Path $DrillRoot 'phase0\phase0-setup.ps1'
    $pinFile = Join-Path $DrillRoot 'phase0\collector-version.txt'
    if (-not (Test-Path $setup) -or -not (Test-Path $pinFile)) {
        Exit-Stage "phase0-setup.ps1 or collector-version.txt is missing under $DrillRoot\phase0."
    }
    $pin = (Get-Content -LiteralPath $pinFile -Raw).Trim()
    if ($pin -ne [string]$Config.collector_version) {
        Exit-Stage "collector-version.txt says $pin, drill-config.json says $($Config.collector_version). Push the drill files again."
    }

    # Docker Desktop needs this Windows feature; a guest restored from an early checkpoint lacks it.
    $needRestart = $false
    $feature = Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform
    if ($feature.State -ne 'Enabled') {
        Write-Line 'Enabling the Virtual Machine Platform feature (Docker needs it) ...' 'Yellow'
        Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -NoRestart | Out-Null
        $needRestart = $true
    }

    $began = (Get-Date).ToUniversalTime()
    Write-Line "Running $setup (collector pin $pin) ..."
    $proc = Start-Process -FilePath 'powershell.exe' -Wait -PassThru -NoNewWindow -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $setup)
    )
    if ($proc.ExitCode -ne 0) { Exit-Stage "Phase 0 ended with exit code $($proc.ExitCode). Its log is C:\Phase0\phase0.log" }

    $done = Get-Phase0Done $pin
    $completed = $done.completed_utc
    if ($completed -is [string]) {
        $completed = [datetime]::Parse($completed, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
    }
    if ($completed.ToUniversalTime() -lt $began) {
        Exit-Stage "$DonePath is older than this run. Phase 0 did not write it; see C:\Phase0\phase0.log"
    }
    Write-Line "Phase 0 done: collector $($done.collector_version), service $($done.service_status)/$($done.service_start_type)." 'Green'

    if ($needRestart) {
        Write-Line ''
        Write-Line 'Windows must restart once before Docker can start.' 'Yellow'
        [void](Read-Host 'Press Enter to restart now. After logging in again, run 3-GATE.cmd')
        Restart-Computer -Force
        exit 0
    }
    Exit-Stage 'Next: 3-GATE.cmd' 0
}

function Invoke-GateStage($Config) {
    Write-Line '=== 3/4 Gate clock ===' 'Cyan'
    [void](Get-Phase0Done ([string]$Config.collector_version))

    if (Test-Path $RepoPath) {
        Exit-Stage "$RepoPath already exists: this guest has already run the gate. Restore the checkpoint on the host before another run."
    }
    $wrapper = Join-Path $DrillRoot 'gate\scripts\windows\invoke-clean-host-e2e.ps1'
    if (-not (Test-Path $wrapper)) { Exit-Stage "The gate wrapper is missing: $wrapper" }

    $pwsh = Resolve-Tool 'pwsh' (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe')
    if (-not $pwsh) { Exit-Stage 'PowerShell 7 (pwsh) is not installed. Run 2-PHASE0.cmd first.' }
    $docker = Resolve-Tool 'docker' (Join-Path $env:ProgramFiles 'Docker\Docker\resources\bin\docker.exe')
    if (-not $docker) { Exit-Stage 'Docker is not installed. Run 2-PHASE0.cmd first.' }

    if (-not (Test-DockerUp $docker)) {
        $desktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
        if (-not (Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue) -and (Test-Path $desktop)) {
            Write-Line 'Starting Docker Desktop ...' 'Yellow'
            Start-Process -FilePath $desktop
        }
        Write-Line 'Waiting up to 5 minutes for the Docker engine. Accept its terms if it asks; skip any update.'
        $deadline = (Get-Date).AddMinutes(5)
        while (-not (Test-DockerUp $docker)) {
            if ((Get-Date) -gt $deadline) {
                Exit-Stage 'The Docker engine did not answer within 5 minutes. Look at the Docker Desktop window, then run 3-GATE.cmd again. The clock has not started.'
            }
            Start-Sleep -Seconds 10
        }
    }
    Write-Line 'Docker engine answers.' 'Green'
    Write-Line ''
    Write-Line 'The clock starts now. Do NOT press Ctrl+C or close this window until RESULT is printed.' 'Yellow'

    & $pwsh -NoProfile -File $wrapper -RunId ([string]$Config.run_id) -SkipBosscatLog
    $code = $LASTEXITCODE
    $meaning = switch ($code) {
        0 { 'GREEN' }
        1 { 'RED: verify or a critical step failed' }
        2 { 'RED: the clock passed its limit' }
        10 { 'CONTAMINATED: the guest was not clean, the clock never started' }
        default { 'unexpected exit code' }
    }
    Write-Line ''
    Write-Line "Gate wrapper exit code $code = $meaning. Next: 4-RESULT.cmd" $(if ($code -eq 0) { 'Green' } else { 'Red' })
    exit $code
}

function Invoke-ResultStage($Config) {
    Write-Line '=== 4/4 Result (send a screenshot of this window) ===' 'Cyan'
    $artifacts = Join-Path $RepoPath 'artifacts'
    $file = $null
    if (Test-Path $artifacts) {
        $file = Get-ChildItem -Path $artifacts -Filter 'clean-host-e2e-*.json' | Sort-Object LastWriteTime | Select-Object -Last 1
    }
    if (-not $file) { Exit-Stage "No timing JSON under $artifacts. Run 3-GATE.cmd first." }

    $t = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
    $git = Resolve-Tool 'git' (Join-Path $env:ProgramFiles 'Git\cmd\git.exe')
    $head = if ($git) { (& $git -C $RepoPath rev-parse --short=8 HEAD | Out-String).Trim() } else { 'git not found' }
    $exe = Join-Path $env:ProgramFiles 'OpenTelemetry Collector\otelcol-contrib.exe'
    $collector = if (Test-Path $exe) { (& $exe --version | Out-String).Trim() } else { 'collector exe not found' }
    $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLower()

    Write-Line "file       $($file.FullName)"
    Write-Line "sha256     $hash"
    Write-Line "run_id     $($t.run_id)   (expected $($Config.run_id))"
    Write-Line "status     $($t.status)   verify_exit $($t.verify_exit)" $(if ($t.status -eq 'GREEN') { 'Green' } else { 'Red' })
    Write-Line "clock      $($t.gate_clock_minutes) min of $($t.target_minutes)"
    Write-Line "start/stop $($t.gate_clock_start_utc)  /  $($t.gate_clock_stop_utc)"
    Write-Line "head       $head   (cloned commit; drill files came from $($Config.source_head))"
    Write-Line "collector  $collector   (pin $($Config.collector_version))"
    Write-Line "checkpoint clean=$($t.phase0_checkpoint.contamination_checks_passed) docker=$($t.phase0_checkpoint.docker_ok) collector=$($t.phase0_checkpoint.collector_state) ports_free=$($t.phase0_checkpoint.ports_free)"
    Write-Line 'steps      name / minutes / exit'
    foreach ($s in $t.steps) {
        Write-Line ('           {0,-32} {1,6}  {2}' -f $s.name, $s.minutes, $s.exit_code) $(if ($s.exit_code -eq 0) { 'Gray' } else { 'Red' })
    }
    exit 0
}

# ---------------------------------------------------------------------------

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Exit-Stage 'This stage must run elevated. Start it through its numbered .cmd file and accept the prompt.'
}

$config = Get-DrillConfig
switch ($Stage) {
    'network' { Invoke-NetworkStage $config }
    'phase0'  { Invoke-Phase0Stage $config }
    'gate'    { Invoke-GateStage $config }
    'result'  { Invoke-ResultStage $config }
}
