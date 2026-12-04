#Requires -Module Pester

# Runs canary-test.ps1 itself (the repository's file, unchanged) from a made-up folder, with and without its switch
# -FailOnSendError, against ports where nothing listens and against a listener of this test's own.
#
# What stands in for the real surroundings, so that the host is not touched:
#   - BRAV\SCPT\progress-indicators.ps1 and BRAV\SCPT\lib\OtelPorts.psm1 are stubs (no spinner jobs; the ports are
#     this test's own, not those of config/ports.json).
#   - New-EventLog and Write-EventLog are functions of the driver that write nothing.
#   - The script's log file C:\logs\canary-test.log IS written (one line per run), as the script does on every run;
#     the test does not redirect it, because the script has no parameter for it.
#
#   pwsh -NoProfile -Command "Invoke-Pester -Path ALFA/TEST/unit/CanaryFailOnSendError.Tests.ps1 -Output Detailed"

Describe 'canary-test.ps1: the switch -FailOnSendError' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\helpers\RepoRoot.ps1')
        $script:Pwsh = (Get-Process -Id $PID).Path
        $script:Root = Join-Path $TestDrive 'canary'
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'BRAV\SCPT\lib') -Force | Out-Null
        Copy-Item (Join-Path (Get-OtelRepoRoot) 'canary-test.ps1') (Join-Path $script:Root 'canary-test.ps1')

        @(
            'function Start-SpinnerJob { param([string]$Message, [int]$UpdateIntervalMs) $null }'
            'function Stop-SpinnerJob { param($Job) }'
        ) | Set-Content -Path (Join-Path $script:Root 'BRAV\SCPT\progress-indicators.ps1') -Encoding utf8
        @(
            'function Get-OtelPorts { [pscustomobject]@{ IngestHttp = [int]$env:CANARY_TEST_PORT_A; SignozOtlpHttp = [int]$env:CANARY_TEST_PORT_B } }'
            'function Get-OtelIngestHttpBase { param([string]$HostName, $Ports) "http://${HostName}:$($Ports.IngestHttp)" }'
            'Export-ModuleMember -Function Get-OtelPorts, Get-OtelIngestHttpBase'
        ) | Set-Content -Path (Join-Path $script:Root 'BRAV\SCPT\lib\OtelPorts.psm1') -Encoding utf8

        # The driver: stubs for the two Event Log commands, then the script, then the script's exit code.
        $script:Driver = Join-Path $TestDrive 'canary-driver.ps1'
        @'
param([string]$Root, [switch]$WithSwitch)
function New-EventLog { }
function Write-EventLog { }
if ((Get-Command New-EventLog).CommandType -ne 'Function' -or (Get-Command Write-EventLog).CommandType -ne 'Function') { throw 'the stubs do not shadow the real commands' }
Set-Location $Root
$global:LASTEXITCODE = 0
if ($WithSwitch) { & .\canary-test.ps1 -FailOnSendError } else { & .\canary-test.ps1 }
exit $LASTEXITCODE
'@ | Set-Content -Path $script:Driver -Encoding utf8

        function script:Get-FreePort {
            $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p
        }

        function script:Invoke-Canary {
            param([int]$PortA, [int]$PortB, [switch]$WithSwitch)
            $env:CANARY_TEST_PORT_A = $PortA
            $env:CANARY_TEST_PORT_B = $PortB
            try {
                $a = @('-NoProfile', '-File', $script:Driver, '-Root', $script:Root)
                if ($WithSwitch) { $a += '-WithSwitch' }
                $out = & $script:Pwsh @a 2>&1
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
            } finally {
                $env:CANARY_TEST_PORT_A = $null
                $env:CANARY_TEST_PORT_B = $null
            }
        }

        $script:DeadA = Get-FreePort
        $script:DeadB = Get-FreePort
    }

    Context 'nothing listens on either endpoint' {
        It 'without the switch: warns for both sends and exits 0' {
            $r = Invoke-Canary -PortA $script:DeadA -PortB $script:DeadB
            $r.Output | Should -Match '\[WARN\] Failed to send OTLP trace'
            $r.Output | Should -Match '\[WARN\] Failed to send OTLP log'
            $r.Output | Should -Not -Match '\[FAIL\]'
            $r.ExitCode | Should -Be 0
        }
        It 'with the switch: warns for both sends, names them and exits 2' {
            $r = Invoke-Canary -PortA $script:DeadA -PortB $script:DeadB -WithSwitch
            $r.Output | Should -Match '\[WARN\] Failed to send OTLP trace'
            $r.Output | Should -Match '\[WARN\] Failed to send OTLP log'
            $r.Output | Should -Match '\[FAIL\] OTLP send failed for: trace, log'
            $r.ExitCode | Should -Be 2
        }
    }

    Context 'a listener answers on the second endpoint' {
        BeforeAll {
            $script:LivePort = Get-FreePort
            $script:Listener = [System.Net.HttpListener]::new()
            $script:Listener.Prefixes.Add("http://localhost:$($script:LivePort)/")
            $script:Listener.Start()
            # Answers 200 to every request until the listener is stopped; counts the paths it saw.
            $script:Seen = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
            $script:Server = Start-ThreadJob -ArgumentList $script:Listener, $script:Seen -ScriptBlock {
                param($listener, $seen)
                while ($listener.IsListening) {
                    try { $ctx = $listener.GetContext() } catch { break }
                    $seen.Enqueue($ctx.Request.HttpMethod + ' ' + $ctx.Request.Url.AbsolutePath)
                    $ctx.Response.StatusCode = 200
                    $ctx.Response.Close()
                }
            }
        }
        AfterAll {
            $script:Listener.Stop()
            $script:Listener.Close()
            $script:Server | Wait-Job -Timeout 10 | Out-Null
            $script:Server | Remove-Job -Force
        }

        It 'with the switch: both sends arrive, no warning for them, exit 0' {
            $r = Invoke-Canary -PortA $script:DeadA -PortB $script:LivePort -WithSwitch
            $r.Output | Should -Match '\[OK\] Sent OTLP trace'
            $r.Output | Should -Match '\[OK\] Sent OTLP log'
            $r.Output | Should -Not -Match 'Failed to send OTLP'
            $r.ExitCode | Should -Be 0
            @($script:Seen.ToArray()) | Should -Contain 'POST /v1/traces'
            @($script:Seen.ToArray()) | Should -Contain 'POST /v1/logs'
        }
    }
}
