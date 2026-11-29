<#
.SYNOPSIS
  Host side of the clean-host E2E drill: copy the drill files and the numbered
  launchers into the running guest, so nothing has to be typed there.

.DESCRIPTION
  Run on the Hyper-V host from a checkout of main, AFTER the clean checkpoint
  was restored and the VM started (both stay explicit operator steps; this
  script restores, starts and stops nothing). It copies with Copy-VMFile
  (Guest Service Interface), so it needs no guest password. It also writes
  drill-config.json: the run id, the collector pin and the address the guest
  should take if the Default Switch hands out no lease.

  In the guest, the operator then starts C:\drill\1-NETWORK.cmd, 2-PHASE0.cmd,
  3-GATE.cmd and 4-RESULT.cmd in that order. Runbook: docs/runbooks/clean-host-e2e.md

.PARAMETER VMName
  Default: clean-host-e2e

.PARAMETER RunId
  Default: clean-host-e2e-<yyyyMMdd> (local date, as the gate wrapper stamps its file).

.PARAMETER GuestRoot
  Default: C:\drill

.PARAMETER SwitchAlias
  Host adapter of the VM's switch. Default: vEthernet (Default Switch)
#>
[CmdletBinding()]
param(
    [string]$VMName = 'clean-host-e2e',
    [string]$RunId = '',
    [string]$GuestRoot = 'C:\drill',
    [string]$SwitchAlias = 'vEthernet (Default Switch)'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
if (-not $RunId) { $RunId = 'clean-host-e2e-' + (Get-Date -Format 'yyyyMMdd') }

$vm = Get-VM -Name $VMName
if ($vm.State -ne 'Running') {
    throw "VM '$VMName' is $($vm.State). Restore the clean checkpoint and start it first."
}
$guestService = Get-VMIntegrationService -VMName $VMName -Name 'Guest Service Interface'
if (-not $guestService.Enabled) {
    throw "Guest Service Interface is disabled on '$VMName'; Copy-VMFile cannot reach the guest."
}

# Source path in the repo -> path below $GuestRoot in the guest.
$files = [ordered]@{
    'scripts\windows\clean-host\1-NETWORK.cmd'           = '1-NETWORK.cmd'
    'scripts\windows\clean-host\2-PHASE0.cmd'            = '2-PHASE0.cmd'
    'scripts\windows\clean-host\3-GATE.cmd'              = '3-GATE.cmd'
    'scripts\windows\clean-host\4-RESULT.cmd'            = '4-RESULT.cmd'
    'scripts\windows\clean-host\clean-host-stage.ps1'    = 'clean-host-stage.ps1'
    'scripts\windows\phase0-setup.ps1'                   = 'phase0\phase0-setup.ps1'
    'scripts\windows\collector-version.txt'              = 'phase0\collector-version.txt'
    'scripts\windows\invoke-clean-host-e2e.ps1'          = 'gate\scripts\windows\invoke-clean-host-e2e.ps1'
    'BRAV\SCPT\lib\OtelPorts.psm1'                       = 'gate\BRAV\SCPT\lib\OtelPorts.psm1'
    'DELT\CONF\otel-ports.json'                          = 'gate\DELT\CONF\otel-ports.json'
}
foreach ($source in $files.Keys) {
    if (-not (Test-Path (Join-Path $repo $source))) { throw "Missing in the checkout: $source" }
}

$pin = (Get-Content -LiteralPath (Join-Path $repo 'scripts\windows\collector-version.txt') -Raw).Trim()
$head = (& git -C $repo rev-parse --short=8 HEAD | Out-String).Trim()
$dirty = @(& git -C $repo status --porcelain -- @($files.Keys | ForEach-Object { $_ -replace '\\', '/' }))
if ($dirty.Count -gt 0) {
    Write-Warning "These drill files differ from commit ${head}: $($dirty -join '; ')"
    $head = "$head+local-changes"
}

$hostAddress = Get-NetIPAddress -InterfaceAlias $SwitchAlias -AddressFamily IPv4 | Select-Object -First 1
$gateway = $hostAddress.IPAddress
$octets = $gateway.Split('.')
$guestAddress = '{0}.{1}.{2}.50' -f $octets[0], $octets[1], $octets[2]

$config = [ordered]@{
    run_id            = $RunId
    collector_version = $pin
    gateway           = $gateway
    guest_address     = $guestAddress
    prefix_length     = [int]$hostAddress.PrefixLength
    source_head       = $head
    staged_utc        = (Get-Date).ToUniversalTime().ToString('o')
}
$configFile = Join-Path ([System.IO.Path]::GetTempPath()) ("drill-config-{0}.json" -f [guid]::NewGuid().ToString('N'))
$config | ConvertTo-Json | Set-Content -LiteralPath $configFile -Encoding ascii

try {
    foreach ($source in $files.Keys) {
        $target = Join-Path $GuestRoot $files[$source]
        Copy-VMFile -Name $VMName -SourcePath (Join-Path $repo $source) -DestinationPath $target -FileSource Host -CreateFullPath -Force
        Write-Host "copied  $target"
    }
    $target = Join-Path $GuestRoot 'drill-config.json'
    Copy-VMFile -Name $VMName -SourcePath $configFile -DestinationPath $target -FileSource Host -CreateFullPath -Force
    Write-Host "copied  $target"
} finally {
    Remove-Item -LiteralPath $configFile -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Run id $RunId, collector pin $pin, drill files from $head." -ForegroundColor Green
Write-Host "Fallback guest address $guestAddress/$($config.prefix_length), gateway $gateway."
Write-Host "In the guest, open $GuestRoot and start 1-NETWORK.cmd, 2-PHASE0.cmd, 3-GATE.cmd, 4-RESULT.cmd in that order."
