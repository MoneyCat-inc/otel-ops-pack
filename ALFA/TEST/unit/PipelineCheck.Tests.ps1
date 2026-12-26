#Requires -Module Pester

# Runs the pipeline check, BRAV/SCPT/verify-pipeline.ps1, and the two scripts it starts (quick-monitor.ps1 and
# send_synthetic_otel_simple.py) in a made-up world. The check may say OK only when the span that this very run sent is in
# SigNoz, and each of the three has to say so when something is down.
#
# What stands in for the real surroundings, so that no service of the host is asked and nothing on it is changed:
#   - Invoke-RestMethod, Invoke-WebRequest, Get-Service, Start-Job and docker are functions of a driver. They answer from a
#     file that each test writes: the spans that SigNoz holds, what ClickHouse holds, what the collector's log says. The
#     answers have the form of SigNoz's own (POST /api/v5/query_range, the same in v0.138.0 and v0.157.2).
#   - The scripts run from a made-up repository: copies of the real ones. verify-pipeline.ps1 has stubs beside it for
#     quick-monitor.ps1, which it starts as a process of its own, and for the scripts that it starts at its end (evidence
#     pack, clean-up, webhook, Windows collector). So the check and the real quick-monitor.ps1 are tested apart.
#   - In its copy, verify-pipeline.ps1 reads its API key under another name, so that a real key is never read. That is the
#     only change made to a copy.
#   - Most tests of the check use a stand-in for the sender, which prints a chosen trace ID. Some use the real one, which
#     sends to a listener of this test's own. It needs the two opentelemetry packages that the check needs as well; where
#     python does not have them, those tests are skipped.
#
#   pwsh -NoProfile -Command "Invoke-Pester -Path ALFA/TEST/unit/PipelineCheck.Tests.ps1 -Output Detailed"

BeforeDiscovery {
    $python = (Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($python) { & $python -c 'import opentelemetry.sdk.trace.export, opentelemetry.exporter.otlp.proto.http.trace_exporter' 2>$null }
    $script:NoPackages = -not $python -or $LASTEXITCODE -ne 0
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..\helpers\RepoRoot.ps1')
    $script:Repo = Get-OtelRepoRoot
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:Python = (Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    $script:Sender = Join-Path $script:Repo 'BRAV\SCPT\send_synthetic_otel_simple.py'
    $script:Own = '0af7651916cd43dd8448eb211c80319c'     # the trace this run sends
    $script:Other = '4bf92f3577b34da6a3ce929d0e0e4736'   # a span of the same service that is not this run's
    $script:Service = 'synthetic-windows-check'

    # --- the made-up repository
    $script:Root = Join-Path $TestDrive 'repo'
    $scpt = Join-Path $script:Root 'BRAV\SCPT'
    New-Item -ItemType Directory -Force -Path (Join-Path $scpt 'lib'), (Join-Path $script:Root 'scripts'), (Join-Path $script:Root 'DELT\CONF') | Out-Null
    Copy-Item (Join-Path $script:Repo 'BRAV\SCPT\lib\OtelPorts.psm1') (Join-Path $scpt 'lib')
    '{ "authority": "made up", "windows_collector_ingest": { "grpc": 1, "http": 1 }, "signoz_otlp": { "grpc": 1, "http": 1 }, "signoz_ui": { "http": 1 } }' |
        Set-Content (Join-Path $script:Root 'DELT\CONF\otel-ports.json') -Encoding utf8
    foreach ($name in 'write-evidence-pack', 'prune-evidence', 'notify-webhook', 'verify-windows-collector') {
        "Write-Host 'stub $name'" | Set-Content (Join-Path $scpt "$name.ps1") -Encoding utf8
    }
    'exit [int]$env:PIPELINE_TEST_MONITOR_EXIT' | Set-Content (Join-Path $scpt 'quick-monitor.ps1') -Encoding utf8
    $text = Get-Content (Join-Path $script:Repo 'BRAV\SCPT\verify-pipeline.ps1') -Raw
    if (($text -split '"SIGNOZ_API_KEY"').Count -ne 2) { throw 'verify-pipeline.ps1 names its API key in another way than this test expects' }
    $text.Replace('"SIGNOZ_API_KEY"', '"PIPELINE_TEST_KEY"') | Set-Content (Join-Path $scpt 'verify-pipeline.ps1') -Encoding utf8 -NoNewline

    # quick-monitor.ps1 has a repository of its own, because the one above holds a stub in its place
    $script:MonitorRoot = Join-Path $TestDrive 'monitor-repo'
    New-Item -ItemType Directory -Force -Path (Join-Path $script:MonitorRoot 'BRAV\SCPT'), (Join-Path $script:MonitorRoot 'scripts') | Out-Null
    foreach ($file in 'BRAV\SCPT\quick-monitor.ps1', 'BRAV\SCPT\progress-indicators.ps1', 'scripts\quick-monitor.ps1') {
        Copy-Item (Join-Path $script:Repo $file) (Join-Path $script:MonitorRoot $file)
    }
    'exit [int]$env:PIPELINE_TEST_PREFLIGHT_EXIT' | Set-Content (Join-Path $script:MonitorRoot 'BRAV\SCPT\preflight-health-check.ps1') -Encoding utf8

    # --- the driver: the stand-ins, then the script, then the script's exit code
    $script:Driver = Join-Path $TestDrive 'driver.ps1'
    @'
param([string]$Script, [string]$WorldFile, [string]$From, [string]$Arguments = '{}')
$World = Get-Content $WorldFile -Raw | ConvertFrom-Json
$script:ApiCalls = 0
$script:Looks = 0
function Add-Asked([string]$What) { Add-Content -Path $World.asked -Value $What -Encoding utf8 }
function New-HttpError([string]$Message, [string]$Body) {
    $e = [System.Management.Automation.ErrorRecord]::new([System.Net.Http.HttpRequestException]::new($Message), 'WebCmdletWebResponseException', 'InvalidOperation', $null)
    if ($Body) { $e.ErrorDetails = [System.Management.Automation.ErrorDetails]::new($Body) }
    $e
}
function Test-Received([string]$Trace) {
    # Did the listener of this test get a request whose bytes hold this trace ID?
    $World.received -and (Test-Path $World.received) -and (Get-Content $World.received -Raw).Contains($Trace)
}
function Invoke-RestMethod {
    [CmdletBinding()] param([string]$Method, [string]$Uri, $Headers, [string]$ContentType, [string]$Body, [int]$TimeoutSec)
    if ($World.api -eq 'gone') { throw (New-HttpError 'No connection could be made because the target machine actively refused it.') }
    if ($Uri -like '*/api/v1/health') { return [pscustomobject]@{ status = 'ok' } }
    if ($Uri -like '*/api/v1/version') { return [pscustomobject]@{ version = 'made up'; setupCompleted = $true } }
    if ($Uri -notlike '*/api/v5/query_range') { throw "the made-up SigNoz has no $Uri" }
    if ($Headers['SIGNOZ-API-KEY'] -ne 'made-up') { throw 'the check sent another key than the one of this test' }
    $script:ApiCalls++
    $query = $Body | ConvertFrom-Json
    $spec = $query.compositeQuery.queries[0].spec
    Add-Asked "api: $($spec.filter.expression)"
    if ($World.api -eq 'refuses') { throw (New-HttpError 'Response status code does not indicate success: 401 (Unauthorized).' '{"status":"error","error":{"code":"unauthenticated"}}') }
    if ($World.api -eq 'strange') { return '<html>another program on this port</html>' }
    if ($spec.filter.expression -notmatch "^(traceID|serviceName) = '([^']*)'$") { throw "the made-up SigNoz cannot read the filter $($spec.filter.expression)" }
    $field, $value = $Matches[1], $Matches[2]
    $spans = @($World.spans | Where-Object { $_ })
    if ($field -eq 'traceID' -and (Test-Received $value)) { $spans += [pscustomobject]@{ trace = $value; service = ''; ms = $query.end - 1; fromCall = 1 } }
    $rows = @($spans | Where-Object {
            $script:ApiCalls -ge $_.fromCall -and $_.ms -ge $query.start -and $_.ms -lt $query.end -and
            ($World.api -eq 'deaf' -or $value -eq $(if ($field -eq 'traceID') { $_.trace } else { $_.service }))
        } | Sort-Object ms -Descending | Select-Object -First $spec.limit | ForEach-Object {
            $at = [DateTimeOffset]::FromUnixTimeMilliseconds($_.ms).UtcDateTime.ToString('o')
            [ordered]@{ timestamp = $at; data = [ordered]@{ spanID = 'b7ad6b7169203331'; spanName = 'bc.synthetic.root'; timestamp = $at; traceID = $_.trace } }
        })
    # SigNoz writes rows: null when nothing matches
    $result = [ordered]@{ queryName = 'A'; nextCursor = ''; rows = $null }
    if ($rows.Count) { $result.rows = $rows }
    [ordered]@{ status = 'success'; data = [ordered]@{ type = 'raw'; data = @{ results = @($result) }; meta = @{ rowsScanned = 0; bytesScanned = 0; durationMs = 1 } } } |
        ConvertTo-Json -Depth 12 | ConvertFrom-Json
}
function Invoke-WebRequest {
    [CmdletBinding()] param([string]$Uri, [string]$Method, [int]$TimeoutSec, [switch]$UseBasicParsing)
    if ($World.api -eq 'gone') { throw (New-HttpError 'No connection could be made because the target machine actively refused it.') }
    [pscustomobject]@{ StatusCode = 200 }
}
function Get-Service {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Name)
    if ($World.service) { [pscustomobject]@{ Name = $Name; Status = $World.service } }
}
function Start-Job {
    [CmdletBinding()] param($ScriptBlock, $ArgumentList)
    # Ends the statement and not the script, as the real cmdlet does
    if ($World.jobs -eq 'none') { $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('this session cannot start jobs'), 'NoJobs', 'InvalidOperation', $null)) }
    [pscustomobject]@{ Name = 'made-up job' }
}
function docker {
    $line = "$args"
    Add-Asked "docker: $line"
    if ($World.docker -eq 'gone') { throw [System.Management.Automation.CommandNotFoundException]::new("The term 'docker' is not recognized as a name of a cmdlet, function, script file, or executable program.") }
    if ($World.docker -eq 'down') { [Console]::Error.WriteLine('error during connect: the docker daemon is not running'); $global:LASTEXITCODE = 1; return }
    if ($World.docker -eq 'without ClickHouse' -and $line -like 'exec *' -and $line -like '*_v3 *') { [Console]::Error.WriteLine('Code: 241. DB::Exception: Memory limit exceeded'); $global:LASTEXITCODE = 241; return }
    $global:LASTEXITCODE = 0
    if ($line -like 'logs *') { return $World.log }
    if ($line -like 'ps *') { return 'NAMES    STATUS', 'signoz    Up 2 hours (healthy)' }
    if ($line -match "^exec signoz-clickhouse clickhouse-client --query SELECT .* FROM signoz_traces\.(\w+) WHERE (traceID|serviceName) = '([^']*)'") {
        $table, $field, $value = $Matches[1], $Matches[2], $Matches[3]
        if ($table -eq 'distributed_signoz_index_v3') { $script:Looks++ }
        if ($table -notlike '*_v3') { return }   # the tables of older versions still exist, but they are empty
        return $World.stored | Where-Object { $_ -and $script:Looks -ge $_.fromCall -and $value -eq $(if ($field -eq 'traceID') { $_.trace } else { $_.service }) } |
            Sort-Object ms -Descending | Select-Object -First 1 | ForEach-Object { "$($_.trace)`t$($_.ms)" }
    }
    throw "the made-up docker does not know: $line"
}
foreach ($name in 'Invoke-RestMethod', 'Invoke-WebRequest', 'Get-Service', 'Start-Job', 'docker') {
    if ((Get-Command $name).CommandType -ne 'Function') { throw "the stand-in for $name does not shadow the real command" }
}
Set-Location $From
$options = $Arguments | ConvertFrom-Json -AsHashtable
$global:LASTEXITCODE = 0
& $Script @options
exit $LASTEXITCODE
'@ | Set-Content $script:Driver -Encoding utf8

    # The stand-in for the sender: prints what the real one prints, and exits with a chosen code
    $script:StubSender = Join-Path $TestDrive 'stub-sender.py'
    @'
import os, sys, threading
noise = int(os.environ.get("PIPELINE_TEST_STDERR") or 0)
if noise:
    clock = threading.Timer(20, os._exit, [9])   # where nobody reads it, end with 9 instead of waiting for ever
    clock.daemon = True
    clock.start()
    sys.stderr.write("x" * noise)
    sys.stderr.flush()
ns = int(os.environ["PIPELINE_TEST_SENT_NS"])
if os.environ.get("PIPELINE_TEST_TRACE"):
    print("TRACE_ID=" + os.environ["PIPELINE_TEST_TRACE"])
print(f"CANARY_ID={ns // 1000000}\nSEND_TS_NS={ns}")
sys.exit(int(os.environ.get("PIPELINE_TEST_SENDER_EXIT") or 0))
'@ | Set-Content $script:StubSender -Encoding utf8
    # Starts the real sender with the python that has the packages: verify-pipeline.ps1 looks for a python by itself
    $script:RealSender = Join-Path $TestDrive 'real-sender.py'
    @'
import os, subprocess, sys
sys.exit(subprocess.call([os.environ["PIPELINE_TEST_PYTHON"], os.environ["PIPELINE_TEST_SENDER"]]))
'@ | Set-Content $script:RealSender -Encoding utf8

    $script:Run = 0
    function script:Get-Moment([int]$SecondsAgo = 0) { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - 1000 * $SecondsAgo }
    function script:New-Span([string]$Trace, [int]$SecondsAgo = 0, [int]$FromCall = 1) {
        @{ trace = $Trace; service = $script:Service; ms = (Get-Moment $SecondsAgo); fromCall = $FromCall }
    }

    function script:Invoke-Scripted {
        param([string]$Path, [string]$From, [hashtable]$World, [hashtable]$Arguments = @{}, [hashtable]$Env = @{})
        $script:Run++
        $dir = Join-Path $TestDrive "run$($script:Run)"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $asked = Join-Path $dir 'asked.txt'
        $worldFile = Join-Path $dir 'world.json'
        (@{ api = 'ok'; docker = 'ok'; service = 'Running'; spans = @(); stored = @(); log = @('a line that names nothing') } + @{ asked = $asked }) | ForEach-Object {
            foreach ($k in $World.Keys) { $_[$k] = $World[$k] }
            $_ | ConvertTo-Json -Depth 6 | Set-Content $worldFile -Encoding utf8
        }
        # The settings of the check are cleared, so that a setting of the host does not reach a test
        $set = @{ PIPELINE_TEST_KEY = 'made-up'; PIPELINE_TEST_MONITOR_EXIT = '0'; PIPELINE_TEST_PREFLIGHT_EXIT = '0'; PIPELINE_TEST_TRACE = $script:Own
            PIPELINE_TEST_SENT_NS = [string](1000000 * (Get-Moment)); PIPELINE_TEST_SENDER_EXIT = '0'; PIPELINE_TEST_STDERR = $null; PIPELINE_TEST_PYTHON = $script:Python; PIPELINE_TEST_SENDER = $script:Sender
            BOSSCAT_API_RETRIES = '1'; BOSSCAT_API_RETRY_WAIT_SEC = '1'; BOSSCAT_STRICT = $null; BOSSCAT_SKIP_API = $null; BOSSCAT_LOOKBACK_SEC = $null
            BOSSCAT_OTLP_ENDPOINT = $null; BOSSCAT_WEBHOOK_URL = $null; OTEL_EXPORTER_OTLP_TIMEOUT = '2' }
        foreach ($k in $Env.Keys) { $set[$k] = $Env[$k] }
        $old = @{}
        foreach ($k in $set.Keys) { $old[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $set[$k]) }
        try {
            $out = & $script:Pwsh -NoProfile -File $script:Driver -Script $Path -WorldFile $worldFile -From $From -Arguments ($Arguments | ConvertTo-Json -Compress) 2>&1
            $code = $LASTEXITCODE
        } finally {
            foreach ($k in $set.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) }
        }
        [pscustomobject]@{ ExitCode = $code; Output = ($out | Out-String); Dir = $dir; Asked = $(if (Test-Path $asked) { @(Get-Content $asked) } else { @() }) }
    }

    function script:Invoke-Check {
        param([hashtable]$World = @{}, [hashtable]$Env = @{}, [string]$SendWith = $script:StubSender)
        $out = Join-Path $TestDrive "out$($script:Run + 1)"
        $r = Invoke-Scripted -Path (Join-Path $script:Root 'BRAV\SCPT\verify-pipeline.ps1') -From $script:Root -World $World -Env $Env `
            -Arguments @{ CanaryScriptPath = $SendWith; CanaryWaitSeconds = 0; OutDir = $out }
        $file = Join-Path $out 'gate_verification.json'
        if (-not (Test-Path $file)) { throw "the check wrote no result: $($r.Output)" }
        $j = Get-Content $file -Raw | ConvertFrom-Json
        $r | Add-Member -PassThru -NotePropertyMembers @{ Json = $j; Canary = $j.steps.canary_send; Outcome = $j.outcome; File = $file }
    }

    function script:Invoke-Monitor {
        param([hashtable]$World = @{}, [hashtable]$Arguments = @{}, [hashtable]$Env = @{}, [string]$From = $script:MonitorRoot, [string]$Script = 'BRAV\SCPT\quick-monitor.ps1')
        Invoke-Scripted -Path (Join-Path $script:MonitorRoot $Script) -From $From -World $World -Arguments $Arguments -Env $Env
    }

    # A listener that takes OTLP requests, answers with one status, and writes the bytes it got, as hex, into a file
    function script:Start-Collector([int]$Status) {
        $free = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $free.Start(); $port = $free.LocalEndpoint.Port; $free.Stop()
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://localhost:$port/")
        $listener.Start()
        $received = Join-Path $TestDrive "received$port.txt"
        $job = Start-ThreadJob -ScriptBlock {
            $listener = $using:listener
            while ($listener.IsListening) {
                try { $ctx = $listener.GetContext() } catch { break }
                $body = [System.IO.MemoryStream]::new()
                $ctx.Request.InputStream.CopyTo($body)
                "$($ctx.Request.HttpMethod) $($ctx.Request.Url.AbsolutePath) $([Convert]::ToHexString($body.ToArray()).ToLower())" | Add-Content $using:received
                $ctx.Response.StatusCode = $using:Status
                $ctx.Response.Close()
            }
        }
        [pscustomobject]@{ Url = "http://localhost:$port"; Received = $received; Listener = $listener; Job = $job }
    }
    function script:Stop-Collector($Collector) {
        $Collector.Listener.Stop(); $Collector.Listener.Close()
        $Collector.Job | Wait-Job -Timeout 10 | Out-Null
        $Collector.Job | Remove-Job -Force
    }
}

Describe 'verify-pipeline.ps1: only the span of this run counts' {

    Context 'the span is in SigNoz' {
        It 'is OK when the SigNoz API has it' {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Own) }
            $r.Outcome | Should -Be 'OK'
            $r.ExitCode | Should -Be 0
            $r.Canary.own_span | Should -Be 'found'
            $r.Canary.status | Should -Be 'pass'
            $r.Canary.api_confirmed | Should -BeTrue
            $r.Canary.api_reason | Should -Be 'span_found'
            $r.Json.gate_checks.span_rate_nonzero | Should -BeTrue
            $r.Output | Should -Match 'PINPOINT .* Span confirmed via SigNoz API'
        }
        It 'is OK when the span turns up between two tries' {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Own -FromCall 2) }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.api_reason | Should -Be 'span_found'
            $r.Canary.api_retries | Should -Be 1
        }
        It 'finds a span that was sent longer ago than the usual three minutes' {
            $sent = Get-Moment 600
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Own -SecondsAgo 600) } -Env @{ PIPELINE_TEST_SENT_NS = [string](1000000 * $sent) }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.api_reason | Should -Be 'span_found'
        }
        It 'is OK by ClickHouse when the API <what>, and keeps what the API said' -ForEach @(
            @{ api = 'refuses'; what = 'refuses the key'; said = 'unauthenticated' }
            @{ api = 'gone'; what = 'does not answer'; said = 'actively refused' }
            @{ api = 'strange'; what = 'answers like another program'; said = 'another form' }
        ) {
            $r = Invoke-Check -World @{ api = $api; stored = @(New-Span $script:Own) }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.own_span | Should -Be 'found'
            $r.Canary.api_confirmed | Should -BeFalse
            $r.Canary.api_reason | Should -Be 'clickhouse_trace_found'
            $r.Canary.api_fallback_from | Should -Be 'http_error'
            $r.Canary.api_error | Should -Match $said
        }
        It 'is OK by ClickHouse without an API key' {
            $r = Invoke-Check -World @{ stored = @(New-Span $script:Own) } -Env @{ PIPELINE_TEST_KEY = $null }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.api_fallback_from | Should -Be 'missing_api_key'
            $r.Asked | Should -Not -Match '^api:'
        }
        It 'is OK by ClickHouse when the span turns up between two looks' {
            $r = Invoke-Check -World @{ stored = @(New-Span $script:Own -FromCall 2) } -Env @{ PIPELINE_TEST_KEY = $null }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.api_reason | Should -Be 'clickhouse_trace_found'
        }
        It 'is OK by ClickHouse when the API check is switched off' {
            $r = Invoke-Check -World @{ stored = @(New-Span $script:Own) } -Env @{ BOSSCAT_SKIP_API = '1' }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.api_fallback_from | Should -Be 'skipped_by_config'
            $r.Asked | Should -Not -Match '^api:'
        }
    }

    Context 'the span is not in SigNoz' {
        It 'is FAIL, although <what>' -ForEach @(
            @{ what = 'the API has another span of the same service'; world = { @{ spans = @(New-Span $script:Other -SecondsAgo 60) } } }
            @{ what = 'ClickHouse has an old span of the same service'; world = { @{ stored = @(New-Span $script:Other -SecondsAgo 86400) } } }
            @{ what = 'the collector''s log speaks of exports'; world = { @{ log = @('{"level":"info","msg":"Exported spans","otelcol.component.id":"clickhousetracesexporter"}') } } }
        ) {
            $r = Invoke-Check -World (& $world)
            $r.Outcome | Should -Be 'FAIL'
            $r.ExitCode | Should -Be 2
            $r.Canary.own_span | Should -Be 'missing'
            $r.Canary.status | Should -Be 'fail'
            $r.Canary.api_reason | Should -Be 'no_span_found'
            $r.Json.gate_checks.span_rate_nonzero | Should -BeFalse
            $r.Output | Should -Match "this run's span is not in SigNoz"
        }
        It 'is FAIL when only ClickHouse could be asked, and keeps what the API said' {
            $r = Invoke-Check -World @{ api = 'refuses'; stored = @(New-Span $script:Other) }
            $r.Outcome | Should -Be 'FAIL'
            $r.Canary.own_span | Should -Be 'missing'
            $r.Canary.api_reason | Should -Be 'http_error'
            $r.Canary.api_error | Should -Match 'unauthenticated'
        }
        It 'asks for nothing but its own trace ID' {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Other); stored = @(New-Span $script:Other) }
            $asked = @($r.Asked | Where-Object { $_ -match '^api:|^docker: exec' })
            $asked.Count | Should -Be 4   # the API twice, and ClickHouse's two tables
            $asked | Should -Match "traceID = '$($script:Own)'"
            $asked | Should -Not -Match 'serviceName'
        }
    }

    Context 'nobody can say whether the span is there' {
        It 'is WARN when the API refuses the key and ClickHouse cannot be asked (docker is <docker>)' -ForEach @(@{ docker = 'gone' }, @{ docker = 'down' }, @{ docker = 'without ClickHouse' }) {
            $r = Invoke-Check -World @{ api = 'refuses'; docker = $docker }
            $r.Outcome | Should -Be 'WARN'
            $r.ExitCode | Should -Be 1
            $r.Canary.own_span | Should -Be 'unknown'
            $r.Canary.status | Should -Be 'warn'
            $r.Json.gate_checks.span_rate_nonzero | Should -BeFalse
        }
        It 'is FAIL instead with BOSSCAT_STRICT=1' {
            $r = Invoke-Check -World @{ api = 'refuses'; docker = 'gone' } -Env @{ BOSSCAT_STRICT = '1' }
            $r.Outcome | Should -Be 'FAIL'
            $r.Canary.own_span | Should -Be 'unknown'
        }
        It 'is WARN when there is no script to send a span' {
            $r = Invoke-Check -SendWith (Join-Path $TestDrive 'no-such-sender.py')
            $r.Outcome | Should -Be 'WARN'
            $r.Canary.own_span | Should -Be 'unknown'
            $r.Canary.status | Should -Be 'skip'
            $r.Canary.api_reason | Should -Be 'canary_script_not_found'
        }
        It 'is WARN when the sender does not say which trace it sent, although the service has spans' {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Other); stored = @(New-Span $script:Other); log = @('Exported spans') } -Env @{ PIPELINE_TEST_TRACE = $null }
            $r.Outcome | Should -Be 'WARN'
            $r.Canary.own_span | Should -Be 'unknown'
            $r.Canary.api_reason | Should -Be 'no_trace_id'
        }
        It 'does not take an answer about another trace as an answer' {
            $r = Invoke-Check -World @{ api = 'deaf'; docker = 'gone'; spans = @(New-Span $script:Other) }
            $r.Outcome | Should -Be 'WARN'
            $r.Canary.own_span | Should -Be 'unknown'
            $r.Canary.api_reason | Should -Be 'http_error'
            $r.Canary.api_error | Should -Match 'another trace'
        }
    }

    Context 'the other steps' {
        It 'is FAIL when the sender could not send, although the service has other spans' {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Other); stored = @(New-Span $script:Other) } -Env @{ PIPELINE_TEST_SENDER_EXIT = '2'; PIPELINE_TEST_TRACE = $null }
            $r.Outcome | Should -Be 'FAIL'
            $r.Canary.exit_code | Should -Be 2
            $r.Canary.own_span | Should -Be 'unknown'
            $r.Canary.status | Should -Be 'fail'
            $r.Json.gate_checks.otlp_reachable | Should -BeFalse
            $r.Output | Should -Not -Match 'Nobody could say'
        }
        It 'is FAIL when the sender could not even try, but does not blame the endpoint' {
            $r = Invoke-Check -Env @{ PIPELINE_TEST_SENDER_EXIT = '1'; PIPELINE_TEST_TRACE = $null }
            $r.Outcome | Should -Be 'FAIL'
            $r.Canary.status | Should -Be 'fail'
            $r.Json.gate_checks.otlp_reachable | Should -BeTrue
        }
        It 'is FAIL, and does not wait for ever, when the sender ends with a long error text' {
            $r = Invoke-Check -Env @{ PIPELINE_TEST_SENDER_EXIT = '2'; PIPELINE_TEST_TRACE = $null; PIPELINE_TEST_STDERR = '20000' }
            $r.Outcome | Should -Be 'FAIL'
            $r.Canary.exit_code | Should -Be 2
        }
        It 'is FAIL when quick-monitor finds something down, although the span is there' {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Own) } -Env @{ PIPELINE_TEST_MONITOR_EXIT = '1' }
            $r.Outcome | Should -Be 'FAIL'
            $r.Json.steps.quick_monitor | Should -Be 'fail'
            $r.Json.gate_checks.collector_service_running | Should -BeTrue
            $r.Json.gate_checks.otlp_reachable | Should -BeTrue
        }
        It 'is FAIL when the Windows collector is <what>, although the span is there' -ForEach @(@{ what = 'stopped'; state = 'Stopped' }, @{ what = 'not installed'; state = '' }) {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Own); service = $state }
            $r.Outcome | Should -Be 'FAIL'
            $r.Json.gate_checks.collector_service_running | Should -BeFalse
        }
        It 'is FAIL when the collector''s log speaks of <what>, although the span is there' -ForEach @(
            @{ what = 'drops'; line = '{"level":"error","msg":"Exporting failed. Dropping data.","dropped_items":12}' }
            @{ what = 'retries'; line = '{"level":"info","msg":"Exporting failed. Will retry the request after interval.","interval":"5s"}' }
        ) {
            $r = Invoke-Check -World @{ spans = @(New-Span $script:Own); log = @($line) }
            $r.Outcome | Should -Be 'FAIL'
            $r.Json.gate_checks.export_drops_zero | Should -BeFalse
        }
    }

    Context 'the result' {
        It 'keeps to the schema of gate_verification.json when it is <outcome>' -ForEach @(
            @{ outcome = 'OK'; world = { @{ spans = @(New-Span $script:Own) } } }
            @{ outcome = 'WARN'; world = { @{ api = 'refuses'; docker = 'gone' } } }
            @{ outcome = 'FAIL'; world = { @{} } }
        ) {
            $r = Invoke-Check -World (& $world)
            $r.Outcome | Should -Be $outcome
            Get-Content $r.File -Raw | Test-Json -SchemaFile (Join-Path $script:Repo 'schema\gate_verification.schema.json') | Should -BeTrue
        }
    }

    Context 'with the real sender' {
        It 'is OK when the collector takes the span and SigNoz stores it' -Skip:$script:NoPackages {
            $c = Start-Collector 200
            try { $r = Invoke-Check -World @{ received = $c.Received } -Env @{ BOSSCAT_OTLP_ENDPOINT = $c.Url } -SendWith $script:RealSender } finally { Stop-Collector $c }
            $r.Outcome | Should -Be 'OK'
            $r.Canary.trace_id | Should -Match '^[0-9a-f]{32}$'
            $r.Canary.own_span | Should -Be 'found'
        }
        It 'is FAIL when the collector takes the span and SigNoz never gets it' -Skip:$script:NoPackages {
            $c = Start-Collector 200
            try { $r = Invoke-Check -World @{ spans = @(New-Span $script:Other); log = @('Exported spans') } -Env @{ BOSSCAT_OTLP_ENDPOINT = $c.Url } -SendWith $script:RealSender } finally { Stop-Collector $c }
            $r.Canary.exit_code | Should -Be 0
            $r.Canary.own_span | Should -Be 'missing'
            $r.Outcome | Should -Be 'FAIL'
        }
        It 'is FAIL when the collector refuses the span' -Skip:$script:NoPackages {
            $c = Start-Collector 400
            try { $r = Invoke-Check -World @{ spans = @(New-Span $script:Other) } -Env @{ BOSSCAT_OTLP_ENDPOINT = $c.Url } -SendWith $script:RealSender } finally { Stop-Collector $c }
            $r.Canary.exit_code | Should -Be 2
            $r.Outcome | Should -Be 'FAIL'
        }
    }
}

Describe 'send_synthetic_otel_simple.py: the exit code says whether the span was taken' {
    BeforeAll {
        function script:Invoke-Sender([string]$Url, [string]$Certificate) {
            $set = @{ OTEL_EXPORTER_OTLP_ENDPOINT = $Url; OTEL_EXPORTER_OTLP_TRACES_ENDPOINT = "$Url/v1/traces"; OTEL_EXPORTER_OTLP_TIMEOUT = '2'
                OTEL_EXPORTER_OTLP_CERTIFICATE = $(if ($Certificate) { $Certificate }) }
            $old = @{}
            foreach ($k in $set.Keys) { $old[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $set[$k]) }
            try {
                $out = & $script:Python $script:Sender 2>&1
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
            } finally { foreach ($k in $set.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) } }
        }
    }
    It 'exits 0 and names the trace that it sent' -Skip:$script:NoPackages {
        $c = Start-Collector 200
        try { $r = Invoke-Sender $c.Url } finally { Stop-Collector $c }
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'TRACE_ID=[0-9a-f]{32}'
        $trace = [regex]::Match($r.Output, 'TRACE_ID=([0-9a-f]{32})').Groups[1].Value
        Get-Content $c.Received -Raw | Should -Match "POST /v1/traces [0-9a-f]*$trace"
    }
    It 'exits 2 and names no trace when the collector refuses the span' -Skip:$script:NoPackages {
        $c = Start-Collector 400
        try { $r = Invoke-Sender $c.Url } finally { Stop-Collector $c }
        $r.ExitCode | Should -Be 2
        $r.Output | Should -Not -Match 'TRACE_ID='
        $r.Output | Should -Match 'ERROR: '
    }
    It 'exits 2 when the export ends with an exception instead of a result' -Skip:$script:NoPackages {
        $r = Invoke-Sender 'https://localhost:1' -Certificate 'no-such-file.pem'
        $r.Output | Should -Match 'Exception while exporting'
        $r.ExitCode | Should -Be 2
        $r.Output | Should -Not -Match 'TRACE_ID='
    }
    It 'exits 2 when nothing listens' -Skip:$script:NoPackages {
        $c = Start-Collector 200
        Stop-Collector $c
        (Invoke-Sender $c.Url).ExitCode | Should -Be 2
    }
}

Describe 'quick-monitor.ps1: the exit code says whether something is down' {
    It 'exits 0 when SigNoz answers and the Windows collector runs' {
        $r = Invoke-Monitor
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'SigNoz: Healthy'
        $r.Output | Should -Match 'WindowsCollector: Running'
        $r.Output | Should -Match 'Quick check complete'
    }
    It 'exits 1 when SigNoz does not answer, and names it' {
        $r = Invoke-Monitor -World @{ api = 'gone' }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'down: SigNoz'
        $r.Output | Should -Not -Match 'Quick check complete'
    }
    It 'exits 1 when the Windows collector is <what>, and names it' -ForEach @(@{ what = 'stopped'; state = 'Stopped' }, @{ what = 'not installed'; state = '' }) {
        $r = Invoke-Monitor -World @{ service = $state }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'down: WindowsCollector'
    }
    It 'names both when both are down' {
        (Invoke-Monitor -World @{ api = 'gone'; service = 'Stopped' }).Output | Should -Match 'down: SigNoz, WindowsCollector'
    }
    It 'exits 0 when docker is <docker> but SigNoz answers' -ForEach @(@{ docker = 'gone' }, @{ docker = 'down' }) {
        (Invoke-Monitor -World @{ docker = $docker }).ExitCode | Should -Be 0
    }
    It 'gives the same answer from another folder, <how>' -ForEach @(@{ how = 'by itself'; options = @{} }, @{ how = 'with the preflight check'; options = @{ PreflightCheck = $true } }) {
        $r = Invoke-Monitor -From $TestDrive -Arguments $options
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'SigNoz: Healthy'
        $r.Output | Should -Not -Match 'not recognized'
    }
    It 'gives the same answer in a session that cannot start jobs' {
        $r = Invoke-Monitor -World @{ jobs = 'none' }
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'SigNoz: Healthy'
    }
    It 'exits <exit> through scripts/quick-monitor.ps1 when the collector is <state> and docker is down' -ForEach @(@{ state = 'Running'; exit = 0 }, @{ state = 'Stopped'; exit = 1 }) {
        (Invoke-Monitor -World @{ service = $state; docker = 'down' } -Script 'scripts\quick-monitor.ps1').ExitCode | Should -Be $exit
    }
    It 'exits 1 when the preflight check that was asked for fails' {
        $r = Invoke-Monitor -Arguments @{ PreflightCheck = $true } -Env @{ PIPELINE_TEST_PREFLIGHT_EXIT = '1' }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'down: Preflight'
    }
    It 'exits 0 when the preflight check that was asked for passes' {
        (Invoke-Monitor -Arguments @{ PreflightCheck = $true }).ExitCode | Should -Be 0
    }
    It 'still writes the report that was asked for, and exits 1, when the collector is down' {
        $file = Join-Path $TestDrive 'report.json'
        $r = Invoke-Monitor -World @{ service = 'Stopped' } -Arguments @{ ExportReport = $true; ReportPath = $file } -From $TestDrive
        $r.ExitCode | Should -Be 1
        (Get-Content $file -Raw | ConvertFrom-Json).HealthResults.WindowsCollector.Status | Should -Be 'Not Running'
    }
}
