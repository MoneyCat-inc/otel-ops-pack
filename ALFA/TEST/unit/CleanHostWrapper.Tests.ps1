#Requires -Module Pester

# Runs the gate clock of scripts/windows/invoke-clean-host-e2e.ps1 (the function Invoke-GateClock, taken from the
# script's own text) against a made-up repository whose step scripts exit with chosen codes. No Docker, no SigNoz, no
# collector, no elevation: the two commands of the step enable-collector-service are replaced by stubs, and the test
# fails if the real ones could have run.
#
#   pwsh -NoProfile -Command "Invoke-Pester -Path ALFA/TEST/unit/CleanHostWrapper.Tests.ps1 -Output Detailed"

Describe 'Clean-host gate wrapper: the gate clock' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\helpers\RepoRoot.ps1')
        $script:Wrapper = Join-Path (Get-OtelRepoRoot) 'scripts\windows\invoke-clean-host-e2e.ps1'
        $script:Pwsh = (Get-Process -Id $PID).Path

        # A made-up repository with the seven scripts the gate clock calls. Each prints two lines (so that a step has
        # output, as the real ones have) and exits with the code named in the environment, 0 when none is named.
        $script:Origin = Join-Path $TestDrive 'origin'
        $stubs = [ordered]@{
            'start-signoz'                = 'start-signoz.ps1'
            'preflight'                   = 'scripts\preflight-health-check.ps1'
            'install-or-repair-collector' = 'scripts\windows\install-or-repair-otel-collector.ps1'
            'health-check'                = 'scripts\windows\health-check-collector-config.ps1'
            'quick-monitor'               = 'scripts\quick-monitor.ps1'
            'canary-test'                 = 'canary-test.ps1'
            'verify-pipeline'             = 'BRAV\SCPT\verify-pipeline.ps1'
        }
        foreach ($name in $stubs.Keys) {
            $path = Join-Path $script:Origin $stubs[$name]
            New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
            $var = 'STUB_EXIT_' + ($name -replace '-', '_')
            @(
                "Write-Output 'stub $name line 1'"
                "Write-Output 'stub $name line 2'"
                "Add-Content -Path `$env:STUB_CALLS -Value '$name'"
                "`$code = [int]([Environment]::GetEnvironmentVariable('$var')); exit `$code"
            ) | Set-Content -Path $path -Encoding utf8
        }
        # The stub of canary-test.ps1 has the switch of the real one. With STUB_CANARY_SEND_FAILS set it prints a
        # [WARN] line and exits 2 only under -FailOnSendError, 0 without it: a run that then stops shows that the
        # wrapper passed the switch.
        @(
            'param([switch]$FailOnSendError)'
            "Write-Output 'stub canary-test line 1'"
            "Write-Output 'stub canary-test line 2'"
            "Add-Content -Path `$env:STUB_CALLS -Value 'canary-test'"
            "if (`$env:STUB_CANARY_SEND_FAILS) { Write-Output '[WARN] stub: send failed'; if (`$FailOnSendError) { exit 2 }; exit 0 }"
            "`$code = [int]([Environment]::GetEnvironmentVariable('STUB_EXIT_canary_test')); exit `$code"
        ) | Set-Content -Path (Join-Path $script:Origin 'canary-test.ps1') -Encoding utf8
        Set-Content -Path (Join-Path $script:Origin 'config.yaml') -Value 'stub: true' -Encoding utf8
        git -C $script:Origin init --quiet 2>&1 | Out-Null
        git -C $script:Origin add -A 2>&1 | Out-Null
        git -C $script:Origin -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'stub repository' 2>&1 | Out-Null
        $script:OriginHead = (git -C $script:Origin rev-parse --short HEAD).Trim()

        # The driver: the wrapper's own settings and its own functions, then one call of the gate clock.
        $script:Driver = Join-Path $TestDrive 'driver.ps1'
        @'
param([string]$Wrapper, [string]$RepoUrl, [string]$RepoPath, [int]$MaxMinutes, [string]$ResultPath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
function Set-Service { Add-Content -Path $env:STUB_CALLS -Value 'Set-Service (stub)' }
function sc.exe { Add-Content -Path $env:STUB_CALLS -Value 'sc.exe (stub)'; $global:LASTEXITCODE = 0 }
if ((Get-Command Set-Service).CommandType -ne 'Function' -or (Get-Command sc.exe).CommandType -ne 'Function') { throw 'the stubs do not shadow the real commands' }
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Wrapper, [ref]$null, [ref]$null)
foreach ($name in 'Write-Step', 'Invoke-GateClock') {
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $false)
    if (-not $fn) { throw "the wrapper has no function $name" }
    . ([scriptblock]::Create($fn.Extent.Text))
}
$start = Get-Location
$res = Invoke-GateClock -Phase0Result @{}
Set-Location $start
[ordered]@{
    result_type  = $res.GetType().Name
    status       = $res.Status
    failed       = $res.Failed
    head_sha     = $res.HeadSha
    abort_reason = $res.AbortReason
    verify_exit  = $res.VerifyExit
    steps        = @($res.Steps | ForEach-Object { [ordered]@{ name = $_.name; exit_code = $_.exit_code } })
} | ConvertTo-Json -Depth 5 | Set-Content -Path $ResultPath -Encoding utf8
'@ | Set-Content -Path $script:Driver -Encoding utf8

        $script:Run = 0
        function script:Invoke-Clock {
            param([hashtable]$Exit = @{}, [int]$MaxMinutes = 30, [hashtable]$Env = @{})
            $script:Run++
            $work = Join-Path $TestDrive "run$($script:Run)"
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            $calls = Join-Path $work 'calls.txt'
            $result = Join-Path $work 'result.json'
            $old = @{}
            $set = @{ STUB_CALLS = $calls }
            foreach ($k in $Exit.Keys) { $set['STUB_EXIT_' + ($k -replace '-', '_')] = [string]$Exit[$k] }
            foreach ($k in $Env.Keys) { $set[$k] = [string]$Env[$k] }
            foreach ($k in $set.Keys) { $old[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $set[$k]) }
            try {
                $out = & $script:Pwsh -NoProfile -File $script:Driver -Wrapper $script:Wrapper -RepoUrl $script:Origin `
                    -RepoPath (Join-Path $work 'clone') -MaxMinutes $MaxMinutes -ResultPath $result 2>&1
            } finally {
                foreach ($k in $set.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) }
            }
            if (-not (Test-Path $result)) { throw "the driver wrote no result: $($out -join "`n")" }
            $r = Get-Content $result -Raw | ConvertFrom-Json
            [pscustomobject]@{
                Result = $r
                Steps  = @($r.steps | ForEach-Object { $_.name })
                Calls  = if (Test-Path $calls) { @(Get-Content $calls) } else { @() }
                Output = ($out | Out-String)
            }
        }

        $script:AllSteps = @('git-clone', 'start-signoz', 'preflight', 'enable-collector-service', 'install-or-repair-collector',
            'health-check-collector-config', 'quick-monitor', 'canary-test', 'verify-pipeline')
    }

    Context 'every step exits 0' {
        BeforeAll { $script:Green = Invoke-Clock }

        It 'runs all nine steps in order and is GREEN' {
            $script:Green.Steps | Should -Be $script:AllSteps
            $script:Green.Result.status | Should -Be 'GREEN'
            $script:Green.Result.failed | Should -BeFalse
        }
        It 'records the head of the clone in head_sha' {
            $script:Green.Result.head_sha | Should -Be $script:OriginHead
        }
        It 'raises no error at the checks between the steps' {
            $script:Green.Output | Should -Not -Match 'PropertyNotFound|cannot be found on this object'
        }
        It 'ran the stubs of the service commands, never the real ones' {
            $script:Green.Calls | Should -Contain 'Set-Service (stub)'
            $script:Green.Calls | Should -Contain 'sc.exe (stub)'
        }
        It 'still shows the output of the steps' {
            $script:Green.Output | Should -Match 'stub verify-pipeline line 2'
        }
    }

    Context 'a step that must stop the run fails' {
        It 'stops after <failing> and is RED' -ForEach @(
            @{ failing = 'install-or-repair-collector'; step = 'install-or-repair-collector'; notRun = @('health-check', 'quick-monitor', 'canary-test', 'verify-pipeline') }
            @{ failing = 'health-check'; step = 'health-check-collector-config'; notRun = @('quick-monitor', 'canary-test', 'verify-pipeline') }
            @{ failing = 'canary-test'; step = 'canary-test'; notRun = @('verify-pipeline') }
        ) {
            $r = Invoke-Clock -Exit @{ $failing = 5 }
            $r.Result.status | Should -Be 'RED'
            $r.Result.failed | Should -BeTrue
            $r.Steps[-1] | Should -Be $step
            ($r.Result.steps | Where-Object { $_.name -eq $step }).exit_code | Should -Not -Be 0
            foreach ($n in $notRun) { $r.Calls | Should -Not -Contain $n }
        }
        It 'keeps the exit code of canary-test itself in the record' {
            $r = Invoke-Clock -Exit @{ 'canary-test' = 5 }
            ($r.Result.steps | Where-Object { $_.name -eq 'canary-test' }).exit_code | Should -Be 5
        }
        It 'passes -FailOnSendError: a canary-test whose send failed stops the run with exit code 2' {
            $r = Invoke-Clock -Env @{ STUB_CANARY_SEND_FAILS = '1' }
            $r.Output | Should -Match '\[WARN\] stub: send failed'
            ($r.Result.steps | Where-Object { $_.name -eq 'canary-test' }).exit_code | Should -Be 2
            $r.Steps[-1] | Should -Be 'canary-test'
            $r.Calls | Should -Not -Contain 'verify-pipeline'
            $r.Result.status | Should -Be 'RED'
        }
        It 'is RED when verify-pipeline fails' {
            $r = Invoke-Clock -Exit @{ 'verify-pipeline' = 7 }
            $r.Result.status | Should -Be 'RED'
            $r.Result.verify_exit | Should -Not -Be 0
            $r.Steps | Should -Be $script:AllSteps
        }
        It 'is RED when the clone fails, and runs no further step' {
            $script:Run++
            $work = Join-Path $TestDrive "run$($script:Run)"
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            $result = Join-Path $work 'result.json'
            $env:STUB_CALLS = Join-Path $work 'calls.txt'
            try {
                & $script:Pwsh -NoProfile -File $script:Driver -Wrapper $script:Wrapper -RepoUrl (Join-Path $TestDrive 'no-such-repository') `
                    -RepoPath (Join-Path $work 'clone') -MaxMinutes 30 -ResultPath $result 2>&1 | Out-Null
            } finally { $env:STUB_CALLS = $null }
            $r = Get-Content $result -Raw | ConvertFrom-Json
            $r.status | Should -Be 'RED'
            @($r.steps | ForEach-Object { $_.name }) | Should -Be @('git-clone')
            Test-Path (Join-Path $work 'calls.txt') | Should -BeFalse
        }
    }

    Context 'a step whose exit code is recorded but does not stop the run (the wrapper''s design since #472)' {
        It 'goes on after <failing> exits 3 and records the code' -ForEach @(
            @{ failing = 'start-signoz' }, @{ failing = 'preflight' }, @{ failing = 'quick-monitor' }
        ) {
            $r = Invoke-Clock -Exit @{ $failing = 3 }
            $r.Steps | Should -Be $script:AllSteps
            ($r.Result.steps | Where-Object { $_.name -eq $failing }).exit_code | Should -Be 3
            $r.Result.status | Should -Be 'GREEN'
        }
    }

    Context 'the clock is used up' {
        It 'runs no step, names the reason and is RED' {
            $r = Invoke-Clock -MaxMinutes 0
            $r.Steps.Count | Should -Be 0
            $r.Calls.Count | Should -Be 0
            $r.Result.abort_reason | Should -Match 'Clock exceeded 0 min'
            $r.Result.status | Should -Be 'RED'
        }
    }
}
