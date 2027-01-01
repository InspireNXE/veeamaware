#Requires -Version 7.2
<#
.SYNOPSIS
Offline tests for VeeamAware (no VBR server or Discord needed). Exit code = number of failures.

Set $env:VEEAMAWARE_TEST_WEBHOOK to a scratch Discord webhook to also post the generated sample messages.
#>
param([switch]$ShowPayloads)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force
. (Join-Path $PSScriptRoot 'MockData.ps1')

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "veeamaware-tests-$PID"
New-Item -ItemType Directory $tmp -Force | Out-Null
$script:failures = 0
$script:passes = 0

function It([string]$Name, [scriptblock]$Test) {
    try { & $Test; $script:passes++; Write-Host "  [pass] $Name" -ForegroundColor Green }
    catch { $script:failures++; Write-Host "  [FAIL] $Name`n         $($_.Exception.Message)" -ForegroundColor Red }
}
function Assert([bool]$Condition, [string]$Message = 'assertion failed') { if (-not $Condition) { throw $Message } }
function Assert-Eq($Actual, $Expected) { if ("$Actual" -ne "$Expected") { throw "expected '$Expected' but got '$Actual'" } }

function Assert-DiscordLimits($Embeds) {
    $batches = Group-VAEmbeds $Embeds
    foreach ($b in $batches) {
        Assert ($b.Count -le 10) "batch has $($b.Count) embeds"
        $total = ($b | ForEach-Object { Measure-VAEmbed $_ } | Measure-Object -Sum).Sum
        Assert ($total -le 6000) "batch has $total characters"
        foreach ($e in $b) {
            if ($e.Contains('title')) { Assert ($e.title.Length -le 256) 'title too long' }
            if ($e.Contains('description')) { Assert ($e.description.Length -le 4096) 'description too long' }
            if ($e.Contains('fields')) {
                Assert (@($e.fields).Count -le 25) 'too many fields'
                foreach ($f in $e.fields) {
                    Assert ($f.value.Length -le 1024) "field '$($f.name)' is $($f.value.Length) chars"
                    Assert (-not [string]::IsNullOrWhiteSpace($f.value)) "field '$($f.name)' is empty (Discord rejects this)"
                }
            }
        }
    }
    return $batches
}

$samples = [System.Collections.Generic.List[object]]::new()
$config = New-MockConfig

Write-Host 'Formatting'
It 'formats sizes in binary units' { Assert-Eq (Format-VASize 0) '0 B'; Assert-Eq (Format-VASize 1536) '1.5 KB'; Assert-Eq (Format-VASize (40GB)) '40 GB'; Assert-Eq (Format-VASize $null) '—' }
It 'formats durations' { Assert-Eq (Format-VADuration '00:12:41') '12m 41s'; Assert-Eq (Format-VADuration '1.02:03:04') '1d 2h 3m'; Assert-Eq (Format-VADuration 'PT1H5M') '1h 5m' }
It 'ignores default 0001-01-01 dates' { Assert ($null -eq (ConvertTo-VADate '0001-01-01T00:00:00Z')) }
It 'renders Discord timestamps' { Assert-Eq (Format-VADiscordTime '2026-11-05T08:00:00Z' 'R') '<t:1793865600:R>' }
It 'escapes markdown in names' { Assert-Eq (Protect-VAMarkdown 'web_01*') 'web\_01\*' }
It 'classifies agent sessions' {
    Assert (Test-VAAgentSession ([pscustomobject]@{ sessionType = 'AgentBackup' }))
    Assert (Test-VAAgentSession ([pscustomobject]@{ sessionType = 'AgentPolicy' }))
    Assert (-not (Test-VAAgentSession ([pscustomobject]@{ sessionType = 'BackupJob' })))
    Assert (Test-VAAgentSession ([pscustomobject]@{ sessionType = 'Custom' }) @('Custom'))
}

Write-Host 'Config'
It 'merges partial config over defaults' {
    $p = Join-Path $tmp 'c.json'
    '{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b"},"notifications":{"maxObjects":5},"_comment":"x"}' | Set-Content $p
    $c = Get-VAConfig -Path $p
    Assert-Eq $c.notifications.maxObjects 5; Assert-Eq $c.notifications.objectDetail 'all'; Assert-Eq $c.vbr.port 443
    Assert-Eq @($c.routing.rules).Count 2; Assert-Eq "$(@($c.digests)[0].name)" 'daily'
}
It 'migrates pre-release settings to routing rules and a daily digest' {
    $p = Join-Path $tmp 'legacy.json'
    @'
{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b"},
 "notifications":{"onSuccess":false,"onWarning":true,"onFailure":true,"excludeJobs":["Test*"],"objectDetail":"problems"},
 "agents":{"mode":"digest","immediateOnWarning":true,"extraSessionTypes":[]},
 "digest":{"enabled":true,"time":"07:30","includeOtherJobs":false,"includeRepositories":true,"includeSecurity":true},
 "watch":{"agentFailures":true}}
'@ | Set-Content $p
    $c = Get-VAConfig -Path $p
    Assert-Eq (Get-VARoute $c 'Test-1' 'BackupJob' 'Failed').Mode 'off'
    Assert-Eq (Get-VARoute $c 'Laptop' 'AgentBackup' 'Success').Mode 'digest'
    Assert-Eq (Get-VARoute $c 'Laptop' 'AgentBackup' 'Warning').Mode 'immediate'
    Assert-Eq (Get-VARoute $c 'Prod' 'BackupJob' 'Success').Mode 'off'       # onSuccess=false
    Assert-Eq (Get-VARoute $c 'Prod' 'BackupJob' 'Failed').Mode 'immediate'
    $d = @($c.digests)[0]
    Assert-Eq "$($d.schedule.at)" '07:30'; Assert (@($d.sections) -notcontains 'jobs') 'includeOtherJobs=false drops the jobs section'
    Assert $c.watch.missedSessions 'agentFailures -> missedSessions'
    Assert-Eq $c.notifications.objectDetail 'problems'                       # untouched settings survive
}
It 'routing: first matching rule wins, by name, type and exclusions' {
    $c = New-MockConfig
    $c.routing = [ordered]@{ rules = @(
            [ordered]@{ name = 'quiet'; match = @{ jobs = @('Lab-*'); exclude = @('Lab-Important') }; success = 'off'; warning = 'off'; failure = 'digest' }
            [ordered]@{ name = 'agents'; match = @{ jobTypes = @('Agent Backup') }; success = 'digest'; warning = 'both'; failure = 'immediate' }
        ) }
    Assert-Eq (Get-VARoute $c 'Lab-1' 'BackupJob' 'Success').Mode 'off'
    Assert-Eq (Get-VARoute $c 'Lab-1' 'BackupJob' 'Failed').Mode 'digest'
    Assert-Eq (Get-VARoute $c 'Lab-Important' 'BackupJob' 'Success').Mode 'immediate'   # excluded -> falls through to default
    Assert-Eq (Get-VARoute $c 'PC-1' 'AgentBackup' 'Warning').Mode 'both'                # friendly type name matches
    Assert-Eq (Get-VARoute $c 'PC-1' 'AgentBackup' 'None').Rule 'agents'
}
It 'rejects bad routing and digest settings' {
    $c = New-MockConfig
    $c.routing = @{ rules = @(@{ match = @{ jobs = @('*') }; success = 'sometimes' }) }
    $c.digests = @(
        @{ name = 'a'; schedule = @{ every = 'month'; at = '25:00' }; targets = @('nope'); sections = @('agents', 'weather') }
        @{ name = 'a' }
    )
    $errs = @(Test-VAConfig $c)
    foreach ($want in 'success must be', 'every must be', 'HH:mm', "target 'nope'", "section 'weather'", "Duplicate digest name 'a'") {
        Assert (@($errs | Where-Object { $_ -like "*$want*" }).Count -gt 0) "missing error '$want' in: $($errs -join '; ')"
    }
}
It 'digest schedule: baseline, due, not due, weekly, outage cap' {
    $daily = @{ name = 'd'; schedule = @{ every = 'day'; at = '08:00' } }
    $local = [datetimeoffset]::new([datetime]::Today.AddHours(9), [System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::Today.AddHours(9)))
    $now = $local.ToUniversalTime()
    Assert (Get-VADigestDue $daily $null $now).Baseline 'never run -> baseline only'
    $r = Get-VADigestDue $daily $now.AddHours(-20) $now
    Assert $r.Due 'last ran before today 08:00 -> due'; Assert-Eq $r.From $now.AddHours(-20)
    Assert (-not (Get-VADigestDue $daily $now.AddMinutes(-30) $now).Due) 'already ran after 08:00'
    $r = Get-VADigestDue $daily $now.AddDays(-5) $now
    Assert-Eq ([int]($r.To - $r.From).TotalHours) 48                        # long outage capped to two periods
    $weekly = @{ name = 'w'; schedule = @{ every = 'week'; day = "$($local.DayOfWeek)"; at = '08:00' } }
    Assert (Get-VADigestDue $weekly $now.AddDays(-3) $now).Due 'weekly digest due on its day after 08:00'
    $other = @{ name = 'w'; schedule = @{ every = 'week'; day = "$($local.AddDays(1).DayOfWeek)"; at = '08:00' } }
    Assert (-not (Get-VADigestDue $other $now.AddDays(-2) $now).Due) 'weekly digest not due before its day'
}
It 'digest content and job filters' {
    $s = [pscustomobject]@{ name = 'Prod-SQL'; sessionType = 'BackupJob' }
    $all = @{ content = 'all'; jobs = @{ include = @('*'); exclude = @() } }
    $routed = @{ content = 'routed'; jobs = @{ include = @('*') } }
    $prodOnly = @{ content = 'all'; jobs = @{ include = @('Prod-*'); exclude = @('*-SQL') } }
    Assert (Test-VADigestWantsSession $all $s @{ Mode = 'immediate' }) 'all includes immediate sessions'
    Assert (-not (Test-VADigestWantsSession $all $s @{ Mode = 'off' })) 'off is never digested'
    Assert (-not (Test-VADigestWantsSession $routed $s @{ Mode = 'immediate' })) 'routed skips immediate'
    Assert (Test-VADigestWantsSession $routed $s @{ Mode = 'both' }) 'routed includes both'
    Assert (-not (Test-VADigestWantsSession $prodOnly $s @{ Mode = 'digest' })) 'exclude wins over include'
}
It 'rejects a bad webhook and remote server with skipCertificateCheck' {
    $c = New-MockConfig; $c.discord.webhookUrl = 'https://example.com/hook'; $c.vbr.server = 'vbr01.corp.local'
    $errs = @(Test-VAConfig $c)
    Assert ($errs.Count -eq 2) "got $($errs.Count) errors: $($errs -join '; ')"
}
It 'example config is valid apart from its placeholder URLs' {
    Get-VAConfig -Path (Join-Path $root 'config\config.example.json') -AllowNoTargets | Out-Null
    $w = @(Get-VAConfigWarnings)
    Assert ($w.Count -gt 0) 'placeholders not flagged'
    Assert (-not @($w | Where-Object { $_ -notlike '*placeholder*' }).Count) ($w -join '; ')
}
It 'a broken target is set aside instead of stopping everything' {
    $p = Join-Path $tmp 'broken-target.json'
    @'
{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b"},
 "targets":[{"type":"webhook","name":"hook","url":"http://hooks.corp.example/x","tokenFile":"secrets\\none.json"},
            {"type":"nosuchtype","name":"odd"},
            {"type":"teams","name":"teams","url":"https://example.webhook.office.com/x","enabled":false}],
 "digests":[{"name":"daily","targets":["discord","teams","gone"]}]}
'@ | Set-Content $p
    $c = Get-VAConfig -Path $p
    Assert-Eq (@(Get-VATargets $c | ForEach-Object name) -join ',') 'discord'
    $w = @(Get-VAConfigWarnings)
    foreach ($want in "Target 'hook': url must use https://", "Target 'odd': unknown type", "target 'gone' is not configured") {
        Assert (@($w | Where-Object { $_ -like "*$want*" }).Count -eq 1) "missing warning '$want' in: $($w -join '; ')"
    }
    Assert (-not @($w | Where-Object { $_ -like "*target 'teams'*" }).Count) 'a disabled target named by a digest is fine'
    Assert-Eq (@(Resolve-VADigestTargets -Config $c -Digest @($c.digests)[0]) -join ',') 'discord'
}
It 'nothing usable left is still an error, with the reasons' {
    $p = Join-Path $tmp 'no-target.json'
    '{"targets":[{"type":"nosuchtype","name":"odd"}]}' | Set-Content $p
    $msg = try { Get-VAConfig -Path $p | Out-Null; '' } catch { $_.Exception.Message }
    Assert ($msg -like '*No notification target*' -and $msg -like '*unknown type*') $msg
}
It 'values that cannot work fall back to the default' {
    $p = Join-Path $tmp 'bad-values.json'
    '{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b"},"logging":{"level":"Verbose"},"watch":{"intervalMinutes":"often"},"notifications":{"sessionWaitMinutes":"20"}}' | Set-Content $p
    $c = Get-VAConfig -Path $p
    Assert-Eq $c.logging.level 'Info'; Assert-Eq $c.watch.intervalMinutes 5; Assert-Eq $c.notifications.sessionWaitMinutes '20'
    Assert-Eq @(Get-VAConfigWarnings).Count 2
}
It 'the top-level discord block can be switched off' {
    $c = New-MockConfig; $c.discord['enabled'] = $false
    Assert (-not @(Get-VATargets $c | Where-Object name -eq 'discord').Count) 'disabled block still sends'
}
It 'only real mention strings are used' { Assert-Eq (Get-VAMentionContent $config 'Failure') '<@111111111111111111>' }
It 'routing rules add their own mentions' {
    $c = New-MockConfig
    $c.routing.rules = @([ordered]@{ name = 'sql'; match = [ordered]@{ jobs = @('SQL*') }; success = 'immediate'; warning = 'immediate'; failure = 'immediate'
            mentions = [ordered]@{ onFailure = @('<@&222222222222222222>', 'not-a-mention') } })
    $sum = Get-VASessionSummary -Session (New-MockSession -Name 'SQL-01' -Result 'Failed') -TaskSessions @()
    $e = New-VASessionEvent -Config $c -Summary $sum
    Assert-Eq (@($e.mentionExtra) -join ',') '<@&222222222222222222>,not-a-mention'
    Assert-Eq (Get-VAMentionContent $config 'Failure' -Extra $e.mentionExtra) '<@111111111111111111> <@&222222222222222222>'
    Assert ((ConvertTo-VAEventJson $e) -notmatch 'mentionExtra') 'internal field stays out of the webhook body'
    $ok = New-VASessionEvent -Config $c -Summary (Get-VASessionSummary -Session (New-MockSession -Name 'SQL-01' -Result 'Success') -TaskSessions @())
    Assert-Eq @($ok.mentionExtra).Count 0
}
It 'a target without a name or a type is reported, not thrown on' {
    $p = Join-Path $tmp 'no-name.json'
    '{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b"},"targets":[{"type":"teams","url":"https://x.example/a"}]}' | Set-Content $p
    $c = Get-VAConfig -Path $p
    Assert ([bool]@(@(Get-VAConfigWarnings) -match 'has no name')) "no 'has no name' warning: $(@(Get-VAConfigWarnings) -join '; ')"
    $c2 = Merge-VAConfig (Get-VADefaultConfig) ('{"targets":[{"type":"teams","url":"https://x.example/a"}]}' | ConvertFrom-Json)
    Assert (@(Get-VATargetIssues $c2 | Where-Object { $_.Message -like "*has no name*" }).Count -eq 1) 'issue for the nameless target'
    # a name but no type, next to a legacy discord block
    $c3 = Merge-VAConfig (Get-VADefaultConfig) ('{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b"},"targets":[{"name":"typeless","url":"https://x.example/a"}]}' | ConvertFrom-Json)
    Assert (@(Get-VATargets $c3).Count -ge 1) 'targets load'
    Assert (@(Get-VATargetIssues $c3 | Where-Object { $_.Message -like "*typeless*no type*" }).Count -eq 1) 'issue for the typeless target'
}
It 'an empty secret is refused and nothing is written' {
    $p = Join-Path $tmp 'empty-secret.json'
    $threw = $false
    try { Save-VASecret -Secret (New-Object System.Security.SecureString) -Path $p } catch { $threw = $true }
    Assert $threw 'an empty secret was accepted'
    Assert (-not (Test-Path $p)) 'a file was written'
}

Write-Host 'Credential + state'
It 'round-trips the DPAPI credential' {
    $p = Join-Path $tmp 'cred.json'
    Save-VACredential -Credential ([pscredential]::new('.\veeamaware', (ConvertTo-SecureString 'S3cret!pass' -AsPlainText -Force))) -Path $p
    Assert (-not ((Get-Content -Raw $p) -match 'S3cret')) 'password stored in clear text'
    $c = Get-VACredential $p
    Assert-Eq $c.UserName '.\veeamaware'; Assert-Eq $c.GetNetworkCredential().Password 'S3cret!pass'
}
It 'claims a session exactly once' {
    Set-VAStatePath (Join-Path $tmp 'state.json')
    $id = [guid]::NewGuid().ToString()
    Assert (Add-VANotifiedSession $id); Assert (-not (Add-VANotifiedSession $id)); Assert (Test-VASessionNotified $id)
    Remove-VANotifiedSession $id; Assert (-not (Test-VASessionNotified $id))
}
It 'claims are safe across concurrent processes' {
    $statePath = Join-Path $tmp 'race.json'
    $id = [guid]::NewGuid().ToString()
    $mod = Join-Path $root 'src\VeeamAware.psm1'
    $jobs = 1..6 | ForEach-Object {
        Start-ThreadJob -ArgumentList $mod, $statePath, $id {
            param($m, $s, $i)
            Import-Module $m -Force; Set-VAStatePath $s; Add-VANotifiedSession $i
        }
    }
    $results = @($jobs | Receive-Job -Wait -AutoRemoveJob)
    Assert-Eq (@($results | Where-Object { $_ -eq $true }).Count) 1
}
It 'records a digest run under the digest name, not the mutex name' {
    Set-VAStatePath (Join-Path $tmp 'digest-mark.json')
    $at = [datetimeoffset]::new(2026, 3, 2, 8, 0, 0, [timespan]::Zero)
    Set-VADigestLastRun -Name 'daily' -At $at
    $d = (Read-VAState).digests
    Assert ([bool]$d['daily']) 'daily marker missing'
    Assert-Eq (ConvertTo-VADate $d['daily']).UtcDateTime $at.UtcDateTime
    Assert (-not $d.Contains('Global\VeeamAware-State')) 'marker landed under the mutex name'
    Set-VAStatePath (Join-Path $tmp 'state.json')
}
It 'drops a stray mutex-named digest marker when reading state' {
    $p = Join-Path $tmp 'digest-stray.json'
    '{"digests":{"daily":"2026-03-02T08:00:00Z","Global\\VeeamAware-State":"2026-03-02T08:00:00Z"}}' | Set-Content $p
    Set-VAStatePath $p
    $d = (Read-VAState).digests
    Assert ($d.Contains('daily')); Assert (-not $d.Contains('Global\VeeamAware-State')) 'stray key kept'
    Set-VAStatePath (Join-Path $tmp 'state.json')
}
It 'a running session is reportable only with -AnyState, and odd objects do not throw' {
    $run = [pscustomobject]@{ id = 's1'; jobId = [guid]::NewGuid().ToString(); state = 'Working'; sessionType = 'BackupJob' }
    Assert (-not (Test-VAReportableSession $run)); Assert (Test-VAReportableSession $run -AnyState)
    Assert (Test-VAReportableSession ([pscustomobject]@{ jobId = [guid]::NewGuid().ToString(); state = 'Stopped'; sessionType = 'BackupJob' }))
    Assert (-not (Test-VAReportableSession ([pscustomobject]@{ jobId = [guid]::NewGuid().ToString(); state = 'Working'; sessionType = 'Infrastructure' }) -AnyState)) 'infrastructure session'
    Assert (Test-VAReportableSession ([pscustomobject]@{ jobId = [guid]::NewGuid().ToString(); state = 'Stopped' })) 'missing sessionType'
    Assert (-not (Test-VAReportableSession ([pscustomobject]@{ state = 'Stopped' }))) 'missing jobId'
    Assert (-not (Test-VAReportableSession ([pscustomobject]@{ jobId = [guid]::NewGuid().ToString() }))) 'missing state'
    Assert (-not (Test-VAReportableSession $null))
}
It 'job patterns with [ ] match the literal name, and wildcards still work' {
    Assert (Test-VAJobMatch @{ jobs = @('SQL [Prod]') } 'SQL [Prod]' 'BackupJob')
    Assert (-not (Test-VAJobMatch @{ jobs = @('SQL [Prod]') } 'SQL X' 'BackupJob'))
    Assert (-not (Test-VAJobMatch @{ exclude = @('SQL [Prod]') } 'SQL [Prod]' 'BackupJob')) 'excluded literal name'
    Assert (Test-VAJobMatch @{ jobs = @('SQL*') } 'SQL [Prod]' 'BackupJob')
    Assert (Test-VAJobMatch @{ jobs = @('SQL [PQ]rod') } 'SQL Prod' 'BackupJob')
}
It 'a malware event without a detection time still builds' {
    $e = New-VAMalwareAlertEvent ([pscustomobject]@{ id = 'm1'; type = 'EncryptedData'; machine = [pscustomobject]@{ displayName = 'fs-01' } })
    Assert ($e.markdown -match 'Detected: —') 'detected line'
    Assert-Eq $e.details.eventId 'm1'
}
It 'exposes the remembered-ids cap to the watcher' {
    Assert-Eq (Get-VAMaxRemembered) 2000
}

Write-Host 'Session report'
$session = New-MockSession -Name 'Prod VMs' -Result 'Warning' -Message '1 of 4 VMs processed with warnings'
$tasks = @(
    New-MockTask 'sql-01' 'Success' 120
    New-MockTask 'sql-02' 'Warning' 80 'Changed block tracking cannot be enabled: snapshot exists'
    New-MockTask 'web_01*' 'Failed' 20 'Failed to connect to guest agent. Error: The RPC server is unavailable.'
    New-MockTask 'dc-01' 'Success' 60
)
$summary = Get-VASessionSummary -Session $session -TaskSessions $tasks -Log (New-MockLog)
It 'sums task stats' { Assert-Eq (Format-VASize $summary.Processed) '280 GB'; Assert ($summary.Rate -gt 0) }
It 'reads the bottleneck from the log' { Assert-Eq $summary.Bottleneck 'Source' }
It 'collects warning/error log lines' { Assert-Eq $summary.ProblemLog.Count 2 }
It 'builds an embed within Discord limits' {
    $c = New-MockConfig; $c.notifications.objectDetail = 'problems'
    $e = New-VASessionEmbeds -Config $c -Summary $summary
    Assert-DiscordLimits $e | Out-Null
    Assert ($e[0].color -eq 0xF0B232) 'warning colour'
    Assert ($e[0].author.name -match '^BACKUP JOB · ') 'author line'
    Assert-Eq $e[0].thumbnail.url 'attachment://status-warning.png'
    Assert ($e[0].description -match '\*\*WARNING\*\*') 'status word'
    Assert ($e[0].description -match '> \*\*web\\_01\\\*\*\*') 'issue quote names the object, markdown escaped'
    $objects = $e[0].fields | Where-Object name -like 'Objects*'
    Assert ($objects.value -match 'web_01\*') 'object table shows the raw name (code block)'
    Assert ($objects.value -notmatch 'dc-01') 'successful object listed in problems mode'
    Assert ($objects.value -match '^```ansi') 'ANSI block'
    $samples.Add(@{ Content = ''; Embeds = $e })
}
It 'success report: six stats, all objects, repository bar' {
    $ok = Get-VASessionSummary -Session (New-MockSession -Name 'Web' -Result 'Success') -TaskSessions @(New-MockTask 'web-01'; New-MockTask 'web-02')
    $ok | Add-Member -NotePropertyName Repository -NotePropertyValue (Get-VARepositoryInfo (New-MockRepo 'NAS' 5000 2900)) -Force
    $e = New-VASessionEmbeds -Config $config -Summary $ok
    Assert-DiscordLimits $e | Out-Null
    Assert-Eq $e[0].title 'Web'
    Assert (@($e[0].fields | Where-Object inline).Count -ge 3) 'stat grid'
    $obj = ($e[0].fields | Where-Object name -like 'Objects*')
    Assert-Eq $obj.name 'Objects · 2/2 OK'
    Assert ($obj.value -match '58% · 2\.83/4\.88 TB') 'repository bar on success'
    $repoRow = ($obj.value -split "`n" | Where-Object { $_ -like 'repo*' }) -replace "$([char]27)\[[\d;]*m", ''
    Assert ($repoRow.Length -le 38) "repository row fits beside the badge ($($repoRow.Length) chars)"
    # Worst cases: every unit, totals just under the next unit, 0%, 100% and odd fractions.
    foreach ($capGB in 0.5, 9.99, 10, 99.9, 100, 999, 1023.9, 1024, 10240, 102399, 1048575, 10485760) {
        foreach ($pct in 0, 0.4, 7.77, 50, 99.6, 100) {
            $row = Format-VARepositoryBar (Get-VARepositoryInfo (New-MockRepo 'x' $capGB ($capGB * $pct / 100))) $false
            Assert ($row.Length -le 38) "row too long for $capGB GB at $pct%: '$row' ($($row.Length))"
        }
    }
    $samples.Add(@{ Content = ''; Embeds = $e })
}
It 'failure report: history fields, no repository bar' {
    $f = Get-VASessionSummary -Session (New-MockSession -Name 'Prod' -Result 'Failed') -TaskSessions @(New-MockTask 'sql-01' 'Failed' 10 'Disk full')
    $now = [datetimeoffset]::UtcNow
    $h = @(
        [pscustomobject]@{ id = 'h1'; result = 'Failed'; endTime = $now.AddDays(-1) }
        [pscustomobject]@{ id = 'h2'; result = 'Failed'; endTime = $now.AddDays(-2) }
        [pscustomobject]@{ id = 'h3'; result = 'Success'; endTime = $now.AddDays(-3) }
    )
    Add-VAHistoryContext -Summary $f -History $h | Out-Null
    Assert-Eq $f.FailStreak 3; Assert-Eq ($f.Recent -join ',') 'Success,Failed,Failed,Failed'
    $e = New-VASessionEmbeds -Config $config -Summary $f
    $fact = { param($name) ($e[0].fields | Where-Object name -eq $name).value }
    $line = ($e[0].description -split "`n")[0]
    Assert ($line -match '🟩🟥🟥🟥') "the status line carries the strip like every other job card: $line"
    Assert ($line -match '3rd failure in a row') "streak beside the strip: $line"
    Assert (-not ($e[0].fields | Where-Object name -in 'Recent runs', 'In a row')) 'no history facts'
    Assert ((($e[0].fields | Where-Object name -eq 'Last success').value) -match '^<t:\d+:R>$') 'last success time'
    Assert ($e[0].description -match 'Disk full') 'error quoted'
    Assert-Eq $e[0].thumbnail.url 'attachment://status-failed.png'
}
$agentFailLog = @(   # WS-EXAMPLE-01 after the VBR 13.1 upgrade, as Veeam logged it
    [pscustomobject]@{ id = 1; status = 'Succeeded'; title = 'Job started at 11/6/2026 11:32:49 PM' }
    [pscustomobject]@{ id = 2; status = 'Succeeded'; title = 'Backup agent WS-EXAMPLE-01.corp.example requires upgrade' }
    [pscustomobject]@{ id = 3; status = 'Warning'; title = 'Server 192.0.2.20 has an outdated Data Mover service version.' }
    [pscustomobject]@{ id = 4; status = 'Failed'; title = 'Processing WS-EXAMPLE-01.corp.example Error: Failed to connect to agent at 192.0.2.20. Rescan the machine and try again.' }
    [pscustomobject]@{ id = 5; status = 'Failed'; title = 'Job finished with error at 11/6/2026 11:33:37 PM' }
)
$agentFailTask = [pscustomobject]@{ id = 't1'; name = 'WS-EXAMPLE-01.corp.example'; state = 'Stopped'; objectId = 'a1b2c3d4'
    result = [pscustomobject]@{ result = 'Failed'; message = 'Task failed. Error: Failed to connect to agent at 192.0.2.20. Rescan the machine and try again.' } }
It 'agent failure: the log line that explains it is quoted before the symptom' {
    $f = Get-VASessionSummary -Session (New-MockSession -Name 'WS-EXAMPLE-01' -Type 'AgentBackup' -Result 'Failed') -TaskSessions @($agentFailTask) -Log $agentFailLog
    Assert-Eq $f.Hints.Count 2
    Assert-Eq $f.Tasks[0].ObjectId 'a1b2c3d4'
    $d = (New-VASessionEmbeds -Config $config -Summary $f)[0].description
    $cause = $d.IndexOf('requires upgrade'); $symptom = $d.IndexOf('Failed to connect')
    Assert ($cause -ge 0 -and $symptom -gt $cause) $d
}
It 'agent failure: the protection group status says what to do' {
    $f = Get-VASessionSummary -Session (New-MockSession -Name 'WS-EXAMPLE-01' -Type 'AgentBackup' -Result 'Failed') -TaskSessions @($agentFailTask) -Log $agentFailLog
    $f.Agents = @([pscustomobject]@{ objectId = 'a1b2c3d4'; name = '192.0.2.20'; protectionGroup = 'Manually Added'; state = 'Online'
            agentStatus = 'UpgradeAvailable'; agentVersion = '13.1.1.700'; rebootRequired = $false })
    # Laid out like every other card: issue on the status line, version as a fact, fix as the note.
    $e = (New-VASessionEmbeds -Config $config -Summary $f)[0]
    $d = $e.description
    Assert ($d -notmatch 'out of date') 'the status line keeps its usual parts'
    Assert ($d -match '\n-# Upgrade the agent from the console: Inventory → Physical Infrastructure → Manually Added, right-click the computer → Upgrade\.$') $d
    Assert ($d -match '> \*\*WS-EXAMPLE-01.corp.example\*\*\n> Task failed') 'the error stays the quote'
    Assert ($d -notmatch 'requires upgrade') 'log hints are left out when the agent status already explains it'
    Assert-Eq (($e.fields | Where-Object name -eq 'Agent').value) '13.1.1.700 · out of date'
    $two = @($f.Agents[0], ([pscustomobject]@{ name = 'b'; agentStatus = 'UpgradeAvailable'; agentVersion = '13.1.1.700' }))
    Assert-Eq @(@(Get-VAAgentIssues $two) | Group-Object Issue).Count 1
    $f.Agents = $two
    Assert-Eq (((New-VASessionEmbeds -Config $config -Summary $f)[0].fields | Where-Object name -eq 'Agents').value) '2 out of date'
    Assert-Eq @(Get-VAAgentIssues @([pscustomobject]@{ name = 'ok'; state = 'Online'; agentStatus = 'Installed'; agentVersion = '13'; rebootRequired = $false })).Count 0
    Assert-Eq (Get-VAAgentIssues @([pscustomobject]@{ name = 'r'; state = 'Online'; agentStatus = 'Installed'; agentVersion = '13'; rebootRequired = $true })).Issue 'reboot pending'
}
It 'object rows fit beside the status badge' {
    $rows = @(
        [ordered]@{ status = 'Failed'; name = 'WS-EXAMPLE-01.corp.example'; size = '0 B'; duration = '' }
        [ordered]@{ status = 'Success'; name = 'a-much-longer-server-name.example.internal'; size = '12.4 GB'; duration = '1h 02m' }
    )
    foreach ($l in (Format-VAObjectTable -Rows $rows -Ansi $false)) { Assert ($l.Length -le 38) "too wide ($($l.Length)): $l" }
    $one = @(Format-VAObjectTable -Rows @($rows[0]) -Ansi $false)
    Assert-Eq $one[0] '✖ WS-EXAMPLE-01.corp.example  0 B'
}
It 'a success after warnings is not a recovery; after warnings and a failure it is, down since the failure' {
    $now = [datetimeoffset]::UtcNow
    $w = { param($id, $r, $hrs) [pscustomobject]@{ id = $id; result = $r; startTime = $now.AddHours(-$hrs - 1); endTime = $now.AddHours(-$hrs) } }
    $s = Get-VASessionSummary -Session (New-MockSession -Name 'Copy' -Result 'Success') -TaskSessions @(New-MockTask 'mx' 'Success' 60)
    Add-VAHistoryContext -Summary $s -History @((& $w 'w1' 'Warning' 24), (& $w 'w2' 'Warning' 48), (& $w 's' 'Success' 700)) | Out-Null
    Assert (-not $s.Recovered) 'warnings alone are not down'
    $e = New-VASessionEmbeds -Config $config -Summary $s
    Assert ($e[0].description -notmatch 'RECOVERED|down') "description: $($e[0].description)"
    $s = Get-VASessionSummary -Session (New-MockSession -Name 'Copy' -Result 'Success') -TaskSessions @(New-MockTask 'mx' 'Success' 60)
    Add-VAHistoryContext -Summary $s -History @((& $w 'w1' 'Warning' 24), (& $w 'f' 'Failed' 48), (& $w 'w2' 'Warning' 72), (& $w 's' 'Success' 700)) | Out-Null
    Assert $s.Recovered 'failure then success recovers'
    Assert ([Math]::Abs($s.DownFor.TotalHours - 48) -lt 1) "down for $($s.DownFor)"
}

It 'compares with the usual run and reports recovery' {
    $now = [datetimeoffset]::UtcNow
    $ok = Get-VASessionSummary -Session (New-MockSession -Name 'Web' -Result 'Success') -TaskSessions @(New-MockTask 'web-01' 'Success' 600)
    $h = @(
        [pscustomobject]@{ id = 'a'; result = 'Failed'; startTime = $now.AddHours(-26); endTime = $now.AddHours(-25) }
        foreach ($i in 2..6) { [pscustomobject]@{ id = "s$i"; result = 'Success'; startTime = $now.AddDays(-$i).AddMinutes(-10); endTime = $now.AddDays(-$i); transferredBytes = 10GB } }
    )
    Add-VAHistoryContext -Summary $ok -History $h | Out-Null
    Assert $ok.Recovered 'recovered'; Assert-Eq $ok.UsualTransferred (10GB)
    $e = New-VASessionEmbeds -Config $config -Summary $ok
    Assert ($e[0].description -match '\*\*RECOVERED\*\*') 'recovered label'
    Assert ($e[0].description -match 'down\s\d') 'down time'
    Assert ((($e[0].fields | Where-Object name -eq 'Transferred').value) -match '▲ \d+(\.\d)?× usual') 'transfer jump flagged'
    Assert ((($e[0].fields | Where-Object name -eq 'Duration').value) -match 'usual 10m|× usual') 'usual duration'
    Assert-Eq (Format-VAUsualDelta (11GB) (10GB) 3 256MB) ''
}
It 'repository trend from daily readings' {
    $sp = Join-Path $tmp 'trend-state.json'; Set-VAStatePath $sp
    $info = Get-VARepositoryInfo (New-MockRepo 'NAS' 1000 200)
    foreach ($d in 0..6) { Add-VARepositoryReadings -Infos @([pscustomobject]@{ Id = $info.Id; FreeGB = 200 + 10 * (6 - $d); CapacityGB = 1000; PercentFree = 20 }) -At ([datetimeoffset]::UtcNow.AddDays($d - 6)) }
    $tr = Get-VARepositoryTrend -Info $info
    Assert-Eq $tr.DaysToFull 20; Assert-Eq $tr.PercentPerDay -1
    Assert-Eq (Format-VARepositoryTrend ([pscustomobject]@{ Trend = $tr })) '−1%/day · full in ~20 days'
    Assert-Eq @((Read-VAState).repositorySpace[$info.Id]).Count 7
}
It 'badges and ANSI can be turned off' {
    $c = New-MockConfig; $c.discord.statusBadges = $false; $c.discord.ansiColors = $false
    $e = New-VASessionEmbeds -Config $c -Summary $summary
    Assert (-not $e[0].Contains('thumbnail')) 'no thumbnail'
    Assert ($e[0].title -match '^⚠️ ') 'emoji in title when there is no badge'
    Assert ((($e[0].fields | Where-Object name -like 'Objects*').value) -notmatch [char]27) 'no escape codes'
}
It 'badge images are attached to the message' {
    $files = Get-VADiscordAttachments @((New-VAEmbed -Title 'x' -ThumbnailUrl 'attachment://status-success.png'))
    Assert-Eq $files.Count 1
    Assert (Test-Path $files[0]) 'badge file shipped'
    $body = New-VADiscordBody -Json '{"embeds":[]}' -Files $files
    Assert ($body -is [System.Net.Http.MultipartFormDataContent]) 'multipart when attaching'
}
It 'survives a session with no tasks, logs or stats' {
    $bare = [pscustomobject]@{ id = 'x'; name = 'Empty'; sessionType = 'SureBackup'; state = 'Stopped'; result = [pscustomobject]@{ result = 'Failed' } }
    $e = New-VASessionEmbeds -Config $config -Summary (Get-VASessionSummary -Session $bare)
    Assert-DiscordLimits $e | Out-Null
}
It 'truncates huge object lists' {
    $c = New-MockConfig; $c.notifications.objectDetail = 'all'; $c.notifications.maxObjects = 500
    $many = 1..400 | ForEach-Object { New-MockTask "vm-$_-with-a-rather-long-name" 'Failed' 1 ('Something went badly wrong ' * 8) }
    $e = New-VASessionEmbeds -Config $c -Summary (Get-VASessionSummary -Session $session -TaskSessions $many)
    Assert-DiscordLimits $e | Out-Null
}

Write-Host 'Alerts'
It 'repository levels and embed' {
    $rc = $config.watch.repositories
    Assert-Eq (Get-VARepositoryLevel (Get-VARepositoryInfo (New-MockRepo 'a' 1000 500)) $rc) 'ok'
    Assert-Eq (Get-VARepositoryLevel (Get-VARepositoryInfo (New-MockRepo 'b' 1000 120)) $rc) 'warning'
    Assert-Eq (Get-VARepositoryLevel (Get-VARepositoryInfo (New-MockRepo 'c' 1000 30)) $rc) 'critical'
    Assert-Eq (Get-VARepositoryLevel (Get-VARepositoryInfo (New-MockRepo 'd' 1000 900 $false)) $rc) 'offline'
    Assert-Eq (Get-VARepositoryLevel (Get-VARepositoryInfo ([pscustomobject]@{ id = 'e'; name = 'S3' })) $rc) 'ok'
    $own = [pscustomobject]@{ warnPercentFree = 30; criticalPercentFree = 12 }
    Assert-Eq (Get-VASpaceLevel 25 $own) 'warning'
    Assert-Eq (Get-VASpaceLevel 12 $own) 'critical'
    Assert-Eq (Get-VASpaceLevel 31 $own) 'ok'
    # Card bars colour at the configured levels, not fixed ones.
    $mod = Get-Module VeeamAware
    $saved = & $mod { Get-Variable -Name VAActiveConfig -Scope Script -ValueOnly -ErrorAction SilentlyContinue }
    try {
        & $mod { param($r) $script:VAActiveConfig = [pscustomobject]@{ watch = [pscustomobject]@{ repositories = $r } } } $own
        $i = Get-VARepositoryInfo (New-MockRepo 'r' 1000 250)
        Assert-Eq (& $mod { param($i) Get-VATeamsSpaceColor $i } $i) 'Warning'
        Assert-Eq ((& $mod { param($i) Format-VARepositoryBar $i $true } $i) -match '\[2;33m') $true   # ANSI yellow
    }
    finally { & $mod { param($v) $script:VAActiveConfig = $v } $saved }
    $e = New-VARepositoryEmbed -Info (Get-VARepositoryInfo (New-MockRepo 'Primary ReFS' 20000 900)) -Level 'critical' -PreviousLevel 'warning'
    Assert-DiscordLimits @($e) | Out-Null
    $samples.Add(@{ Content = ''; Embeds = @($e) })
}
It 'malware embed' {
    $ev = [pscustomobject]@{ id = 7; type = 'EncryptedData'; severity = 'Suspicious'; state = 'Created'; source = 'InlineScan'
        detectionTimeUtc = [datetimeoffset]::UtcNow.ToString('o'); machine = [pscustomobject]@{ displayName = 'fs-01' }; details = 'Encrypted files detected: 1,432' }
    $e = New-VAMalwareEmbed $ev
    Assert-DiscordLimits @($e) | Out-Null
    Assert ($e.title -match 'fs-01')
    $samples.Add(@{ Content = ''; Embeds = @($e) })
}
It 'analyzer and four-eyes embeds' {
    $e1 = New-VAAnalyzerEmbed -NewViolations @([pscustomobject]@{ id = 'a'; bestPractice = 'MFA is enabled for backup console'; status = 'Violation' }) -TotalViolations 3 -LastRun ([pscustomobject]@{ endTime = [datetimeoffset]::UtcNow.ToString('o') })
    $e2 = New-VAAuthorizationEmbed ([pscustomobject]@{ id = 'r1'; name = 'Delete backup'; state = 'Pending'; initiatedBy = 'CORP\\alice'; creationTime = [datetimeoffset]::UtcNow.ToString('o') })
    Assert-DiscordLimits @($e1, $e2) | Out-Null
}
It 'analyzer findings read as plain problems' {
    Assert-Eq (Get-VAAnalyzerFinding ([pscustomobject]@{ id = 'FirewallEnabled'; bestPractice = 'Firewall Enabled' })) 'Windows Firewall is off'
    Assert-Eq (Get-VAAnalyzerFinding ([pscustomobject]@{ id = 'x'; bestPractice = 'LLMNR disabled' })) 'LLMNR is enabled'
    Assert-Eq (Get-VAAnalyzerFinding ([pscustomobject]@{ id = 'OsMfaTlsCheckRequired' })) 'Not met: OS MFA TLS Check Required'
    Assert-Eq (Get-VAAnalyzerFinding ([pscustomobject]@{ id = 'NewCheck'; bestPractice = 'Some new check' })) 'Not met: Some new check'
    $v = @([pscustomobject]@{ id = 'NetBiosDisabled'; bestPractice = 'Net Bios Disabled'; status = 'Violation' })
    $open = New-VAAnalyzerReport -NewViolations $v -TotalViolations 1 -LastRun $null -AllOpen
    Assert ($open.label -eq '1 OPEN FINDING') "label: $($open.label)"
    Assert ((New-VAAnalyzerReport -NewViolations $v -TotalViolations 4 -LastRun $null).label -eq '1 NEW FINDING') 'new label'
    $evt = New-VAAnalyzerAlertEvent -NewViolations $v -AllViolations $v -LastRun $null -AllOpen
    Assert ($evt.markdown -notmatch '\(new\)') 'all-open event marks nothing as new'
}

Write-Host 'Digest'
It 'builds a digest with agents, jobs, repos and malware' {
    $agents = foreach ($i in 1..30) {
        $r = if ($i % 11 -eq 0) { 'Failed' } elseif ($i % 7 -eq 0) { 'Warning' } else { 'Success' }
        $s = New-MockSession -Name ("Laptops policy {0}" -f ($i % 3)) -Type 'AgentPolicy' -Result $r -MinutesAgo ($i * 30)
        $t = 1..8 | ForEach-Object { New-MockTask "LT-$i-$_" $(if ($_ -eq 3 -and $r -ne 'Success') { $r } else { 'Success' }) 15 'Network path not found' }
        Get-VASessionSummary -Session $s -TaskSessions $t
    }
    $other = 1..40 | ForEach-Object { New-MockSession -Name "Job $($_ % 12)" -Type $(if ($_ % 2) { 'BackupJob' } else { 'BackupCopyJob' }) -Result $(if ($_ -eq 5) { 'Failed' } else { 'Success' }) -MinutesAgo ($_ * 20) }
    $repos = @((New-MockRepo 'Primary ReFS' 20000 2500), (New-MockRepo 'Hardened Linux' 50000 31000), (New-MockRepo 'Old NAS' 4000 100 $false))
    $mw = @([pscustomobject]@{ id = 1; type = 'EncryptedData'; machine = [pscustomobject]@{ displayName = 'fs-01' }; detectionTimeUtc = [datetimeoffset]::UtcNow.ToString('o') })
    $e = New-VADigestEmbeds -Config $config -From ([datetimeoffset]::UtcNow.AddHours(-24)) -To ([datetimeoffset]::UtcNow) `
        -AgentSummaries @($agents) -OtherSessions @($other) -Repositories @($repos | ForEach-Object { Get-VARepositoryInfo $_ }) -MalwareEvents $mw -AnalyzerViolations 2
    $batches = Assert-DiscordLimits $e
    Assert ($e[0].description -match '\*\*FAILED\*\*') 'overall status should be Failed'
    Assert-Eq $e[0].thumbnail.url 'attachment://status-failed.png'
    Assert ((($e | ForEach-Object { $_.description }) -join "`n") -match 'LT-11-3') 'failed machine listed'
    $samples.Add(@{ Content = ''; Embeds = $e })
}
It 'digest leads with what needs attention and collapses healthy jobs' {
    $to = [datetimeoffset](Get-Date).Date.AddHours(12)   # local midday: "30 minutes ago" stays today
    $other = @(1..6 | ForEach-Object { New-MockSession -Name "Job $_" -Result 'Success' -MinutesAgo 60 -Now $to })
    $other += New-MockSession -Name 'Prod' -Result 'Failed' -MinutesAgo 30 -Now $to
    $hist = @(1..3 | ForEach-Object { $s = New-MockSession -Name 'Prod' -Result 'Failed' -MinutesAgo (1440 * $_) -Now $to; $s.id = "old$_"; $s })
    $hist += & { $s = New-MockSession -Name 'Prod' -Result 'Success' -MinutesAgo (1440 * 4) -Now $to; $s.id = 'old4'; $s }
    $r = New-VADigestReport -Config $config -From $to.AddDays(-1) -To $to -OtherSessions $other -HistorySessions $hist -AnalyzerViolations 20 -PreviousAnalyzerViolations 19
    Assert-Eq $r.title '1 job needs attention'; Assert-Eq $r.status 'failed'
    Assert ((Format-VAParts $r.quotes[0].parts) -match 'failed 4 runs in a row') "streak: $(Format-VAParts $r.quotes[0].parts)"
    $h = $r.sections | Where-Object { $_.type -eq 'history' }
    Assert-Eq @($h.rows).Count 1; Assert-Eq $h.rollup.count 6
    Assert-Eq ($h.rows[0].history -join ',') 'None,None,Success,Failed,Failed,Failed,Failed'
    Assert ((($r.sections | Where-Object { $_.type -eq 'text' }).lines -join ' ') -match '1 new analyzer finding \(20 open\)') 'analyzer delta'
    $e = ConvertTo-VADiscordEmbeds $r
    Assert-Eq @($e).Count 1
    Assert-DiscordLimits $e | Out-Null
    $ok = New-VADigestReport -Config $config -From $to.AddDays(-1) -To $to -OtherSessions @($other | Select-Object -First 6)
    Assert-Eq $ok.title 'All 6 sessions succeeded'; Assert-Eq $ok.label 'HEALTHY'
}
It 'digest with nothing to report' {
    $e = New-VADigestEmbeds -Config $config -From ([datetimeoffset]::UtcNow.AddHours(-24)) -To ([datetimeoffset]::UtcNow)
    Assert-DiscordLimits $e | Out-Null
}
It 'digest: an agent job whose last run failed before any machine ran is failed, not recovered' {
    $to = [datetimeoffset](Get-Date).Date.AddHours(12)
    $good = New-MockSession -Name 'Laptops' -Type 'AgentPolicy' -Result 'Success' -MinutesAgo 300 -Now $to; $good.id = 'a1'
    $bad = New-MockSession -Name 'Laptops' -Type 'AgentPolicy' -Result 'Failed' -MinutesAgo 30 -Now $to; $bad.id = 'a2'
    $agents = @(
        (Get-VASessionSummary -Session $good -TaskSessions @((New-MockTask 'LT-1' 'Success' 5), (New-MockTask 'LT-2' 'Success' 5)))
        (Get-VASessionSummary -Session $bad -TaskSessions @())
    )
    $r = New-VADigestReport -Config $config -From $to.AddDays(-1) -To $to -AgentSummaries $agents
    Assert-Eq $r.status 'failed'
    Assert ((Format-VAParts $r.quotes[0].parts) -notmatch 'recovered') "parts: $(Format-VAParts $r.quotes[0].parts)"
}
It 'digest: many failures still fit Teams and say how many were left out on Discord' {
    $to = [datetimeoffset](Get-Date).Date.AddHours(12)
    $other = @(1..60 | ForEach-Object { $s = New-MockSession -Name ("Job {0:d2} with a fairly long name" -f $_) -Result 'Failed' -MinutesAgo 30 -Now $to
            $s.result.message = 'Unable to allocate processing resources. Error: repository is unavailable, the share cannot be reached ' * 3; $s })
    $healthy = @(1..60 | ForEach-Object { New-MockSession -Name ("Healthy job {0:d2}" -f $_) -Result 'Success' -MinutesAgo 60 -Now $to })
    $r = New-VADigestReport -Config $config -From $to.AddDays(-1) -To $to -OtherSessions @($other + $healthy)
    $json = New-VATeamsPayload -Report $r
    Assert ([Text.Encoding]::UTF8.GetByteCount($json) -le 26000) "Teams payload is $([Text.Encoding]::UTF8.GetByteCount($json)) bytes"
    Assert ($json -match 'and \d+ more') 'Teams does not say how many quotes were left out'
    $e = ConvertTo-VADiscordEmbeds $r
    Assert-DiscordLimits $e | Out-Null
    Assert ($e[0].description -match '…and \d+ more') 'Discord quotes cut without a count'
}
It 'Discord tables say how many lines were left out' {
    $lines = @(1..200 | ForEach-Object { "row $_ " + ('x' * 20) })
    $f = @(New-VACodeFields -Name 'Jobs' -Lines $lines -Ansi $false)
    Assert-Eq $f.Count 3
    Assert ($f[2].value -match 'and \d+ more lines not shown') $f[2].value
    foreach ($x in $f) { Assert ($x.value.Length -le 1024) "field is $($x.value.Length) chars" }
}
It 'digest catch-up: 47h and 49h since the last run both cover two periods at most' {
    $d = [pscustomobject]@{ name = 'daily'; schedule = [pscustomobject]@{ every = 'day'; at = '08:00' } }
    $now = [datetimeoffset]::new(2026, 3, 10, 12, 0, 0, [timespan]::Zero)
    $r = Get-VADigestDue -Digest $d -LastRun $now.AddHours(-47) -Now $now -TimeZone ([TimeZoneInfo]::Utc)
    Assert $r.Due; Assert-Eq $r.From.UtcDateTime $now.AddHours(-47).UtcDateTime
    $r = Get-VADigestDue -Digest $d -LastRun $now.AddHours(-49) -Now $now -TimeZone ([TimeZoneInfo]::Utc)
    Assert $r.Due; Assert-Eq $r.From.UtcDateTime $now.AddHours(-48).UtcDateTime
    $r = Get-VADigestDue -Digest $d -LastRun $now.AddDays(-30) -Now $now -TimeZone ([TimeZoneInfo]::Utc)
    Assert-Eq $r.From.UtcDateTime $now.AddHours(-48).UtcDateTime
}
It 'Get-VADueDigests: never run and stale ones are due, current and disabled ones are not' {
    $local = [datetimeoffset]::new([datetime]::Today.AddHours(9), [System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::Today.AddHours(9)))
    $now = $local.ToUniversalTime()
    $sched = @{ every = 'day'; at = '08:00' }
    $c = @{ digests = @(
            @{ name = 'fresh'; schedule = $sched }
            @{ name = 'current'; schedule = $sched }
            @{ name = 'stale'; schedule = $sched }
            @{ name = 'off'; schedule = $sched; enabled = $false }
        ) }
    $state = @{ digests = @{ current = $now.AddMinutes(-30).ToString('o'); stale = $now.AddHours(-20).ToString('o'); off = $now.AddDays(-3).ToString('o') } }
    $names = @(Get-VADueDigests -Config $c -State $state -Now $now | ForEach-Object { "$($_.name)" })
    Assert-Eq ($names -join ',') 'fresh,stale'
    Assert-Eq @(Get-VADueDigests -Config @{ digests = @() } -State $state -Now $now).Count 0
}

Write-Host 'REST client'
It 'follows pagination' {
    & (Get-Module VeeamAware) {
        $script:calls = 0
        function script:Invoke-VARest { param($Path, $Query) $script:calls++
            $start = [int]$Query.skip; $n = [Math]::Max(0, [Math]::Min([int]$Query.limit, 450 - $start))
            [pscustomobject]@{ data = @(for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ id = $start + $i } }); pagination = [pscustomobject]@{ total = 450 } } }
        $items = Get-VARestList -Path '/api/v1/sessions'
        if ($items.Count -ne 450 -or $script:calls -ne 3) { throw "got $($items.Count) items in $script:calls calls" }
    }
}
It 'WhatIf payload is valid JSON with mentions only on the first message' {
    $e = $samples[$samples.Count - 1].Embeds
    $json = @(Send-VADiscord -Config $config -Embeds $e -Content '<@111111111111111111>' -WhatIf | Where-Object { $_ -like '{*' })
    Assert ($json.Count -ge 1)
    $first = $json[0] | ConvertFrom-Json
    Assert-Eq $first.content '<@111111111111111111>'
    foreach ($j in $json | Select-Object -Skip 1) { Assert (-not ($j | ConvertFrom-Json).PSObject.Properties['content']) 'content repeated' }
    if ($ShowPayloads) { $json | ForEach-Object { Write-Host $_ } }
}
It 'session list keeps the newest sessions past the item cap and returns oldest first' {
    & (Get-Module VeeamAware) {
        # 6000 sessions on the server; ids 1..6000 = oldest..newest.
        function script:Invoke-VARest { param($Path, $Query)
            $all = 1..6000
            if ("$($Query.orderAsc)" -eq 'false') { [array]::Reverse($all) }
            $page = @($all | Select-Object -Skip ([int]$Query.skip) -First ([int]$Query.limit) | ForEach-Object { [pscustomobject]@{ id = $_ } })
            [pscustomobject]@{ data = $page; pagination = [pscustomobject]@{ total = 6000 } } }
        $s = @(Get-VARestSessions)
        if ($s.Count -lt 5000 -or $s.Count -gt 5200) { throw "got $($s.Count) sessions" }
        if ($s[-1].id -ne 6000) { throw "newest session dropped: last is $($s[-1].id)" }
        if ($s[0].id -ne 6000 - $s.Count + 1) { throw "not a contiguous newest window: first is $($s[0].id)" }
        $ids = @($s | ForEach-Object id)
        if ((@($ids | Sort-Object { [int]$_ }) -join ',') -ne ($ids -join ',')) { throw 'not oldest-first' }
    }
}
It 'a session that shifts onto two pages is listed once; items without an id are kept' {
    & (Get-Module VeeamAware) {
        # Newest first, as requested. Id 101 closes page 1 and opens page 2 (a session ended mid-read).
        $script:server = @(300..101) + @(101) + @(100..1)
        function script:Invoke-VARest { param($Path, $Query)
            $page = @($script:server | Select-Object -Skip ([int]$Query.skip) -First ([int]$Query.limit) | ForEach-Object { [pscustomobject]@{ id = $_ } })
            [pscustomobject]@{ data = $page; pagination = [pscustomobject]@{ total = $script:server.Count } } }
        $s = @(Get-VARestSessions)
        if ($s.Count -ne 300) { throw "got $($s.Count) sessions, expected 300" }
        if (@($s | Where-Object id -eq 101).Count -ne 1) { throw 'session 101 counted twice' }
        if ($s[0].id -ne 1 -or $s[-1].id -ne 300) { throw "order: $($s[0].id) .. $($s[-1].id)" }
        # No id to compare: both stay.
        $script:server = @(3, 2, 2, 1)
        function script:Invoke-VARest { param($Path, $Query)
            [pscustomobject]@{ data = @([pscustomobject]@{ id = 'a' }, [pscustomobject]@{ state = 'x' }, [pscustomobject]@{ state = 'x' }); pagination = [pscustomobject]@{ total = 3 } } }
        if (@(Get-VARestSessions).Count -ne 3) { throw 'items without an id were dropped' }
    }
}

Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force   # drop the REST mock
Set-VAStatePath (Join-Path $tmp 'targets-state.json')

Write-Host 'Targets'
$sigPath = Join-Path $tmp 'sig.json'
Save-VASecret -Secret (ConvertTo-SecureString 'shh' -AsPlainText -Force) -Path $sigPath
$tc = New-MockConfig
$tc.targets = @(
    [pscustomobject]@{ type = 'webhook'; name = 'hook'; url = 'https://hooks.example.com/veeam'; minSeverity = 'warning'; signingSecretFile = $sigPath }
)

It 'discord shorthand plus targets validate' {
    $errs = @(Test-VAConfig $tc); Assert ($errs.Count -eq 0) ($errs -join '; ')
    Assert-Eq ((Get-VATargets $tc | ForEach-Object name) -join ',') 'discord,hook'
}
It 'rejects an unknown target type' {
    $bad = New-MockConfig
    $bad.targets = @([pscustomobject]@{ type = 'pager'; name = 'x' })
    Assert (@(Test-VAConfig $bad | Where-Object { $_ -like '*unknown type*' }).Count -eq 1) 'unknown type accepted'
}

$failSummary = Get-VASessionSummary -Session (New-MockSession -Name 'Prod VMs' -Result 'Failed') -TaskSessions @(New-MockTask 'sql-01' 'Failed' 10 'Disk full') -Log (New-MockLog)
$failSummary.JobId = '11111111-2222-3333-4444-555555555555'
$okSummary = Get-VASessionSummary -Session (New-MockSession -Name 'Prod VMs' -Result 'Success') -TaskSessions @(New-MockTask 'sql-01')
$okSummary.JobId = $failSummary.JobId
$failEvt = New-VASessionEvent -Config $tc -Summary $failSummary
$okEvt = New-VASessionEvent -Config $tc -Summary $okSummary

It 'sends to several Discord channels, each with its own mentions and thread' {
    $mc = New-MockConfig
    $mc.targets = @([pscustomobject]@{ type = 'discord'; name = 'ops'; webhookUrl = 'https://discord.com/api/webhooks/222222222222222222/opsTOKEN'
            threadId = '333333333333333333'; username = 'Backup Ops'; mentions = [pscustomobject]@{ onFailure = @('<@&444444444444444444>') } })
    $errs = @(Test-VAConfig $mc); Assert ($errs.Count -eq 0) ($errs -join '; ')
    $ts = @(Get-VATargets $mc)
    Assert-Eq (($ts | ForEach-Object name) -join ',') 'discord,ops'   # the top-level block is not dropped
    $main = (@(Send-VATargetEvent -Config $mc -Target $ts[0] -Event $failEvt -WhatIf) | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json
    $ops = (@(Send-VATargetEvent -Config $mc -Target $ts[1] -Event $failEvt -WhatIf) | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json
    Assert-Eq $main.content '<@111111111111111111>'
    Assert-Eq $ops.content '<@&444444444444444444>'
    Assert-Eq $ops.username 'Backup Ops'
}
It 'skips the top-level Discord block once it is moved into targets' {
    $mc = New-MockConfig
    $mc.targets = @([pscustomobject]@{ type = 'discord'; name = 'main'; webhookUrl = $mc.discord.webhookUrl })
    Assert-Eq ((Get-VATargets $mc | ForEach-Object name) -join ',') 'main'
}
It 'explains a clash with the top-level Discord name' {
    $mc = New-MockConfig
    $mc.targets = @([pscustomobject]@{ type = 'discord'; name = 'discord'; webhookUrl = 'https://discord.com/api/webhooks/222222222222222222/other' })
    Assert (@(Test-VAConfig $mc | Where-Object { $_ -like '*give the other Discord target its own name*' }).Count -eq 1) 'no clash message'
}

# A session summary with job history, as Add-VASessionContext leaves it. -Prior is the earlier results, newest first; -Unknown = lookup failed.
function New-HistSummary([string]$Result, [string[]]$Prior = @(), [switch]$Unknown) {
    $s = Get-VASessionSummary -Session (New-MockSession -Name 'Prod VMs' -Result $Result) -TaskSessions @(New-MockTask 'sql-01')
    $hist = if ($Unknown) { $null } else { @($Prior | ForEach-Object { [pscustomobject]@{ id = [guid]::NewGuid().ToString(); result = $_; endTime = [datetimeoffset]::UtcNow.AddDays(-1).ToString('o') } }) }
    Add-VAHistoryContext -Summary $s -History $hist | Out-Null
    $s
}
It 'targets filter by severity, resolution and deferral; digests bypass minSeverity' {
    $t = @{}; foreach ($x in (Get-VATargets $tc)) { $t[$x.name] = $x }
    Assert (Test-VATargetWants $tc $t.discord $failEvt) 'discord wants failure'
    Assert (Test-VATargetWants $tc $t.discord $okEvt) 'discord wants success'
    Assert (Test-VATargetWants $tc $t.hook $okEvt) 'webhook gets resolutions'
    $warnOnly = New-VASessionEvent -Config $tc -Summary (New-HistSummary 'Success' 'Success', 'Success')
    Assert (-not $warnOnly.resolved) 'a routine success after a success is not a resolution'
    Assert (-not (Test-VATargetWants $tc $t.hook $warnOnly)) 'webhook minSeverity=warning drops plain successes'
    $deferred = New-VASessionEvent -Config $tc -Summary $okSummary -Deferred
    Assert (-not (Test-VATargetWants $tc $t.discord $deferred)) 'discord skips digest-only sessions'
    $t.hook.includeDeferred = $true
    Assert (Test-VATargetWants $tc $t.hook $deferred) 'includeDeferred receives them'
    $digest = New-VADigestEvent -Report (New-VAReport -Header 'x' -Title 'x') -From ([datetimeoffset]::UtcNow.AddDays(-1)) -To ([datetimeoffset]::UtcNow)
    Assert (Test-VATargetWants $tc $t.hook $digest) 'digest reaches a warning-only webhook it was addressed to'
    Assert-Eq ((Resolve-VADigestTargets $tc @{ targets = @('hook') }) -join ',') 'hook'
    Assert-Eq ((Resolve-VADigestTargets $tc @{ targets = @('*') }) -join ',') 'discord,hook'
}
It 'webhook body is the public schema with a valid HMAC' {
    & (Get-Module VeeamAware) {
        $script:captured = $null
        function script:Invoke-VAHttpJson { param($Method, $Uri, $Headers, $Body, $TimeoutSec, $Attempts) $script:captured = @{ Headers = $Headers; Body = $Body } }
    }
    $t = Get-VATargets $tc | Where-Object name -eq 'hook'
    Send-VAWebhookEvent -Target $t -Event $failEvt
    $c = & (Get-Module VeeamAware) { $script:captured }
    $doc = $c.Body | ConvertFrom-Json
    Assert-Eq $doc.schema 'veeamaware.event/v1'; Assert-Eq $doc.kind 'session'; Assert-Eq $doc.severity 'critical'
    Assert (-not $doc.PSObject.Properties['discord']) 'discord rendering leaked into webhook body'
    Assert-Eq $doc.details.objects[0].name 'sql-01'
    $h = [System.Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes('shh'))
    $ts = $c.Headers['X-VeeamAware-Timestamp']
    Assert ($ts -match '^\d{10}$' -and [math]::Abs([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$ts) -lt 60) "timestamp: $ts"
    $expected = 'sha256=' + [Convert]::ToHexString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes("$ts.$($c.Body)"))).ToLowerInvariant()
    Assert-Eq $c.Headers['X-VeeamAware-Signature'] $expected
}
It 'webhook secrets need https, except on the local network' {
    $v = (Get-VATargetType 'webhook').Validate
    $bad = @(& $v ([ordered]@{ type = 'webhook'; name = 'x'; url = 'http://hooks.example.com/in'; tokenFile = 'secrets\none.json' }) $null)
    Assert (@($bad | Where-Object { $_ -match 'https' }).Count) 'public http with a token is refused'
    foreach ($u in 'http://localhost:5678/x', 'http://192.168.1.20/x', 'http://10.0.0.5/x', 'http://172.20.1.1/x', 'http://n8n/x', 'http://n8n.local/x') {
        $r = @(& $v ([ordered]@{ type = 'webhook'; name = 'x'; url = $u; signingSecretFile = 'secrets\none.json' }) $null)
        Assert (-not @($r | Where-Object { $_ -match 'https' }).Count) "$u should be allowed"
    }
    $plain = @(& $v ([ordered]@{ type = 'webhook'; name = 'x'; url = 'http://hooks.example.com/in' }) $null)
    Assert (-not @($plain | Where-Object { $_ -match 'https' }).Count) 'http without secrets is allowed'
    $opt = @(& $v ([ordered]@{ type = 'webhook'; name = 'x'; url = 'http://hooks.corp.example/in'; tokenFile = 'secrets\none.json'; allowHttp = $true }) $null)
    Assert (-not @($opt | Where-Object { $_ -match 'https' }).Count) 'allowHttp lets it through'
    foreach ($u in 'http://[::1]/x', 'http://[fd12:3456::5]/x', 'http://[fe80::1]/x') { Assert (Test-VALocalUrl $u) "$u is local" }
    foreach ($u in 'http://[2001:db8::1]/x', 'http://192.0.2.10/x', 'http://hooks.corp.example/x') { Assert (-not (Test-VALocalUrl $u)) "$u is not local" }
}
It 'one failing target does not block the others' {
    & (Get-Module VeeamAware) {
        function script:Send-VADiscordEvent { param($Target, $Event, [switch]$WhatIf) throw 'discord down' }
        function script:Send-VAWebhookEvent { param($Target, $Event, $Context) }
    }
    Assert-Eq (Send-VAEvent -Config $tc -Event $failEvt) 1
}
It 'state migrates the pre-release digest marker' {
    $p = Join-Path $tmp 'legacy-state.json'
    '{"version":1,"lastDigestUtc":"2026-11-05T15:00:00Z","notifiedSessions":["x"]}' | Set-Content $p
    Set-VAStatePath $p
    $s = Read-VAState
    Assert-Eq $s.digests['daily'] '2026-11-05T15:00:00Z'
    Assert (-not $s.Contains('lastDigestUtc')) 'old marker kept'
    Set-VAStatePath (Join-Path $tmp 'targets-state.json')
}
$critCfg = New-MockConfig
$critCfg.targets = @([pscustomobject]@{ type = 'webhook'; name = 'crit'; url = 'https://hooks.example.com/veeam'; minSeverity = 'critical'; signingSecretFile = $sigPath })
$crit = Get-VATargets $critCfg | Where-Object name -eq 'crit'
It 'a critical-only target drops a routine success that follows a success' {
    $e = New-VASessionEvent -Config $critCfg -Summary (New-HistSummary 'Success' 'Success', 'Failed')
    Assert (-not $e.resolved) 'resolved'
    Assert (-not (Test-VATargetWants $critCfg $crit $e)) 'critical-only target received a routine success'
    Assert (Test-VATargetWants $critCfg $crit (New-VASessionEvent -Config $critCfg -Summary (New-HistSummary 'Failed' 'Success'))) 'failure dropped'
}
It 'a critical-only target gets a success that follows a failed or warning run, or unknown history' {
    foreach ($case in @(@('Failed'), @('Warning'))) {
        $e = New-VASessionEvent -Config $critCfg -Summary (New-HistSummary 'Success' $case)
        Assert ($e.resolved -and (Test-VATargetWants $critCfg $crit $e)) "success after $($case[0]) not delivered"
    }
    $e = New-VASessionEvent -Config $critCfg -Summary (New-HistSummary 'Success' -Unknown)
    Assert ($e.resolved -and (Test-VATargetWants $critCfg $crit $e)) 'unknown history not delivered'
    $crit.includeResolved = $false
    Assert (-not (Test-VATargetWants $critCfg $crit (New-VASessionEvent -Config $critCfg -Summary (New-HistSummary 'Success' 'Failed')))) 'includeResolved=false ignored'
}
It 'a hook may output any kind of object after delivering' {
    & (Get-Module VeeamAware) {
        Register-VATargetType -Type 'chatty' -Send {
            param($Target, $Event, $Context)
            $d = [System.Collections.Generic.Dictionary[string, string]]::new(); $d['ok'] = '1'; $i = [System.Collections.Generic.Dictionary[int, string]]::new()
            $null, 'text', 5, @(1, @(2)), @{ a = 1 }, $d, $i, [xml]'<a/>', [pscustomobject]@{ x = 1 } | Write-Output -NoEnumerate
        }
    }
    $cc = New-MockConfig; $cc.discord.webhookUrl = ''; $cc.targets = @([pscustomobject]@{ type = 'chatty'; name = 'chatty' }); $out = @{}
    Assert-Eq (Send-VAEvent -Config $cc -Event $failEvt -Outages $out) 1
    Assert-Eq $out['chatty'] 0
}
It 'a plugin whose Wants hook throws does not stop delivery to the other targets' {
    & (Get-Module VeeamAware) {
        $script:wantsSent = [System.Collections.Generic.List[string]]::new()
        Register-VATargetType -Type 'wantsboom' -Send { param($Target, $Event, $Context) $script:wantsSent.Add("$($Target.name)") } -Wants { param($Target, $Event) throw 'wants blew up' }
        Register-VATargetType -Type 'wantsok' -Send { param($Target, $Event, $Context) $script:wantsSent.Add("$($Target.name)") }
    }
    $wc = New-MockConfig
    $wc.targets = @([pscustomobject]@{ type = 'wantsboom'; name = 'bad' }, [pscustomobject]@{ type = 'wantsok'; name = 'good' })
    $bad = Get-VATargets $wc | Where-Object name -eq 'bad'
    Assert (-not (Test-VATargetWants $wc $bad $failEvt)) 'a throwing Wants hook should mean "not wanted"'
    Send-VAEvent -Config $wc -Event $failEvt | Out-Null
    $sent = @(& (Get-Module VeeamAware) { $script:wantsSent })
    Assert-Eq ($sent -join ',') 'good'
}
It 'a log title with an unbalanced [ does not break the failure card' {
    $log = @(
        [pscustomobject]@{ id = 1; status = 'Succeeded'; title = 'Agent [srv requires upgrade' }
        [pscustomobject]@{ id = 2; status = 'Failed'; title = 'Job finished with error' }
    )
    $task = [pscustomobject]@{ id = 't1'; name = 'srv'; state = 'Stopped'; result = [pscustomobject]@{ result = 'Failed'; message = 'Task failed. Error: Failed to connect.' } }
    $f = Get-VASessionSummary -Session (New-MockSession -Name 'WS' -Type 'AgentBackup' -Result 'Failed') -TaskSessions @($task) -Log $log
    Assert-Eq @($f.Hints).Count 1
    $r = New-VASessionReport -Config $config -Summary $f
    Assert (@($r.quotes | Where-Object { $_['text'] -like '*requires upgrade*' }).Count -eq 1) 'hint not quoted'
}
It 'a ``` in an object name does not break out of the Discord code block' {
    # Escaping moved from Format-VACodeBlock (fences only) to the lines, before they are packed into fields.
    $b = @(New-VACodeFields -Name 'x' -Lines @('vm```x  ok', 'plain') -Ansi $false)[0].value
    Assert-Eq ([regex]::Matches($b, '```').Count) 2
    Assert ($b.Contains('vm`' + [char]0x200B + '`')) 'the name was not kept readable'
}

Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force

Write-Host 'Target types and renderers'
$digestArgs = @{
    Config = $config; From = [datetimeoffset]::UtcNow.AddHours(-24); To = [datetimeoffset]::UtcNow
    AgentSummaries = @(Get-VASessionSummary -Session (New-MockSession -Name 'Laptops' -Type 'AgentPolicy' -Result 'Failed') -TaskSessions @(New-MockTask 'LT-1' 'Failed' 5 'Network path not found'))
    OtherSessions = @(New-MockSession -Name 'Prod VMs' -Result 'Success'); Repositories = @(Get-VARepositoryInfo (New-MockRepo 'NAS' 5000 2900))
}
It 'built-in types are registered' {
    Assert-Eq ((Get-VATargetType | ForEach-Object Type | Sort-Object) -join ',') 'discord,email,m365,teams,webhook'
    Assert (-not @(Get-VAPluginErrors).Count) 'plugin load errors'
}
It 'unknown types name the available ones' {
    $bad = New-MockConfig; $bad.targets = @([pscustomobject]@{ type = 'pager'; name = 'x' })
    Assert (@(Test-VAConfig $bad | Where-Object { $_ -like '*available: discord, email, m365, teams, webhook*' }).Count -eq 1) 'no type list'
}
It 'teams card: status band, local times, stays under the size limit' {
    $tt = [ordered]@{ type = 'teams'; name = 'teams'; url = 'https://example.webhook.office.com/x' }
    $tcfg = New-MockConfig; $tcfg.targets = @($tt)
    Assert (-not @(Test-VAConfig $tcfg).Count) ((Test-VAConfig $tcfg) -join '; ')
    $json = @(Send-VATargetEvent -Config $tcfg -Target $tt -Event $failEvt -WhatIf) -join ''
    $msg = $json | ConvertFrom-Json
    $card = $msg.attachments[0].content
    Assert-Eq $msg.attachments[0].contentType 'application/vnd.microsoft.card.adaptive'
    Assert-Eq $card.version '1.4'; Assert-Eq $card.body[0].style 'attention'
    Assert ($json -match '\{\{TIME\(\d{4}-\d\d-\d\dT[\d:]+Z\)\}\}') 'times use Adaptive Card TIME()'
    Assert ($json -match 'Disk full') 'error shown'
    $many = 1..400 | ForEach-Object { New-MockTask "vm-$_-with-a-rather-long-name" 'Failed' 1 ('Something went badly wrong ' * 8) }
    $c = New-MockConfig; $c.notifications.objectDetail = 'all'; $c.notifications.maxObjects = 500
    $big = New-VATeamsPayload -Report (New-VASessionReport -Config $c -Summary (Get-VASessionSummary -Session $session -TaskSessions $many))
    Assert ([Text.Encoding]::UTF8.GetByteCount($big) -le 28000) "teams payload is $([Text.Encoding]::UTF8.GetByteCount($big)) bytes"
    $d = New-VATeamsPayload -Report (New-VADigestReport @digestArgs) | ConvertFrom-Json
    $dj = $d.attachments[0].content.body | ConvertTo-Json -Depth 30
    Assert ($dj -match 'LT-1') 'digest lists the failed machine'
    # Flat coloured squares and a coloured bar, not Fluent emoji or plain monospace text.
    Assert ($dj -notmatch '🟩|🟥|🟨|⬛') 'no emoji squares'
    Assert ($dj -match '"RichTextBlock"') 'strips are rich text'
    Assert ($dj -match '"text":\s*"▰+"') 'repository bar is a coloured run'
}
It 'webhook body carries the neutral report, not routing hints' {
    & (Get-Module VeeamAware) { function script:Invoke-VAHttpJson { param($Method, $Uri, $Headers, $Body, $TimeoutSec, $Attempts) $script:captured = @{ Body = $Body } } }
    Send-VAWebhookEvent -Target ([ordered]@{ type = 'webhook'; name = 'h'; url = 'https://x.example/h' }) -Event $failEvt
    $doc = (& (Get-Module VeeamAware) { $script:captured }).Body | ConvertFrom-Json
    Assert-Eq $doc.report.schema 'veeamaware.report/v1'; Assert-Eq $doc.report.status 'failed'
    Assert-Eq $doc.report.sections[0].type 'objects'
    Assert (-not $doc.PSObject.Properties['mention']) 'mention leaked'
}
It 'plain-text rendering' {
    $txt = ConvertTo-VAPlainText -Report (New-VADigestReport @digestArgs)
    Assert ($txt -match '(?m)^Jobs · last 7 days$') 'section title'; Assert ($txt -match 'LT-1: Network path not found') 'machine detail'
    Assert ($txt -match '(?m)^1 job needs attention$') "headline: $txt"
    Assert ($txt -match 'NAS: 58% free') 'repository'
    Assert ($txt -notmatch '<t:|\{\{') 'no Discord or Teams markup'
}
It 'loads a plugin from VEEAMAWARE_PLUGIN_PATH and routes events to it' {
    $pdir = Join-Path $tmp 'plugins'; New-Item -ItemType Directory $pdir -Force | Out-Null
    Copy-Item (Join-Path $root 'docs\examples\textfile-target.ps1') $pdir
    $env:VEEAMAWARE_PLUGIN_PATH = $pdir
    try {
        Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force
        Assert ($null -ne (Get-VATargetType textfile)) 'textfile type not registered'
        $out = Join-Path $tmp 'notify.txt'
        $pc = New-MockConfig; $pc.discord.webhookUrl = ''
        $pc.targets = @([pscustomobject]@{ type = 'textfile'; name = 'file'; path = $out; minSeverity = 'warning' })
        Assert (-not @(Test-VAConfig $pc).Count) ((Test-VAConfig $pc) -join '; ')
        Assert-Eq (Send-VAEvent -Config $pc -Event (New-VASessionEvent -Config $pc -Summary $failSummary)) 1
        Assert ((Get-Content $out -Raw) -match 'Prod VMs') 'report written'
        $pc.targets = @([pscustomobject]@{ type = 'textfile'; name = 'file' })
        Assert (@(Test-VAConfig $pc | Where-Object { $_ -like "*'file': path is required*" }).Count -eq 1) 'plugin validation not run'
    }
    finally { Remove-Item Env:VEEAMAWARE_PLUGIN_PATH; Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force }
}
It 'code fields with ``` in names stay within 1024 characters and keep the closing fence' {
    $fence = '```'
    $lines = @(1..40 | ForEach-Object { "vm$fence$_$fence-$('n' * 20)$fence" })
    $fields = @(New-VACodeFields -Name 'Jobs' -Lines $lines -Ansi $false)
    Assert ($fields.Count -ge 2) "expected the lines to spill into several fields, got $($fields.Count)"
    foreach ($f in $fields) {
        Assert ($f.value.Length -le 1024) "field is $($f.value.Length) chars"
        Assert ($f.value.EndsWith($fence)) 'closing fence lost'
        Assert (([regex]::Matches($f.value, '```')).Count -eq 2) 'a name closed the block early'
    }
    Assert-DiscordLimits @([ordered]@{ title = 't'; fields = $fields }) | Out-Null
}
It 'a multi-line note is small print on every line' {
    $rep = New-VADigestReport @digestArgs
    $rep.note = "Watcher is stale.`nVersion 13.0.1 is available."
    $emb = @(ConvertTo-VADiscordEmbeds -Report $rep)
    $lines = @($emb[0].description -split "`n")
    Assert ($lines -contains '-# Watcher is stale.') "first line: $($emb[0].description)"
    Assert ($lines -contains '-# Version 13.0.1 is available.') "second line: $($emb[0].description)"
}
It 'a Discord username Discord refuses is replaced, so alerts still post' {
    $name = { param($u) $c = @{ discord = @{ webhookUrl = 'https://discord.com/api/webhooks/1/aaa'; username = $u } }
        $e = @([ordered]@{ title = 't'; description = 'd' })
        @(Send-VADiscord -Config $c -Embeds $e -WhatIf 3>$null 4>$null 6>$null | Where-Object { $_ -like '{*' } | ForEach-Object { ($_ | ConvertFrom-Json).username }) }
    Assert-Eq (& $name 'Veeam Discord Bot') 'VeeamAware'
    Assert-Eq (& $name ('x' * 81)) 'VeeamAware'
    Assert-Eq (& $name 'Backups') 'Backups'
    Assert-Eq (& $name '') 'VeeamAware'
}

It 'job history leaves out runs that finished after the session' {
    $now = [datetimeoffset]::UtcNow
    $run = { param($id, $r, $hoursAgo) [pscustomobject]@{ id = $id; result = $r; startTime = $now.AddHours(-$hoursAgo - 1); endTime = $now.AddHours(-$hoursAgo) } }
    $at = { param($result, $hoursAgo) $x = Get-VASessionSummary -Session (New-MockSession -Result $result -MinutesAgo (60 * $hoursAgo) -Now $now); $x }
    # An older success followed by a failure: not a recovery, and no negative "down" time.
    $s = & $at 'Success' 10
    Add-VAHistoryContext -Summary $s -History @((& $run 'later' 'Failed' 2), (& $run 'ok' 'Success' 30)) | Out-Null
    Assert (-not $s.Recovered) 'later failure counted as the past'; Assert ($null -eq $s.DownFor) "DownFor $($s.DownFor)"
    Assert-Eq ($s.Recent -join ',') 'Success,Success'
    # An older failure followed by a success: last success is the one before it.
    $s = & $at 'Failed' 10
    Add-VAHistoryContext -Summary $s -History @((& $run 'later' 'Success' 2), (& $run 'ok' 'Success' 30), [pscustomobject]@{ id = 'nodate'; result = 'Failed' }) | Out-Null
    Assert ($s.LastSuccess -lt $s.End) 'last success is later than the failure'
    Assert-Eq $s.Recent.Count 3   # entries without an end time are kept
    # A -Force send of an old session with only newer runs on record: history unknown.
    $s = & $at 'Failed' 720
    Add-VAHistoryContext -Summary $s -History @((& $run 'a' 'Success' 2), (& $run 'b' 'Failed' 30)) | Out-Null
    Assert (-not $s.HistoryKnown) 'history should be unknown'; Assert-Eq @($s.Recent).Count 0; Assert-Eq $s.FailStreak 0
    $e = New-VASessionEmbeds -Config $config -Summary $s
    Assert (($e | ConvertTo-Json -Depth 10) -notmatch 'none in recent runs') 'card claims no earlier success'
}
It 'unreadable free space is unknown, not 0 GB, in every renderer' {
    Set-VAStatePath (Join-Path $tmp 'nofree-state.json')
    $info = Get-VARepositoryInfo ([pscustomobject]@{ id = 'nf'; name = 'NoFree'; capacityGB = 1000; freeGB = $null; isOnline = $true })
    Assert-Eq $info.CapacityGB 1000; Assert ($null -eq $info.FreeGB); Assert ($null -eq $info.UsedGB); Assert ($null -eq $info.PercentFree)
    Assert ($null -eq (Get-VARepositoryInfo ([pscustomobject]@{ id = 'm'; capacityGB = 1000 })).PercentFree) 'missing freeGB'
    Assert-Eq (Get-VARepositoryLevel $info $config.watch.repositories) 'ok'
    # Earlier readings must not turn an unknown free space into "full in ~0 days".
    $state = @{ repositorySpace = @{ nf = @(foreach ($d in 1..5) { @{ d = "2026-01-0$d"; free = 500 - 50 * $d; cap = 1000 } }) } }
    Add-VARepositoryTrendInfo -Infos @($info) -State $state
    Assert ($null -eq $info.Trend) 'trend without a current free value'
    $rep = New-VARepositoryReport -Info $info -Level 'ok' -PreviousLevel 'offline'
    Assert-Eq $rep.note 'Free space not reported for this repository.'
    $to = [datetimeoffset]::UtcNow
    $digest = New-VADigestReport -Config $config -From $to.AddDays(-1) -To $to -Repositories @($info)
    foreach ($r in $rep, $digest) {
        ConvertTo-VADiscordEmbeds -Report $r | Out-Null
        New-VATeamsPayload -Report $r | Out-Null
        ConvertTo-VAPlainText -Report $r | Out-Null
        New-VARepositoryAlertEvent -Info $info -Level 'offline' | Out-Null
    }
    Assert ((ConvertTo-VAPlainText -Report $digest) -match 'NoFree: capacity not reported') 'plain text'
    Assert ((New-VATeamsPayload -Report $digest) -match 'NoFree\*\* · capacity not reported') 'teams'
    Assert ((ConvertTo-VADiscordEmbeds -Report $digest | ConvertTo-Json -Depth 10) -match 'NoFree · capacity not reported') 'discord'
}
It 'a digest accepts $null for any of its lists' {
    $to = [datetimeoffset]::UtcNow
    $r = New-VADigestReport -Config $config -From $to.AddDays(-1) -To $to -AgentSummaries $null -OtherSessions $null -Repositories $null -MalwareEvents $null -HistorySessions $null
    Assert-Eq $r.title 'No sessions ran'
}
It 'timestamps stay readable under other cultures' {
    $saved = [cultureinfo]::CurrentCulture
    try {
        $at = [datetimeoffset]'2026-12-28T08:15:00+00:00'
        foreach ($name in 'da-DK', 'fi-FI', 'th-TH') {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo($name)
            foreach ($text in (ConvertTo-VAIsoString $at), (ConvertTo-VAIsoString $at.UtcDateTime), (ConvertTo-VAIsoTime $at)) {
                Assert ($text -ceq '2026-12-28T08:15:00Z') "$name wrote $text"
                Assert ((ConvertTo-VADate $text) -eq $at) "$name can't read $text"
            }
        }
        [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('da-DK')
        Set-VAStatePath (Join-Path $tmp 'culture-state.json')
        Update-VAState { param($s) $s.lastWatchUtc = [datetime]::new(2026, 12, 28, 8, 15, 0, [System.DateTimeKind]::Utc) } | Out-Null
        Assert ((ConvertTo-VADate (Read-VAState).lastWatchUtc) -eq $at) 'state read back'
        # A file already written with dots is still read.
        Assert ((ConvertTo-VADate '2026-12-28T08.15.00Z') -eq $at) 'dotted timestamp'
        # A reading with an unreadable date is skipped, not thrown on.
        $state = @{ repositorySpace = @{ x = @(@{ d = 'garbage'; free = 1 }; foreach ($d in 1..3) { @{ d = "2026-01-0$d"; free = 500 - 50 * $d } }) } }
        $tr = Get-VARepositoryTrend -Info ([pscustomobject]@{ Id = 'x'; CapacityGB = 1000; FreeGB = 350; PercentFree = 35 }) -State $state
        Assert-Eq $tr.DaysToFull 7
    }
    finally { [cultureinfo]::CurrentCulture = $saved }
}

It 'timestamps and readings with another calendar''s year are ignored' {
    foreach ($bad in '2569-12-28T08:15:00Z', '2200-01-01T00:00:00Z', '1900-12-31T00:00:00Z') { Assert ($null -eq (ConvertTo-VADate $bad)) "accepted $bad" }
    Assert ($null -ne (ConvertTo-VADate '2199-12-31T00:00:00Z')) 'refused 2199'
    $readings = @(foreach ($d in 1..3) { @{ d = "2026-01-0$d"; free = 500 - 50 * $d; cap = 1000 } }
        foreach ($d in 1..35) { @{ d = ([datetime]'2026-01-01').AddDays($d).ToString('2569-MM-dd', [cultureinfo]::InvariantCulture); free = 900; cap = 1000 } }
        @{ d = 'garbage'; free = 1; cap = 1000 })
    $info = [pscustomobject]@{ Id = 'y'; CapacityGB = 1000; FreeGB = 350; PercentFree = 35 }
    Assert-Eq (Get-VARepositoryTrend -Info $info -State @{ repositorySpace = @{ y = $readings } }).DaysToFull 7
    Set-VAStatePath (Join-Path $tmp 'year-state.json')
    Update-VAState { param($s) $s.repositorySpace['y'] = $readings } | Out-Null
    Add-VARepositoryReadings -Infos @($info) -At ([datetimeoffset]'2026-01-04T12:00:00Z')
    Assert-Eq ((Read-VAState).repositorySpace['y'] | ForEach-Object { $_['d'] }) '2026-01-01 2026-01-02 2026-01-03 2026-01-04'
}
It 'reading days, Teams and plain-text times ignore the culture' {
    $saved = [cultureinfo]::CurrentCulture
    try {
        $at = [datetimeoffset]'2026-12-28T08:15:00+00:00'
        foreach ($name in 'da-DK', 'th-TH') {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo($name)
            Assert-Eq (Format-VATeamsTime $at 't') '{{TIME(2026-12-28T08:15:00Z)}}'
            Assert-Eq (Format-VAPart ([ordered]@{ time = '2026-12-28T08:15:00Z'; style = 't' })) '08:15 UTC'
            Assert-Eq (Format-VAPart ([ordered]@{ time = '2026-12-28T08:15:00Z'; style = 'f' })) '2026-12-28 08:15 UTC'
        }
        # th-TH: the date-only format has no time separator, only the calendar differs.
        Set-VAStatePath (Join-Path $tmp 'day-state.json')
        Add-VARepositoryReadings -Infos @([pscustomobject]@{ Id = 'd'; CapacityGB = 1000; FreeGB = 350; PercentFree = 35 }) -At $at
        Assert-Eq (Read-VAState).repositorySpace['d'][0]['d'] '2026-12-28'
        # A day stored with a time comes back from JSON as a DateTime and is turned into a day again on load.
        Update-VAState { param($s) $s.repositorySpace['t'] = @(@{ d = '2026-12-27T00:00:00'; free = 1; cap = 2 }) } | Out-Null
        Assert-Eq (Read-VAState).repositorySpace['t'][0]['d'] '2026-12-27'
    }
    finally { [cultureinfo]::CurrentCulture = $saved }
}
It 'REST query dates ignore the culture' {
    $saved = [cultureinfo]::CurrentCulture
    try {
        foreach ($name in 'da-DK', 'th-TH') {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo($name)
            $uri = & (Get-Module VeeamAware) {
                function script:Invoke-RestMethod { param($Method, $Uri, $Headers, $TimeoutSec, [switch]$SkipCertificateCheck) $Uri }
                $script:VARest = @{ Base = 'https://vbr:9419'; ExpiresUtc = [datetime]::MaxValue; ApiVersion = 'x'; AccessToken = 'x'; Config = @{ timeoutSeconds = 5; skipCertificateCheck = $false } }
                try { Invoke-VARest -Path '/api/v1/sessions' -Query @{ endedAfterFilter = [datetimeoffset]'2026-12-28T08:15:00+00:00' } }
                finally { $script:VARest = $null; Remove-Item function:script:Invoke-RestMethod }
            }
            Assert-Eq $uri 'https://vbr:9419/api/v1/sessions?endedAfterFilter=2026-12-28T08%3A15%3A00Z'
        }
    }
    finally { [cultureinfo]::CurrentCulture = $saved }
}

Write-Host 'E-mail'
Set-VAStatePath (Join-Path $tmp 'mail-state.json')
. (Join-Path $PSScriptRoot 'FakeSmtp.ps1')
$mailCert = New-TestCertificate
$mailSha = $mailCert.GetCertHashString([System.Security.Cryptography.HashAlgorithmName]::SHA256)
$mailPw = Join-Path $tmp 'mail-password.json'
Save-VASecret -Secret (ConvertTo-SecureString 'pä ss"wörd' -AsPlainText -Force) -Path $mailPw
function New-MailTarget($Server, [hashtable]$With = @{}) {
    $t = [ordered]@{ type = 'email'; name = 'mail'; server = 'localhost'; port = $Server.Port; security = 'starttls'; from = 'veeam@example.com'; to = @('ops@example.com'); certificateSha256 = $mailSha; timeoutSeconds = 5 }
    foreach ($k in $With.Keys) { $t[$k] = $With[$k] }
    $t
}
function Send-TestMail($Target, $Event = $mailEvt) {
    $c = New-MockConfig; $c.discord.webhookUrl = ''; $c.targets = @($Target); $out = @{}
    try { $null = Send-VAEvent -Config $c -Event $Event -Outages $out; $null } catch { $script:outage = $out['mail']; $_.Exception.Message }
}
$mailEvt = New-VAServiceAlertEvent -Down @([pscustomobject]@{ Name = 'VeeamMountSvc'; DisplayName = 'Mount <b>Dienst</b> Ä 🛑'; Status = 'Stopped'; StartType = 'Automatic' }) -Since @{ VeeamMountSvc = '2026-11-06T10:00:00Z' } -Now ([datetimeoffset]'2026-11-06T10:20:00Z')
# Retries pause for seconds in real life; not here.
& (Get-Module VeeamAware) { function script:Start-Sleep { } }

It 'email: signs in over STARTTLS and delivers a readable message' {
    $srv = Start-FakeSmtp -Certificate $mailCert -User 'veeam' -Password 'pä ss"wörd'
    try {
        $err = Send-TestMail (New-MailTarget $srv @{ username = 'veeam'; passwordFile = $mailPw; to = @('ops@example.com', 'me@example.com'); fromName = 'Veeam "Büro"' })
        Assert (-not $err) "$err | $($srv.Log -join ' / ')"
        $m = Read-TestMail $srv.Mail.ToArray()[0]
        Assert-Eq $m.Headers['To'] 'ops@example.com, me@example.com'
        Assert ($m.Headers['Subject'] -like '`[VeeamAware`] STOPPED: Mount <b>Dienst</b> Ä 🛑 on *') $m.Headers['Subject']
        Assert ($m.Headers['Date'] -match '^\w{3}, \d\d \w{3} \d{4} \d\d:\d\d:\d\d [+-]\d{4}$') $m.Headers['Date']
        Assert-Eq $m.Headers['Importance'] 'high'; Assert $m.Headers.Contains('References')
        Assert ($m.Text -match 'Mount <b>Dienst</b> Ä 🛑')
        Assert ($m.Html -match 'Mount &lt;b&gt;Dienst') 'names must be HTML-encoded'; Assert ($m.Html -notmatch '<b>Dienst')
        Assert-Eq @($srv.Log | Where-Object { $_ -match '^S RCPT' }).Count 2
        Assert (-not @($srv.Log | Where-Object { $_ -match '^C (AUTH|MAIL|RCPT|DATA)' })) 'something was sent before TLS'
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: TLS on connect, and a relay without a password' {
    $tls = Start-FakeSmtp -Mode tls -Certificate $mailCert -Auth 'LOGIN' -User 'veeam' -Password 'pä ss"wörd'; $relay = Start-FakeSmtp -Mode plain -Auth ''
    try {
        Assert-Eq (Send-TestMail (New-MailTarget $tls @{ security = 'tls'; username = 'veeam'; passwordFile = $mailPw })) ''
        Assert-Eq (Send-TestMail (New-MailTarget $relay @{ security = 'none'; certificateSha256 = '' })) ''
        Assert-Eq "$($tls.Mail.Count),$($relay.Mail.Count)" '1,1'
    }
    finally { Stop-FakeSmtp $tls; Stop-FakeSmtp $relay }
}
It 'email: no password goes to an untrusted certificate or over plain text' {
    $srv = Start-FakeSmtp -Certificate $mailCert; $plain = Start-FakeSmtp -Mode plain
    try {
        $with = @{ username = 'u'; passwordFile = $mailPw }
        $err = Send-TestMail (New-MailTarget $srv ($with + @{ certificateSha256 = '' }))
        Assert ($err -match 'not trusted' -and $err -match $mailSha) "$err"
        $err = Send-TestMail (New-MailTarget $srv ($with + @{ certificateSha256 = 'AB' * 32 }))
        Assert ($err -match 'not the one') "$err"
        $err = Send-TestMail (New-MailTarget $plain $with)
        Assert ($err -match 'does not offer STARTTLS') "$err"
        Assert-Eq "$outage" '2'   # skipped for the rest of the run
        foreach ($s in $srv, $plain) { Assert (-not @($s.Log | Where-Object { $_ -cmatch '^[CS] (AUTH|MAIL)' })) "$($s.Log -join ' / ')" }
        $problems = Get-VAEmailProblems (Get-VAEmailSettings (New-MailTarget $plain ($with + @{ security = 'none' })))
        Assert ("$problems" -match 'never sent unencrypted')
        $forced = Get-VAEmailSettings (New-MailTarget $plain @{ security = 'none'; username = 'u' })
        $msg = try { $null = Connect-VASmtp -Settings $forced -Password 'p' } catch { $_.Exception.Message }
        Assert ($msg -match 'without TLS') "$msg"
    }
    finally { Stop-FakeSmtp $srv; Stop-FakeSmtp $plain }
}
It 'email: any certificate is accepted only when that is switched on, and a fingerprint still wins' {
    $srv = Start-FakeSmtp -Certificate $mailCert -User 'u' -Password 'pä ss"wörd'
    try {
        $with = @{ username = 'u'; passwordFile = $mailPw; certificateSha256 = '' }
        foreach ($off in $false, 'true', 'false', 1) {
            $s = Get-VAEmailSettings (New-MailTarget $srv ($with + @{ allowUntrustedCertificate = $off }))
            $msg = try { Close-VASmtp (Connect-VASmtp -Settings $s -Password 'pä ss"wörd'); '' } catch { $_.Exception.Message }
            Assert ($msg -match 'not trusted') "accepted with '$off': $msg"
        }
        Assert-Eq (Get-VAEmailSettings (New-MailTarget $srv)).AllowAny $false
        Assert ("$(Get-VAEmailProblems (Get-VAEmailSettings (New-MailTarget $srv @{ allowUntrustedCertificate = 'false' })))" -match 'true or false')
        Assert-Eq (Send-TestMail (New-MailTarget $srv ($with + @{ allowUntrustedCertificate = $true }))) ''
        Assert-Eq $srv.Mail.Count 1
        $with.certificateSha256 = 'AB' * 32
        Assert ((Send-TestMail (New-MailTarget $srv ($with + @{ allowUntrustedCertificate = $true }))) -match 'not the one')
        # Accepting any certificate does not mean going without encryption.
        $plain = Start-FakeSmtp -Mode plain
        try { Assert ((Send-TestMail (New-MailTarget $plain @{ allowUntrustedCertificate = $true })) -match 'does not offer STARTTLS') } finally { Stop-FakeSmtp $plain }
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: a renewed certificate is approved from the test command, and only on a yes' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Test-VeeamAwareTarget.ps1'), [ref]$null, [ref]$null)
    . ([scriptblock]::Create($ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Approve-Certificate' }, $true).Extent.Text))
    $srv = Start-FakeSmtp -Certificate $mailCert
    $ConfigPath = Join-Path $tmp 'renew.json'
    try {
        foreach ($case in @(@{ Ask = $true; Say = 'n'; Ok = $false }, @{ Ask = $false; Say = 'y'; Ok = $false }, @{ Ask = $true; Say = 'y'; Ok = $true })) {
            $old = New-MailTarget $srv @{ certificateSha256 = 'AB' * 32 }
            @{ targets = @($old, @{ type = 'webhook'; name = 'other'; url = 'https://x.example' }); keep = 'me' } | ConvertTo-Json -Depth 5 | Set-Content $ConfigPath
            $canAsk = $case.Ask; $say = $case.Say
            function Read-Host { $say }
            $ex = try { Test-VATarget -Config (New-MockConfig) -Target $old } catch { $_.Exception }
            Assert-Eq $ex.Data['CertSha256'] $mailSha
            Assert-Eq (Approve-Certificate $old $ex 6>$null) $case.Ok
            $j = Get-Content -Raw $ConfigPath | ConvertFrom-Json
            Assert-Eq $j.targets[0].certificateSha256 $(if ($case.Ok) { $mailSha } else { 'AB' * 32 }); Assert-Eq "$($j.keep) $($j.targets[1].url)" 'me https://x.example'
        }
        Test-VATarget -Config (New-MockConfig) -Target $old
        Assert-Eq $srv.Mail.Count 1
        # Now issued by somebody Windows trusts: the fingerprint goes, so the next renewal needs nothing.
        $ex.Data['CertValid'] = $true
        $j = Get-Content -Raw $ConfigPath | ConvertFrom-Json; $j.targets[0] | Add-Member allowUntrustedCertificate $true -Force; $j | ConvertTo-Json -Depth 5 | Set-Content $ConfigPath
        Assert (Approve-Certificate $old $ex 6>$null)
        $left = (Get-Content -Raw $ConfigPath | ConvertFrom-Json).targets[0].PSObject.Properties.Name
        Assert (-not @($left | Where-Object { $_ -in 'certificateSha256', 'allowUntrustedCertificate' })) 'the normal check is not back on'
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: text slipped in before TLS starts is ignored' {
    $srv = Start-FakeSmtp -Certificate $mailCert -Inject '250 AUTH PLAIN' -Auth ''
    try {
        $err = Send-TestMail (New-MailTarget $srv @{ username = 'u'; passwordFile = $mailPw })
        Assert ($err -match 'no sign-in') "$err"; Assert (-not @($srv.Log | Where-Object { $_ -cmatch '^[CS] AUTH' })) 'believed an unprotected answer'
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: a server that quotes the sign-in back does not get the password into errors, state or digest' {
    $b64 = { param($t) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($t)) }
    foreach ($auth in 'PLAIN', 'LOGIN') {   # LOGIN sends the password on a line of its own
        $srv = Start-FakeSmtp -Certificate $mailCert -Auth $auth -Replies @{ $(if ($auth -eq 'PLAIN') { 'AUTH' } else { 'PASS' }) = '500 5.5.1 unrecognized: {line}' }
        try {
            $ex = try { $null = Connect-VASmtp -Settings (Get-VAEmailSettings (New-MailTarget $srv @{ username = 'veeam'; passwordFile = $mailPw })) -Password 'pä ss"wörd' } catch { $_.Exception }
            Assert-Eq $ex.Message "Mail server localhost:$($srv.Port) refused the sign-in as 'veeam' (500 5.5.1). Check the username and password."
            foreach ($s in 'pä ss"wörd', (& $b64 'pä ss"wörd'), (& $b64 "`0veeam`0pä ss`"wörd")) { Assert (-not "$ex".Contains($s)) 'the password is in the error' }
        }
        finally { Stop-FakeSmtp $srv }
    }
}
It 'email: a slow virus scan after the message is waited for' {
    $srv = Start-FakeSmtp -Certificate $mailCert -SlowAccept 1.6
    try {
        $s = Get-VAEmailSettings (New-MailTarget $srv @{ timeoutSeconds = 1 })
        Assert-Eq @(Send-VASmtpMessage -Settings $s -Message 'x').Count 0; Assert-Eq $srv.Mail.Count 1
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: a hanging or dropped TLS handshake counts as an outage' {
    $srv = Start-FakeSmtp -Hang
    try {
        $s = Get-VAEmailSettings (New-MailTarget $srv @{ timeoutSeconds = 1; security = 'tls' })
        $ex = try { $null = Connect-VASmtp -Settings $s } catch { $_.Exception }
        Assert ([bool]$ex.Data['Outage']) "$ex"
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: a target with a wrong password is tried once per run, not once per event' {
    $srv = Start-FakeSmtp -Certificate $mailCert -Password 'other'
    try {
        $c = New-MockConfig; $c.discord.webhookUrl = ''; $c.targets = @(New-MailTarget $srv @{ username = 'u'; passwordFile = $mailPw }); $out = @{}
        1..4 | ForEach-Object { try { $null = Send-VAEvent -Config $c -Event $mailEvt -Outages $out } catch { } }
        Assert-Eq @($srv.Log | Where-Object { $_ -cmatch '^S AUTH' }).Count 1
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: after a refused sign-in other runs wait too, until the time is up or the password changes' {
    $srv = Start-FakeSmtp -Certificate $mailCert -Password 'new'
    try {
        $file = Join-Path $tmp 'pause-password.json'; Save-VASecret -Secret (ConvertTo-SecureString 'old' -AsPlainText -Force) -Path $file
        $t = New-MailTarget $srv @{ name = 'paused'; username = 'u'; passwordFile = $file }
        $tries = { @($srv.Log | Where-Object { $_ -cmatch '^S AUTH' }).Count }
        Assert ((Send-TestMail $t) -match '535')
        Assert ((Send-TestMail $t) -match 'refused earlier; trying again in 30 min'); Assert-Eq (& $tries) 1
        Assert-Eq (Get-VAMailSignInWait -Settings (Get-VAEmailSettings $t) -Password 'old' -Now ([datetimeoffset]::UtcNow.AddMinutes(31))) 0
        # Another target with the same account and password waits as well, though its password is in a file of its own...
        $copy = Join-Path $tmp 'pause-copy.json'; Save-VASecret -Secret (ConvertTo-SecureString 'old' -AsPlainText -Force) -Path $copy
        Assert ((Send-TestMail (New-MailTarget $srv @{ name = 'twin'; username = 'u'; passwordFile = $copy })) -match 'refused earlier'); Assert-Eq (& $tries) 1
        # ...but one that has the right password is not held up, and does not end the other's wait.
        $good = Join-Path $tmp 'pause-good.json'; Save-VASecret -Secret (ConvertTo-SecureString 'new' -AsPlainText -Force) -Path $good
        Assert-Eq (Send-TestMail (New-MailTarget $srv @{ name = 'right'; username = 'u'; passwordFile = $good })) ''
        Assert ((Send-TestMail $t) -match 'refused earlier'); Assert-Eq (& $tries) 2
        # A test message always tries.
        $null = try { Test-VATarget -Config (New-MockConfig) -Target $t } catch { }; Assert-Eq (& $tries) 3
        Save-VASecret -Secret (ConvertTo-SecureString 'new' -AsPlainText -Force) -Path $file; (Get-Item $file).LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(5)
        Assert-Eq (Send-TestMail $t) ''; Assert-Eq $srv.Mail.Count 2
        Assert (-not (Read-VAState).mailSignIns.Contains('paused'))
        Assert ((Get-Content -Raw (Join-Path $tmp 'mail-state.json')) -notmatch '"(old|new)"') 'a password is in the state'
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: refused recipients are named in the digest while the others get the mail' {
    $srv = Start-FakeSmtp -Certificate $mailCert -Replies @{ 'RCPT TO:<gone@example.com>' = '451 4.7.1 greylisted' }
    try {
        $c = New-MockConfig; $c.discord.webhookUrl = ''; $c.targets = @(New-MailTarget $srv @{ name = 'ops.mail'; to = @('ops@example.com', 'gone@example.com') })
        Assert-Eq (Send-VAEvent -Config $c -Event $mailEvt -Track) 1
        Assert-Eq $srv.Mail.Count 1
        Assert ((Get-VATargetNote -Config $c -State (Read-VAState)) -match "'ops.mail' has delivery problems.*gone@example.com") 'a name with a dot is not found, or nothing was recorded'
        $c.targets[0].to = @('ops@example.com')
        $null = Send-VAEvent -Config $c -Event $mailEvt -Track
        Assert-Eq (Get-VATargetNote -Config $c -State (Read-VAState)) ''
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: a wrong password is not an outage and never shows up in the error' {
    $srv = Start-FakeSmtp -Certificate $mailCert -User 'u' -Password 'other'
    try {
        $err = Send-TestMail (New-MailTarget $srv @{ username = 'u'; passwordFile = $mailPw })
        Assert ($err -match "sign-in as 'u'.*535") "$err"; Assert ($err -notmatch 'wörd|cMOk'); Assert-Eq "$outage" '2'
        Assert-Eq @($srv.Log | Where-Object { $_ -eq 'CONNECT' }).Count 1
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: "try later" is retried, a refused recipient does not cost the others, and a doubtful delivery is not repeated' {
    $later = Start-FakeSmtp -Certificate $mailCert -Replies @{ 'MAIL' = @('451 greylisted') }
    $down = Start-FakeSmtp -Certificate $mailCert -Replies @{ 'MAIL' = '451 greylisted' }
    $drop = Start-FakeSmtp -Certificate $mailCert -Replies @{ 'DROP' = $true }
    $no = Start-FakeSmtp -Certificate $mailCert -Replies @{ 'RCPT' = '550 no such user' }
    try {
        Assert-Eq (Send-TestMail (New-MailTarget $later)) ''; Assert-Eq $later.Mail.Count 1
        Assert ((Send-TestMail (New-MailTarget $down)) -match '451'); Assert-Eq $outage 1
        Assert-Eq @($down.Log | Where-Object { $_ -eq 'CONNECT' }).Count 3
        Assert ((Send-TestMail (New-MailTarget $drop)) -match 'closed|stopped'); Assert-Eq @($drop.Log | Where-Object { $_ -eq 'CONNECT' }).Count 1
        Assert ((Send-TestMail (New-MailTarget $no)) -match '550'); Assert-Eq "$outage" '0'
        $s = Get-VAEmailSettings (New-MailTarget $later @{ to = 'a@example.com; b@example.com,a@example.com' })
        Assert-Eq ($s.To -join ',') 'a@example.com,b@example.com'
    }
    finally { $later, $down, $drop, $no | ForEach-Object { Stop-FakeSmtp $_ } }
}
It 'email: an unreachable or silent server counts as an outage and does not hang' {
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    Assert ((Send-TestMail (New-MailTarget @{ Port = $port } @{ server = '127.0.0.1' })) -match 'Cannot reach'); Assert-Eq $outage 1
    $srv = Start-FakeSmtp -Hang
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $s = Get-VAEmailSettings (New-MailTarget $srv @{ timeoutSeconds = 1 })
        $ex = try { Send-VASmtpMessage -Settings $s -Message 'x' -Attempts 1 } catch { $_.Exception }
        Assert ([bool]$ex.Data['Outage']) "$ex"; Assert ($sw.Elapsed.TotalSeconds -lt 4) "took $($sw.Elapsed.TotalSeconds)s"
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: every kind of report renders, and nothing in it can add markup, headers or commands' {
    $evil = "a`r`nBcc: x@y.z`r`n.`r`nQUIT <script>alert(1)</script>"
    $now = [datetimeoffset]::UtcNow
    $repo = Get-VARepositoryInfo ([pscustomobject]@{ id = '1'; name = $evil; capacityGB = 1000; freeGB = 40; isOnline = $false })
    $sess = New-VASessionEvent -Config (Get-VADefaultConfig) -Summary (Get-VASessionSummary -Session (New-MockSession -Name $evil -Result 'Failed' -Message $evil) -TaskSessions @(New-MockTask $evil 'Failed' 0 $evil))
    $runs = @((New-MockSession -Name $evil -Result 'Failed' -Message $evil), (New-MockSession -Name 'Fine'))
    $digest = New-VADigestEvent -From $now.AddDays(-1) -To $now -Report (New-VADigestReport -Config (Get-VADefaultConfig) -From $now.AddDays(-1) -To $now -OtherSessions $runs -HistorySessions $runs -Repositories @($repo) -AnalyzerViolations 1)
    $low = New-VARepositoryAlertEvent -Info $repo -Level 'critical'
    $s = Get-VAEmailSettings (New-MailTarget @{ Port = 25 })
    foreach ($ev in $sess, $digest, $low, $mailEvt) {
        $raw = New-VAEmailMessage -Event $ev -Settings $s
        Assert ($raw -notmatch '[^\x00-\x7F]') 'the message must be plain ASCII'
        Assert (-not @($raw -split "`r`n" | Where-Object { $_.Length -gt 998 })) 'a line is too long for SMTP'
        Assert ($raw -notmatch '(?m)^(Bcc:|\.)') 'a name added a header or an end-of-message line'
        $m = Read-TestMail ($raw -replace "`r`n", "`n")
        Assert ($m.Html -match '</html>' -and $m.Html -notmatch '<script') 'markup got through'; Assert ($m.Text.Length -gt 20)
        foreach ($tag in 'table', 'tr', 'td', 'div') { Assert-Eq @([regex]::Matches($m.Html, "<$tag[ >]")).Count @([regex]::Matches($m.Html, "</$tag>")).Count }
    }
    Assert-Eq (Get-VAEmailSubject $digest).Substring(0, 26) '[VeeamAware] daily digest:'
}
It 'email: only warnings and worse by default, plus recoveries and digests' {
    $c = New-MockConfig; $wants = { param($sev, $with = @{}, $resolved = $false, $kind = 'session')
        $t = New-MailTarget @{ Port = 25 } $with
        Test-VATargetWants $c $t (New-VAEvent -Kind $kind -Severity $sev -Title 't' -Resolved:$resolved -Report (New-VATestReport)) }
    Assert-Eq "$(& $wants 'success') $(& $wants 'warning') $(& $wants 'critical')" 'False True True'
    Assert (& $wants 'success' @{} $true); Assert (& $wants 'success' @{} $false 'digest'); Assert (& $wants 'success' @{ minSeverity = 'info' })
    Assert (-not (& $wants 'warning' @{ minSeverity = 'critical' }))
}
It 'email: bad settings are named, and hostile addresses are refused' {
    $check = { param($with) "$(Get-VAEmailProblems (Get-VAEmailSettings (New-MailTarget @{ Port = 25 } $with)))" }
    Assert-Eq (& $check @{}) ''
    foreach ($case in @(@{ server = 'a b' }, 'server'), @(@{ security = 'ssl' }, 'security'), @(@{ port = 70000 }, 'port'), @(@{ from = '' }, 'from'), @(@{ to = @() }, 'to needs'),
        @(@{ to = @("a@b.c>`r`nRCPT TO:<x@y.z") }, 'not an e-mail'), @(@{ from = "a@b.c`n" + 'DATA@x' }, 'from'), @(@{ username = 'u' }, 'passwordFile'), @(@{ username = 'u'; passwordFile = 'secrets\nope.json' }, 'does not exist'), @(@{ certificateSha256 = '12' }, '64 hex')) {
        Assert ((& $check $case[0]) -match $case[1]) "$($case[1]): '$(& $check $case[0])'"
    }
}
It 'email: the installer checks the server, asks about a self-signed certificate and encrypts the password' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Install-VeeamAware.ps1'), [ref]$null, [ref]$null)
    foreach ($n in 'Read-Choice', 'Read-YesNo', 'Read-Number', 'Read-Text', 'Read-MailTo', 'Read-EmailOptions') {
        . ([scriptblock]::Create($ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true).Extent.Text))
    }
    $srv = Start-FakeSmtp -Certificate $mailCert -User 'veeam@example.com' -Password 's3cret!'
    $saved = @{}
    function Resolve-VAPath($p) { Join-Path $tmp ($p -replace '\\', '-') }
    $script:pw = [System.Collections.Generic.Queue[string]]::new()
    function Read-Host([switch]$AsSecureString) { ConvertTo-SecureString $script:pw.Dequeue() -AsPlainText -Force }
    $script:typed = [System.Collections.Generic.Queue[string]]::new()
    function Read-VAInput($Prompt, $Default, $Note, $Wait) { if (-not $script:typed.Count) { throw "nothing typed for '$Prompt'" }; $script:typed.Dequeue() }
    try {
        # A server name and addresses the config check would refuse are asked again. Then: trust the certificate,
        # a wrong password, and the right one on the second try.
        'typo', 's3cret!' | ForEach-Object { $script:pw.Enqueue($_) }
        foreach ($a in 'localhost.', 'localhost', '1', "$($srv.Port)", 'veeam@example.com', 'jürgen@example.com', 'v@example.com.', '', 'nobody', 'ops@example.com, me@example.com', '1', 'y', '') { $script:typed.Enqueue($a) }
        $o = Read-EmailOptions 'email-test' 3>$null 6>$null
        Assert-Eq $o.certificateSha256 $mailSha; Assert-Eq $o.from 'veeam@example.com'; Assert-Eq ($o.to -join ',') 'ops@example.com,me@example.com'
        Assert-Eq $o.passwordFile 'secrets\email-test-password.json'
        Assert-Eq ([pscredential]::new('x', $o.secret).GetNetworkCredential().Password) 's3cret!'
        Assert (-not (Test-Path (Resolve-VAPath $o.passwordFile))) 'saved before the target was added'
        Assert (@($srv.Log) -match '^S AUTH').Count
        Assert-Eq $srv.Mail.Count 0
        # Saying no to the certificate and to saving anyway adds nothing.
        foreach ($a in 'localhost', '1', "$($srv.Port)", '', 'a@example.com', 'b@example.com', '3', 'n') { $script:typed.Enqueue($a) }
        Assert ($null -eq (Read-EmailOptions 'email-no' 3>$null 6>$null))
        foreach ($a in 'localhost', '1', "$($srv.Port)", '', 'a@example.com', 'b@example.com', '2') { $script:typed.Enqueue($a) }
        $o = Read-EmailOptions 'email-any' 3>$null 6>$null
        Assert ($o.allowUntrustedCertificate -is [bool] -and $o.allowUntrustedCertificate); Assert (-not $o.ContainsKey('certificateSha256'))
    }
    finally { Stop-FakeSmtp $srv }
}
It 'email: the shipped example is replaced by the first real one' {
    $j = & { Get-Content -Raw (Join-Path $root 'config\config.example.json') | ConvertFrom-Json }
    Assert-Eq (Get-VAFreeTargetName $j 'email') 'email'
    $null = Add-VASetupTarget -Json $j -Type email -Url 'smtp://mail.corp.local:25' -Options @{ server = 'mail.corp.local'; security = 'none'; from = 'v@corp.local'; to = @('a@corp.local') }
    Assert-Eq @($j.targets | Where-Object type -eq 'email').Count 1
}
It 'email: setup adds it without a URL, keeps its password file in view and allows several on one server' {
    $j = '{}' | ConvertFrom-Json
    $o = @{ server = 'mail.corp.local'; security = 'none'; port = 25; from = 'v@corp.local'; to = @('a@corp.local') }
    $n1 = Add-VASetupTarget -Json $j -Type email -Url 'smtp://mail.corp.local:25' -MinSeverity warning -Options $o
    $n2 = Add-VASetupTarget -Json $j -Type email -Url 'smtp://mail.corp.local:25' -Options $o
    Assert-Eq "$n1,$n2" 'email,email-2'
    Assert (-not $j.targets[0].PSObject.Properties['url'])
    Assert-Eq (Format-VAMaskedUrl (Get-VASetupTargets $j)[0].Url) 'mail.corp.local:25'
    $j.targets[0] | Add-Member passwordFile 'secrets\m.json'
    Assert (@(Get-VASetupSecretFiles $j -Name 'email') -contains 'secrets\m.json')
    $threw = $false; try { $null = Add-VASetupTarget -Json $j -Type email -Url 'smtp://x:25' } catch { $threw = $_.Exception.Message -match 'from must' }
    Assert $threw 'an email target without addresses was added'
    $j.targets[0] | Add-Member enabled $false -Force
    Assert-Eq (Get-VAFreeTargetName $j 'email') 'email'.Insert(5, '-3')
}

It 'email: a username for Microsoft 365 is refused, a connector is fine' {
    foreach ($h in 'smtp.office365.com', 'smtp-mail.outlook.com', 'contoso-com.mail.protection.outlook.com') {
        $t = New-MailTarget @{ Port = 587 } @{ server = $h }
        Assert-Eq "$(Get-VAEmailProblems (Get-VAEmailSettings $t))" ''
        $t.username = 'u'; $t.passwordFile = $mailPw
        Assert ("$(Get-VAEmailProblems (Get-VAEmailSettings $t))" -match 'type m365') $h
    }
    Assert-Eq "$(Get-VAEmailProblems (Get-VAEmailSettings (New-MailTarget @{ Port = 587 } @{ server = 'notoffice365.com'; username = 'u'; passwordFile = $mailPw })))" ''
}
$m365Secret = Join-Path $tmp 'm365-secret.json'
Save-VASecret -Secret (ConvertTo-SecureString 's3cr3t&=+%~value' -AsPlainText -Force) -Path $m365Secret
function New-M365Target([hashtable]$With = @{}) {
    $t = [ordered]@{ type = 'm365'; name = 'mail'; tenantId = '11111111-2222-3333-4444-555555555555'; clientId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; secretFile = $m365Secret; from = 'veeam@contoso.com'; to = @('ops@contoso.com', 'me@contoso.com') }
    foreach ($k in $With.Keys) { $t[$k] = $With[$k] }
    $t
}
function Use-M365($Server, $Certificate) {
    & (Get-Module VeeamAware) { param($u, $c) $script:VAM365Login = $u; $script:VAM365Graph = $u; $script:VAM365Tokens = @{}; $script:testCert = $c
        if ($c) { function script:Get-VAM365Certificate { $script:testCert } } } $Server.Url $Certificate
}
It 'm365: signs in with a client secret and sends the same mail through Graph, one sign-in for several mails' {
    $srv = Start-FakeM365
    try {
        Use-M365 $srv
        Assert-Eq (Send-TestMail (New-M365Target)) ''; Assert-Eq (Send-TestMail (New-M365Target)) ''
        $r = $srv.Seen.ToArray()
        Assert-Eq $r.Count 3
        Assert-Eq $r[0].Path '/11111111-2222-3333-4444-555555555555/oauth2/v2.0/token'
        $f = [System.Web.HttpUtility]::ParseQueryString($r[0].Body)
        Assert-Eq $f['client_secret'] 's3cr3t&=+%~value'; Assert-Eq $f['grant_type'] 'client_credentials'; Assert ($f['scope'] -like '*/.default')
        Assert-Eq $r[1].Path '/v1.0/users/veeam%40contoso.com/sendMail'; Assert ($r[1].Type -like 'text/plain*'); Assert-Eq $r[1].Auth 'Bearer tok-1'
        $m = Read-TestMail ([Text.Encoding]::ASCII.GetString([Convert]::FromBase64String($r[1].Body)) -replace "`r`n", "`n")
        Assert-Eq $m.Headers['To'] 'ops@contoso.com, me@contoso.com'; Assert ($m.Headers['From'] -like '*<veeam@contoso.com>'); Assert ($m.Text -match 'Ä 🛑')
    }
    finally { Stop-FakeM365 $srv }
}
It 'm365: signs in with a certificate; the statement is exactly what Microsoft asks for' {
    $srv = Start-FakeM365
    try {
        Use-M365 $srv $mailCert
        $err = Send-TestMail (New-M365Target @{ secretFile = ''; certificateThumbprint = '‎ab ' * 20 })
        Assert (-not $err) "$err"
        $f = [System.Web.HttpUtility]::ParseQueryString($srv.Seen.ToArray()[0].Body)
        Assert-Eq $f['client_assertion_type'] 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'; Assert ($null -eq $f['client_secret'])
        $h, $b, $sig = $f['client_assertion'].Split('.')
        $raw = { param($x) $x = $x.Replace('-', '+').Replace('_', '/'); , [Convert]::FromBase64String($x.PadRight([int][Math]::Ceiling($x.Length / 4) * 4, '=')) }
        $head = [Text.Encoding]::UTF8.GetString((& $raw $h)) | ConvertFrom-Json; $claims = [Text.Encoding]::UTF8.GetString((& $raw $b)) | ConvertFrom-Json
        Assert-Eq "$($head.alg) $($head.typ)" 'PS256 JWT'; Assert-Eq ([Convert]::ToHexString((& $raw $head.'x5t#S256'))) $mailSha
        Assert-Eq $claims.iss 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; Assert-Eq $claims.sub $claims.iss; Assert-Eq ($claims.exp - $claims.nbf) 600
        Assert ($claims.aud -like '*/11111111-2222-3333-4444-555555555555/oauth2/v2.0/token')
        $pub = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($mailCert)
        Assert ($pub.VerifyData([Text.Encoding]::ASCII.GetBytes("$h.$b"), (& $raw $sig), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)) 'the signature does not fit'
        # The test certificate runs out within a month: worth a line in the digest, even when nothing was sent.
        $s = Get-VAM365Settings (New-M365Target @{ secretFile = ''; certificateThumbprint = 'ab' * 20 })
        Assert ((Get-VAM365ExpiryWarning $s) -match 'expires (in 1|within a) day')
        $c = New-MockConfig; $c.targets = @(New-M365Target @{ secretFile = ''; certificateThumbprint = 'ab' * 20 })
        Assert ((Get-VATargetNote -Config $c -State (Read-VAState)) -match "'mail': the sign-in certificate expires") 'the digest does not mention it'
        Assert-Eq (Get-VAM365ExpiryWarning $s -Now ([datetime]::Now.AddDays(-60))) ''
    }
    finally { Stop-FakeM365 $srv; Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force; Set-VAStatePath (Join-Path $tmp 'mail-state.json'); & (Get-Module VeeamAware) { function script:Start-Sleep { } } }
}
It 'm365: refusals say what to do, stop further tries in the run and never pass on secrets or server text' {
    $evil = '"error_description":"s3cr3t&=+%~value LEAK","error":"invalid_client"'
    $cases = @(
        @{ Login = @{ Code = 401; Body = "{$evil,`"error_codes`":[7000222]}" }; Say = 'AADSTS7000222.*expired'; Down = '2' }
        @{ Login = @{ Code = 400; Body = "{$evil,`"error_codes`":[90002]}" }; Say = 'no tenant'; Down = '2' }
        @{ Login = @{ Code = 400; Body = 'LEAK not json' }; Say = 'refused the sign-in \(400\)'; Down = '2' }
        @{ Login = @{ Code = 503; Body = '' }; Say = '503'; Down = '1' }
        @{ Login = @{ Code = 200; Body = '{"access_token":"tok-1\r\nLEAK"}' }; Say = 'refused the sign-in'; Down = '2' }
        @{ Mail = @{ Code = 403; Body = '{"error":{"code":"ErrorAccessDenied","message":"LEAK"}}' }; Say = 'ErrorAccessDenied.*may not send as veeam'; Down = '2' }
        @{ Mail = @{ Code = 404; Body = '{"error":{"code":"ErrorInvalidUser","message":"LEAK"}}' }; Say = 'No mailbox veeam@contoso.com'; Down = '2' }
        @{ Mail = @{ Code = 400; Body = '{"error":{"code":"a b<script>","message":"LEAK"}}' }; Say = 'did not take the mail \(400\)'; Down = '0' }
        @{ Mail = @{ Code = 302; Body = ''; Location = 'https://elsewhere.example/' }; Say = '.'; Down = '[01]' }
    )
    foreach ($c in $cases) {
        $a = @{}; foreach ($k in 'Login', 'Mail') { if ($c.ContainsKey($k)) { $a[$k] = @($c[$k]) } }
        $srv = Start-FakeM365 @a
        try {
            Use-M365 $srv
            $err = Send-TestMail (New-M365Target)
            Assert ($err -match $c.Say) "$($c.Say): $err"; Assert ($err -notmatch 'LEAK|s3cr3t|tok-|script') $err
            Assert ("$outage" -match "^$($c.Down)$") "$($c.Say): outage $outage"
        }
        finally { Stop-FakeM365 $srv }
    }
}
It 'm365: waits when asked to, renews a withdrawn token once, and does not repeat a doubtful delivery' {
    $busy = Start-FakeM365 -Mail @(@{ Code = 429; Retry = 7; Body = '' }, @{ Code = 202; Body = '' })
    $stale = Start-FakeM365 -Mail @(@{ Code = 401; Body = '' }, @{ Code = 202; Body = '' })
    $broken = Start-FakeM365 -Mail @(@{ Code = 504; Body = '' })
    $blip = Start-FakeM365 -Login @(@{ Code = 502; Body = '' }, @{ Code = 200; Body = '{"expires_in":3599,"access_token":"t"}' })
    try {
        Use-M365 $busy; Assert-Eq (Send-TestMail (New-M365Target)) ''; Assert-Eq $busy.Seen.Count 3
        Use-M365 $stale; Assert-Eq (Send-TestMail (New-M365Target)) ''; Assert-Eq @($stale.Seen.ToArray())[-1].Auth 'Bearer tok-2'; Assert-Eq $stale.Seen.Count 4
        Use-M365 $blip; Assert-Eq (Send-TestMail (New-M365Target @{ mailbox = 'svc@contoso.onmicrosoft.com' })) ''; Assert-Eq $blip.Seen.Count 3
        Assert-Eq @($blip.Seen.ToArray())[-1].Path '/v1.0/users/svc%40contoso.onmicrosoft.com/sendMail'
        Use-M365 $broken; Assert ((Send-TestMail (New-M365Target)) -match '504'); Assert-Eq $outage 1; Assert-Eq $broken.Seen.Count 2
    }
    finally { $busy, $stale, $broken, $blip | ForEach-Object { Stop-FakeM365 $_ } }
}
It 'm365: bad settings are named, and setup handles it like the other mail target' {
    $check = { param($with) "$(Get-VAM365Problems (Get-VAM365Settings (New-M365Target $with)))" }
    Assert-Eq (& $check @{}) ''; Assert-Eq (& $check @{ tenantId = 'contoso.onmicrosoft.com' }) ''
    foreach ($case in @(@{ tenantId = '' }, 'tenantId'), @(@{ tenantId = 'x/../y.com' }, 'tenantId'), @(@{ clientId = 'app' }, 'clientId'), @(@{ secretFile = '' }, 'either'), @(@{ certificateThumbprint = 'ab' * 20 }, 'either'),
        @(@{ secretFile = ''; certificateThumbprint = 'ab' }, '40 hex'), @(@{ secretFile = 'secrets\nope.json' }, 'does not exist'), @(@{ from = 'x' }, 'from'), @(@{ to = @() }, 'to needs')) {
        Assert ((& $check $case[0]) -match $case[1]) "$($case[1]): '$(& $check $case[0])'"
    }
    $j = Get-Content -Raw (Join-Path $root 'config\config.example.json') | ConvertFrom-Json
    $t = New-M365Target; $o = @{}; foreach ($k in 'tenantId', 'clientId', 'secretFile', 'from', 'to') { $o[$k] = $t[$k] }
    Assert-Eq (Add-VASetupTarget -Json $j -Type m365 -Url 'm365://veeam@contoso.com' -MinSeverity warning -Options $o) 'm365'
    $mine = @($j.targets | Where-Object type -eq 'm365')
    Assert-Eq $mine.Count 1; Assert (-not $mine[0].PSObject.Properties['url']); Assert (@(Get-VASetupSecretFiles $j -Name 'm365') -contains $m365Secret)
    Assert-Eq (Format-VAMaskedUrl (Get-VASetupTargets $j | Where-Object Type -eq 'm365').Url) 'veeam@contoso.com'
}
It 'm365: the installer signs in to check, and leaves nothing behind when cancelled' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Install-VeeamAware.ps1'), [ref]$null, [ref]$null)
    foreach ($n in 'Read-Choice', 'Read-Text', 'Read-MailTo', 'Read-M365Options') {
        . ([scriptblock]::Create($ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true).Extent.Text))
    }
    $srv = Start-FakeM365 -Login @(@{ Code = 401; Body = '{"error_codes":[7000215]}' }, @{ Code = 200; Body = '{"expires_in":3599,"access_token":"t"}' }, @{ Code = 401; Body = '{}' })
    $dir = Join-Path $tmp 'm365-setup'; New-Item -ItemType Directory $dir -Force | Out-Null
    function Resolve-VAPath($p) { Join-Path $dir ($p -replace '\\', '-') }
    function Read-Host([switch]$AsSecureString) { ConvertTo-SecureString 'shh' -AsPlainText -Force }
    $script:typed = [System.Collections.Generic.Queue[string]]::new()
    function Read-VAInput($Prompt, $Default, $Note, $Wait) { if (-not $script:typed.Count) { throw "nothing typed for '$Prompt'" }; $script:typed.Dequeue() }
    try {
        Use-M365 $srv
        $ids = '11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', 'veeam@contoso.com', 'ops@contoso.com', '3'
        foreach ($a in @($ids) + 'y') { $script:typed.Enqueue($a) }
        $o = Read-M365Options 'm365-x' 3>$null 6>$null
        Assert-Eq $o.secretFile 'secrets\m365-x-secret.json'; Assert-Eq $o.secret.Length 3
        foreach ($a in @($ids) + 'n') { $script:typed.Enqueue($a) }
        Assert ($null -eq (Read-M365Options 'm365-y' 3>$null 6>$null))
        Assert-Eq @(Get-ChildItem $dir).Count 0
        # A certificate made here (stand-ins: nothing touches a real store) goes again, key included, when cancelled.
        $script:did = [System.Collections.Generic.List[string]]::new()
        function New-SelfSignedCertificate { param($Subject, $CertStoreLocation, $KeyExportPolicy, $KeyAlgorithm, $KeyLength, $KeyUsage, $HashAlgorithm, $NotAfter) $script:did.Add("new $CertStoreLocation $KeyExportPolicy"); [pscustomobject]@{ Thumbprint = 'CD' * 20 } }
        function Get-Item { param($LiteralPath) [pscustomobject]@{ RawData = [byte[]](1, 2, 3) } }
        function Remove-Item { param($LiteralPath, [switch]$DeleteKey, [switch]$Force, $ErrorAction) $script:did.Add("remove $LiteralPath $DeleteKey") }
        function Get-VAM365Token { throw 'not uploaded yet' }
        foreach ($a in @($ids[0..3]) + '1', '', 'n') { $script:typed.Enqueue($a) }
        Assert ($null -eq (Read-M365Options 'm365-z' 3>$null 6>$null))
        Assert-Eq $script:did[0] 'new Cert:\LocalMachine\My NonExportable'; Assert-Eq $script:did[1] "remove Cert:\LocalMachine\My\$('CD' * 20) True"; Assert ($script:did[2] -like '*.cer False')
        # Choosing an existing certificate can be cancelled.
        foreach ($a in @($ids[0..3]) + '2', '') { $script:typed.Enqueue($a) }
        Assert ($null -eq (Read-M365Options 'm365-w' 3>$null 6>$null))
    }
    finally { Stop-FakeM365 $srv }
}
Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force   # drop the Start-Sleep stand-in
Write-Host 'PowerShell data source'
. (Join-Path $PSScriptRoot 'MockVeeam.ps1')
& (Get-Module VeeamAware) {
    $p = Get-VAPSProfile -ModuleVersion ([version]'13.1.0.411')
    $script:VAPS = @{ Profile = $p.Profile; Files = $p.Files; ModuleVersion = [version]'13.1.0.411' }
    $script:VASource = 'powershell'
}
It 'selects and merges versioned profiles' {
    $dir = Join-Path $tmp 'profiles'; New-Item -ItemType Directory $dir -Force | Out-Null
    Copy-Item (Join-Path $root 'src\Profiles\PowerShell\13.0.psd1') $dir
    "@{ Progress = @{ Transferred = @('NewTransferred@bytes') }; Cmdlets = @{ MalwareEvents = 'Get-NewMalware' } }" | Set-Content (Join-Path $dir '14.0.psd1')
    $p13 = & (Get-Module VeeamAware) { param($d) Get-VAPSProfile -ModuleVersion ([version]'13.1.0.411') -Directory $d } $dir
    $p14 = & (Get-Module VeeamAware) { param($d) Get-VAPSProfile -ModuleVersion ([version]'14.0.1.5') -Directory $d } $dir
    Assert-Eq ($p13.Files -join ',') '13.0.psd1'
    Assert-Eq ($p14.Files -join ',') '13.0.psd1,14.0.psd1'
    Assert-Eq ($p14.Profile.Progress.Transferred -join ',') 'NewTransferred@bytes'
    Assert-Eq ($p14.Profile.Progress.Processed -join ',') 'ProcessedSize@bytes'   # inherited from 13.0
    Assert-Eq $p14.Profile.Cmdlets.MalwareEvents 'Get-NewMalware'
    Assert-Eq $p14.Profile.Cmdlets.TaskSessions 'Get-VBRTaskSession'
}
It 'maps a CBackupSession like the REST model' {
    $s = Get-VASession $MockVmSession.Id
    Assert-Eq $s.name 'SRV-DC01'; Assert-Eq $s.sessionType 'BackupJob'; Assert-Eq $s.result.result 'Success'
    # From Progress.StartTimeUtc, not Veeam's mislabelled CreationTimeUTC.
    Assert-Eq $s.creationTime ([datetimeoffset]$MockVmSession.Progress.StartTimeUtc).ToString('o')
    Assert-Eq $s.progress.bottleneck 'Target'; Assert-Eq $s.progress.transferredSize 3892121072
}
It 'builds a report with session totals, dedupe and compression' {
    $sum = Get-VASessionSummary -Session (Get-VASession $MockVmSession.Id) -TaskSessions @(Get-VATaskSessions $MockVmSession.Id) -Log @(Get-VASessionLog $MockVmSession.Id)
    Assert-Eq (Format-VASize $sum.Processed) '252 GB'; Assert-Eq (Format-VASize $sum.Transferred) '3.62 GB'
    Assert-Eq $sum.Bottleneck 'Target'; Assert-Eq $sum.Dedupe 1.3; Assert-Eq $sum.Compression 3
    Assert-Eq (Format-VADuration $sum.Duration) '25m 33s'
    Assert-Eq $sum.Tasks[0].Name 'SRV-DC01'
    Assert-Eq @($sum.ProblemLog).Count 1   # the EWarning record
    $e = New-VASessionEmbeds -Config $config -Summary $sum
    Assert-DiscordLimits $e | Out-Null
    Assert (($e[0].fields | Where-Object name -eq 'Bottleneck').value -eq 'Target') 'bottleneck field'
    if ($sum.Result -match '^Success') { Assert (($e[0].fields | Where-Object name -eq 'Compression').value -eq '3×') 'compression field' }
    $samples.Add(@{ Content = ''; Embeds = $e })
}
It 'adds job history and repository context' {
    $sum = Get-VASessionSummary -Session (Get-VASession $MockVmSession.Id) -TaskSessions @(Get-VATaskSessions $MockVmSession.Id)
    $h = @(Get-VAJobHistory -JobId "$($MockVmSession.JobId)")
    Assert-Eq $h.Count 1; Assert-Eq "$($h[0].id)" "$($MockVmSession.Id)"
    $sum.Result = 'Success'
    $ctx = Add-VASessionContext -Summary $sum
    Assert-Eq $ctx.Repository.Name 'nas-01'   # single repository: used without a job mapping
    $sum.Result = 'Failed'
    $ctx = Add-VASessionContext -Summary $sum
    Assert $ctx.HistoryKnown 'history read'
    Assert-Eq $ctx.FailStreak 1; Assert ($null -eq $ctx.LastSuccess) 'only run is this one'
}
It 'agent sessions resolve and are classified as agent' {
    $s = Get-VALatestJobSession $MockAgentSession.JobId
    Assert-Eq $s.sessionType 'AgentBackup'; Assert (Test-VAAgentSession $s)
    $sum = Get-VASessionSummary -Session $s -TaskSessions @(Get-VATaskSessions $s.id)
    Assert ($null -eq $sum.Transferred) 'agent Transferred is not tracked by Veeam and must show as no data, not 0 B'
    Assert-Eq (Format-VASize $sum.BackupSize) '1.5 GB'   # from this session's restore point, not yesterday's
    Assert-Eq $sum.Compression 2; Assert-Eq (Format-VASize $sum.Processed) '1.95 TB'
}
It 'lists recent sessions from both VM and agent cmdlets without duplicates' {
    $all = @(Get-VASessions -EndedAfter ([datetimeoffset]::UtcNow.AddDays(-2)))
    Assert-Eq $all.Count 2
}
It 'builds history-only agent sessions from the thin record, named after the newest full one' {
    $older = [pscustomobject]@{ Id = [guid]::NewGuid(); JobId = $MockAgentThin.JobId; Name = 'x'; Result = 'Failed'; State = 'Stopped'
        CreationTime = $MockAgentThin.CreationTime.AddDays(-2); EndTime = $MockAgentThin.EndTime.AddDays(-2) }
    $saved = ${function:global:Get-VBRComputerBackupJobSession}
    try {
        ${function:global:Get-VBRComputerBackupJobSession} = { [CmdletBinding()] param() $older; $MockAgentThin }.GetNewClosure()
        $all = @(Get-VASessions -EndedAfter ([datetimeoffset]::UtcNow.AddDays(-7)) -DetailAfter ([datetimeoffset]::UtcNow.AddDays(-1)))
        $thin = @($all | Where-Object { "$($_.id)" -eq "$($older.Id)" })
        Assert-Eq $thin.Count 1
        Assert ([bool]$thin[0].PSObject.Properties['thin'])
        Assert-Eq $thin[0].name 'WS-ACCT-01'; Assert-Eq $thin[0].result.result 'Failed'
        Assert (Test-VAAgentSession $thin[0]); Assert (Test-VAReportableSession $thin[0])
        $full = @($all | Where-Object { "$($_.id)" -eq "$($MockAgentThin.Id)" })
        Assert (-not $full[0].PSObject.Properties['thin'])
    }
    finally { ${function:global:Get-VBRComputerBackupJobSession} = $saved }
}
It 'reads repository space from container size objects' {
    $r = @(Get-VARepositoryStates)
    Assert-Eq $r[0].name 'nas-01'; Assert-Eq $r[0].capacityGB ([Math]::Round(5896045584384 / 1GB, 2)); Assert-Eq $r[0].freeGB ([Math]::Round(3424637059072 / 1GB, 2))
    Assert-Eq (Get-VARepositoryLevel (Get-VARepositoryInfo $r[0]) $config.watch.repositories) 'ok'
}
It 'analyzer results get stable ids and a run signature' {
    $bp = @(Get-VAAnalyzerBestPractices)
    Assert-Eq $bp[0].id 'MfaEnabledInBackupConsole'; Assert-Eq $bp[0].bestPractice 'Mfa Enabled In Backup Console'
    $r1 = (Get-VAAnalyzerLastRun).id; $r2 = (Get-VAAnalyzerLastRun).id
    Assert-Eq $r1 $r2
}
It 'unsupported features are skipped quietly' {
    $x = Test-VARestOptional -What 'authorization events' { Get-VAAuthorizationEvents }
    Assert ($null -eq $x)
}

It 'unreadable free space from the cmdlets is $null, also through a scale-out extent' {
    $savedRepo = ${function:global:Get-VBRBackupRepository}; $savedExtent = ${function:global:Get-VBRRepositoryExtent}
    try {
        $make = {
            param($name, $total, $free)
            $r = [pscustomobject]@{ Id = [guid]::NewGuid(); Name = $name; Type = 'WinLocal'; Box = [pscustomobject]@{ CachedTotalSpace = $total; CachedFreeSpace = $free } }
            $r | Add-Member -MemberType ScriptMethod -Name GetContainer -Value { $this.Box } -PassThru
        }
        $plain = & $make 'plain' ([MockVeeam.DataSize]::new(100GB)) $null
        $good = & $make 'e1' ([MockVeeam.DataSize]::new(100GB)) ([MockVeeam.DataSize]::new(40GB))
        $bad = & $make 'e2' ([MockVeeam.DataSize]::new(100GB)) $null
        $none = & $make 'e3' $null $null
        ${function:global:Get-VBRBackupRepository} = { [CmdletBinding()] param([switch]$ScaleOut)
            if ($ScaleOut) { 'sobr-bad', 'sobr-ok' | ForEach-Object { [pscustomobject]@{ Id = [guid]::NewGuid(); Name = $_ } } } else { $plain } }.GetNewClosure()
        ${function:global:Get-VBRRepositoryExtent} = { [CmdletBinding()] param($Repository)
            $members = if ($Repository.Name -eq 'sobr-bad') { $bad, $good } else { $good, $none }
            foreach ($m in $members) { [pscustomobject]@{ Repository = $m } } }.GetNewClosure()
        $r = @{}; foreach ($x in @(Get-VARepositoryStates)) { $r[$x.name] = $x }
        Assert ($null -eq $r['plain'].freeGB) "plain free $($r['plain'].freeGB)"; Assert-Eq $r['plain'].capacityGB 100
        Assert ($null -eq $r['sobr-bad'].freeGB) "scale-out free $($r['sobr-bad'].freeGB)"; Assert-Eq $r['sobr-bad'].capacityGB 200
        Assert-Eq $r['sobr-ok'].freeGB 40; Assert-Eq $r['sobr-ok'].capacityGB 100   # an extent with no total stays skipped
    }
    finally { ${function:global:Get-VBRBackupRepository} = $savedRepo; ${function:global:Get-VBRRepositoryExtent} = $savedExtent }
}

Write-Host 'Installer target setup'
$exampleJson = { Get-Content -Raw (Join-Path $root 'config\config.example.json') | ConvertFrom-Json }
It 'example config lists no targets until one is added' {
    $j = & $exampleJson
    Assert-Eq @(Get-VASetupTargets $j).Count 0   # placeholder Discord URL and disabled examples don't count
}
It 'adds two Discord channels, Teams and a webhook, and the result validates' {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    Assert-Eq (Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/aaa') 'discord'
    Assert-Eq (Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/2/bbb' -MinSeverity critical) 'discord-2'
    Assert-Eq (Add-VASetupTarget -Json $j -Type teams -Url 'https://prod.logic.azure.com/workflows/x' -MinSeverity warning) 'teams'
    Assert-Eq (Add-VASetupTarget -Json $j -Type webhook -Name n8n -Url 'https://n8n.example.com/h' -Options @{ headers = @{ 'X-Env' = 'lab' } }) 'n8n'
    Assert-Eq $j.discord.webhookUrl 'https://discord.com/api/webhooks/1/aaa'   # first one fills the top-level block
    Assert-Eq ((Get-VASetupTargets $j | ForEach-Object Name) -join ',') 'discord,discord-2,teams,n8n'
    Assert-Eq @($j.targets | Where-Object name -eq 'teams').Count 1            # replaced the disabled example
    $tmpCfg = Join-Path $tmp 'setup-config.json'
    $j | ConvertTo-Json -Depth 20 | Set-Content $tmpCfg -Encoding utf8NoBOM
    $c = Get-VAConfig -Path $tmpCfg
    Assert-Eq ((Get-VATargets $c | ForEach-Object name) -join ',') 'discord,discord-2,teams,n8n'
    Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force   # Get-VAConfig above changed the active config
}
It 'rejects bad URLs, duplicate names and duplicate URLs' {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/aaa' | Out-Null
    Assert ((Test-VASetupTarget $j discord x 'https://example.com/hook') -match "doesn't look like") 'bad discord url'
    Assert ((Test-VASetupTarget $j teams discord 'https://x.example/y') -match 'already exists') 'dup name'
    Assert ((Test-VASetupTarget $j discord other 'https://discord.com/api/webhooks/1/aaa') -match 'already posts') 'dup url'
}
It 'stores the name a Discord target posts as, in the block and in the list' {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/aaa' -Options @{ username = 'Backups' } | Out-Null
    Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/2/bbb' -Options @{ username = 'On call' } | Out-Null
    Assert-Eq $j.discord.username 'Backups'
    Assert-Eq @($j.targets | Where-Object name -eq 'discord-2')[0].username 'On call'
    Assert (-not (Test-VASetupDiscordName 'VeeamAware')) 'the default is allowed'
    Assert ((Test-VASetupDiscordName 'My Discord bot') -match "doesn't allow") 'discord in the name'
    Assert ((Test-VASetupDiscordName ('x' * 81)) -match '80') 'too long'
    Assert ((Test-VASetupDiscordName ' ') -match 'empty') 'blank'
}
It 'removes targets from the block and from the list' {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/aaa' | Out-Null
    Add-VASetupTarget -Json $j -Type teams -Url 'https://prod.logic.azure.com/workflows/x' | Out-Null
    Remove-VASetupTarget -Json $j -Name discord; Remove-VASetupTarget -Json $j -Name teams
    Assert-Eq @(Get-VASetupTargets $j).Count 0
}
It 'sets Discord mentions and digest targets from the installer' {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/aaa' | Out-Null
    Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/2/bbb' | Out-Null
    Add-VASetupTarget -Json $j -Type teams -Url 'https://prod.logic.azure.com/workflows/x' | Out-Null
    Assert (Test-VAMentionText '<@&123> @here, <@456>') 'valid mentions'
    Assert (-not (Test-VAMentionText '@ops')) 'plain names are not mentions'
    Set-VASetupMentions -Json $j -Name discord -Kinds Failure, Security -Mentions @('<@&123>')
    Set-VASetupMentions -Json $j -Name discord-2 -Kinds Failure -Mentions @('@here')
    Assert-Eq ((Get-VASetupMentions $j discord Security) -join ',') '<@&123>'
    Assert-Eq ((Get-VASetupMentions $j discord-2 Failure) -join ',') '@here'
    $threw = $false; try { Set-VASetupMentions -Json $j -Name teams -Kinds Failure -Mentions @('@here') } catch { $threw = $true }
    Assert $threw 'teams has no mentions'
    $d = Get-VASetupDigest $j
    Set-VASetupDigestTargets -Digest $d -Names @('discord-2', 'teams') -All @('discord', 'discord-2', 'teams')
    Assert-Eq (@($d.targets) -join ',') 'discord-2,teams'
    Set-VASetupDigestTargets -Digest $d -Names @('discord', 'discord-2', 'teams') -All @('discord', 'discord-2', 'teams')
    Assert-Eq (@($d.targets) -join ',') '*'
    Set-VASetupDigestTargets -Digest $d -Names @('teams') -All @('discord', 'discord-2', 'teams')
    Remove-VASetupTarget -Json $j -Name teams
    Assert-Eq (@($d.targets) -join ',') '*'   # its only target was removed: back to all
}
It 'reads -Target specs' {
    $t = ConvertFrom-VATargetSpec 'teams:ops@warning=https://x.example/y'
    Assert-Eq "$($t.Type)|$($t.Name)|$($t.MinSeverity)|$($t.Url)" 'teams|ops|warning|https://x.example/y'
    Assert-Eq (ConvertFrom-VATargetSpec 'discord=https://d/1').MinSeverity 'info'
    Assert-Eq (Format-VAMaskedUrl 'https://discord.com/api/webhooks/1/secret') 'https://discord.com/…'
}
It "never replaces a user's own switched-off target, only the shipped examples" {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    $own = [pscustomobject]@{ type = 'teams'; name = 'teams'; enabled = $false; url = 'https://prod.logic.azure.com/workflows/mine'; tokenFile = 'C:\secrets\t.xml' }
    $j.targets = @(@($j.targets | Where-Object name -ne 'teams') + $own)
    Assert-Eq (Add-VASetupTarget -Json $j -Type teams -Url 'https://prod.logic.azure.com/workflows/other') 'teams-2'
    $kept = @($j.targets | Where-Object name -eq 'teams')[0]
    Assert-Eq $kept.tokenFile 'C:\secrets\t.xml'
    $threw = $null; try { Add-VASetupTarget -Json $j -Type teams -Name teams -Url 'https://prod.logic.azure.com/workflows/third' } catch { $threw = $_.Exception.Message }
    Assert ($threw -match "'teams' already exists \(switched off\)") "threw: $threw"
    Assert-Eq @($j.targets | Where-Object name -eq 'teams').Count 1
    # The shipped example (replace-me, or an example.com host) is still replaced.
    $k = & $exampleJson; $k.discord.webhookUrl = ''
    Assert-Eq (Add-VASetupTarget -Json $k -Type teams -Url 'https://prod.logic.azure.com/workflows/x') 'teams'
    Assert-Eq (Add-VASetupTarget -Json $k -Type webhook -Name automation -Url 'https://hooks.contoso.com/v') 'automation'
    Assert-Eq @($k.targets | Where-Object name -eq 'teams').Count 1
    Assert-Eq @($k.targets | Where-Object name -eq 'automation').Count 1
    Assert (Test-VAExampleTarget ([pscustomobject]@{ url = 'https://x.example.org/h' })) 'example.org'
    Assert (-not (Test-VAExampleTarget ([pscustomobject]@{ url = 'https://notexample.com/h' }))) 'look-alike host'
}

Write-Host 'Installer settings menu'
It 'reads current values with defaults, writes only what changes' {
    $j = [pscustomobject]@{ watch = [pscustomobject]@{ intervalMinutes = 10 } }
    Assert-Eq (Get-VASetupValue $j 'watch.intervalMinutes') 10
    Assert-Eq (Get-VASetupValue $j 'watch.health.repeatEveryMinutes') 60   # default
    Set-VASetupValue $j 'watch.health.repeatEveryMinutes' 120
    Set-VASetupValue $j 'watch.health.sessions.enabled' $false
    Assert-Eq (Get-VASetupValue $j 'watch.health.repeatEveryMinutes') 120
    Assert-Eq (Get-VASetupValue $j 'watch.health.firstAlertAfterMinutes') 15   # untouched keys keep their defaults
    $out = $j | ConvertTo-Json -Depth 10 -Compress
    Assert-Eq $out '{"watch":{"intervalMinutes":10,"health":{"repeatEveryMinutes":120,"sessions":{"enabled":false}}}}'
    # a re-read sees the saved values as the new defaults
    $j2 = $out | ConvertFrom-Json
    Assert-Eq (Get-VASetupValue $j2 'watch.health.sessions.enabled') $false
    Assert-Eq (Get-VASetupValue $j2 'watch.health.sessions.minHours') 2
}
It 'agent routing modes read and write the agent rule' {
    $j = & $exampleJson
    Assert-Eq (Get-VASetupAgentMode $j) 'failures'
    Set-VASetupAgentMode $j 'all'
    Assert-Eq (Get-VASetupAgentMode $j) 'all'
    Assert-Eq @($j.routing.rules).Count 2   # replaced in place, not added
    $r = Get-VASessionRoute -Config (Merge-VAConfig (Get-VADefaultConfig) ($j | ConvertTo-Json -Depth 20 | ConvertFrom-Json)) `
        -Session ([pscustomobject]@{ name = 'WS-ACCT-01'; sessionType = 'AgentBackup'; result = [pscustomobject]@{ result = 'Success' } })
    Assert-Eq $r.Mode 'immediate'
    $bare = [pscustomobject]@{ routing = [pscustomobject]@{ rules = @([pscustomobject]@{ name = 'all'; match = [pscustomobject]@{ jobs = @('*') }; success = 'immediate'; warning = 'immediate'; failure = 'immediate' }) } }
    Assert ($null -eq (Get-VASetupAgentMode $bare))
    Set-VASetupAgentMode $bare 'digest'
    Assert-Eq @($bare.routing.rules).Count 2
    Assert-Eq (@($bare.routing.rules)[0].failure) 'digest'   # added first, so it wins over the catch-all
}
It 'menu summary shows the current settings' {
    $j = & $exampleJson
    $j.discord.webhookUrl = 'https://discord.com/api/webhooks/1/aaa'
    Set-VASetupValue $j 'watch.health.repeatEveryMinutes' 0
    $s = Get-VASetupSummary $j
    Assert-Eq $s.targets.Value 'discord'
    Assert-Eq $s.health.Value 'on, alert after 15 min, repeat never'
    Assert-Eq $s.digest.Value "'daily' daily at 08:00"
    Assert-Eq $s.agents.Value 'failures right away, the rest in the digest'
    # Every value fits beside its label on an 80-column console.
    foreach ($v in $s.Values) { Assert ((6 + 12 + 2 + "$($v.Value)".Length) -le 79) "too wide: $($v.Value)" }
    Assert-Eq $s.watch.Value 'every 5 min'
    Set-VASetupValue $j 'watch.health.enabled' $false
    Assert-Eq (Get-VASetupSummary $j).health.Value 'off'
    Assert-Eq (Format-VAMinutes 120) '2 h'; Assert-Eq (Format-VAMinutes 1440) '1 d'; Assert-Eq (Format-VAMinutes 45) '45 min'
}
It 'agent mode is set when config.json has no routing rules of its own' {
    $j = '{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a"}}' | ConvertFrom-Json
    Set-VASetupAgentMode $j 'all'
    Assert-Eq (Get-VASetupAgentMode $j) 'all'
}
It 'a digest with one target keeps targets as a list' {
    $j = & $exampleJson; $j.discord.webhookUrl = ''
    Add-VASetupTarget -Json $j -Type discord -Name ops -Url 'https://discord.com/api/webhooks/1/aaa' | Out-Null
    Add-VASetupTarget -Json $j -Type teams -Url 'https://prod.logic.azure.com/workflows/x' | Out-Null
    $d = Get-VASetupDigest $j
    Set-VASetupDigestTargets -Digest $d -Names @('ops') -All @('ops', 'teams')
    Assert (($j | ConvertTo-Json -Depth 20 -Compress) -match '"targets":\["ops"\]') 'a single digest target was written as a string'
    Set-VASetupDigestTargets -Digest $d -Names @('ops', 'teams') -All @('ops', 'teams', 'x')
    Remove-VASetupTarget -Json $j -Name ops
    Assert (($j | ConvertTo-Json -Depth 20 -Compress) -match '"targets":\["teams"\]') 'the target left after a removal was written as a string'
}
It 'a nameless target in config.json does not break the installer helpers' {
    $j = '{"targets":[{"type":"teams","url":"https://x.example/a"}]}' | ConvertFrom-Json
    Assert-Eq @(Get-VASetupTargets $j).Count 1
    Assert-Eq (Add-VASetupTarget -Json $j -Type teams -Name ops -Url 'https://x.example/b') 'ops'
    Remove-VASetupTarget -Json $j -Name ops
}
$secretRoot = Join-Path $tmp 'secretroot'
function New-SecretRoot {
    Remove-Item $secretRoot -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory (Join-Path $secretRoot 'secrets'), (Join-Path $secretRoot 'config') -Force | Out-Null
    foreach ($f in 'secrets\a-token.json', 'secrets\a-hmac.json', 'secrets\shared.json', 'config\config.json') { Set-Content (Join-Path $secretRoot $f) 'x' }
    '{"targets":[{"type":"webhook","name":"a","url":"https://x.example/a","tokenFile":"secrets\\a-token.json","signingSecretFile":"secrets\\a-hmac.json"},{"type":"webhook","name":"b","url":"https://x.example/b","tokenFile":"secrets\\shared.json"}]}' | ConvertFrom-Json
}
It 'removing a target deletes the secret files only it used' {
    $j = New-SecretRoot
    Assert-Eq ((Get-VASetupSecretFiles $j -Name a) -join '|') 'secrets\a-token.json|secrets\a-hmac.json'
    Assert-Eq @(Get-VASetupSecretFiles $j).Count 4   # a's two, b's one, the REST credential
    $cand = @(Get-VASetupSecretFiles $j -Name a)
    Remove-VASetupTarget -Json $j -Name a
    $gone = @(Remove-VASetupOrphanSecrets -Json $j -Candidates $cand -Root $secretRoot)
    Assert-Eq $gone.Count 2
    Assert (-not (Test-Path (Join-Path $secretRoot 'secrets\a-token.json'))) 'a-token.json should be gone'
    Assert (-not (Test-Path (Join-Path $secretRoot 'secrets\a-hmac.json'))) 'a-hmac.json should be gone'
}
It 'a secret file another target still uses is kept' {
    $j = New-SecretRoot
    $j.targets[0] | Add-Member tokenFile 'secrets\shared.json' -Force
    $cand = @(Get-VASetupSecretFiles $j -Name a)
    Remove-VASetupTarget -Json $j -Name a
    $gone = @(Remove-VASetupOrphanSecrets -Json $j -Candidates $cand -Root $secretRoot)
    Assert (Test-Path (Join-Path $secretRoot 'secrets\shared.json')) 'shared.json is still used by b'
    Assert-Eq $gone.Count 1   # only a-hmac.json
}
It 'a candidate outside secrets\ is never deleted' {
    $j = New-SecretRoot
    $gone = @(Remove-VASetupOrphanSecrets -Json $j -Candidates @('secrets\..\config\config.json', 'config\config.json', (Join-Path $secretRoot 'config\config.json')) -Root $secretRoot)
    Assert-Eq $gone.Count 0
    Assert (Test-Path (Join-Path $secretRoot 'config\config.json')) 'config.json was deleted'
}
It 'a target removed and added again with the same file keeps the file' {
    $j = New-SecretRoot
    $cand = @(Get-VASetupSecretFiles $j -Name a)
    Remove-VASetupTarget -Json $j -Name a
    $j.targets += [pscustomobject]@{ type = 'webhook'; name = 'a'; url = 'https://x.example/a'; tokenFile = 'secrets\A-token.json' }   # case differs
    $gone = @(Remove-VASetupOrphanSecrets -Json $j -Candidates $cand -Root $secretRoot)
    Assert-Eq $gone.Count 1   # a-hmac.json is no longer referenced
    Assert (Test-Path (Join-Path $secretRoot 'secrets\a-token.json')) 'a-token.json was deleted'
}

Write-Host 'Health'
$t0 = [datetimeoffset]'2026-11-06T10:00:00Z'
$svcCfg = (New-MockConfig).watch.health.services
$hsCfg = (New-MockConfig).watch.health
function New-Svc([string]$Name, [string]$Status) { [pscustomobject]@{ Name = $Name; DisplayName = "Veeam $Name"; Status = $Status; StartType = 'Automatic' } }
function New-RunSession([string]$Id, [double]$HoursAgo, [string]$Type = 'BackupJob', [string]$State = 'Working', $Pct = 40, $Now = $t0) {
    [pscustomobject]@{ id = $Id; jobId = "job-$Id"; name = "Job $Id"; sessionType = $Type; state = $State; endTime = $null
        creationTime = $Now.AddHours(-$HoursAgo).ToString('o'); progress = [pscustomobject]@{ progressPercent = $Pct; processedSize = 1GB; transferredSize = 1MB } }
}

It 'service alert waits for the grace period, sends once, then recovers' {
    $h = New-VAHealthState
    $down = @((New-Svc 'VeeamBackupSvc' 'Stopped'), (New-Svc 'VeeamBrokerSvc' 'Running'))
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0).Events.Count 0
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(10)).Events.Count 0
    $r = Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(16)
    Assert-Eq $r.Events.Count 1
    $e = $r.Events[0]
    Assert-Eq "$($e.kind)|$($e.severity)|$($e.resolved)" 'health|critical|False'
    Assert ($e.fingerprint -match '/health/services$') $e.fingerprint
    Assert ($e.title -match 'not running') $e.title
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(21)).Events.Count 0
    $up = @((New-Svc 'VeeamBackupSvc' 'Running'), (New-Svc 'VeeamBrokerSvc' 'Running'))
    $r = Update-VAServiceHealth $svcCfg $up $h $t0.AddMinutes(26)
    Assert-Eq $r.Events.Count 1
    Assert-Eq "$($r.Events[0].severity)|$($r.Events[0].resolved)" 'success|True'
    Assert-Eq @($h.servicesAlerted).Count 0
    Assert-Eq (Update-VAServiceHealth $svcCfg $up $h $t0.AddMinutes(31)).Events.Count 0
}
It 'a service that restarts within the grace period sends nothing' {
    $h = New-VAHealthState
    Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'StartPending') $h $t0 | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Running') $h $t0.AddMinutes(5)).Events.Count 0
    Assert-Eq (Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Stopped') $h $t0.AddMinutes(10)).Events.Count 0
    Assert-Eq "$($h.serviceDownSince['VeeamBackupSvc'])" '2026-11-06T10:10:00Z'   # timer restarted
}
It 'a second service going down updates the alert' {
    $h = New-VAHealthState
    Update-VAServiceHealth $svcCfg @(New-Svc 'A' 'Stopped') $h $t0 | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg @(New-Svc 'A' 'Stopped') $h $t0.AddMinutes(15)).Events.Count 1
    Update-VAServiceHealth $svcCfg @((New-Svc 'A' 'Stopped'), (New-Svc 'B' 'Stopped')) $h $t0.AddMinutes(20) | Out-Null
    $r = Update-VAServiceHealth $svcCfg @((New-Svc 'A' 'Stopped'), (New-Svc 'B' 'Stopped')) $h $t0.AddMinutes(35)
    Assert-Eq $r.Events.Count 1
    Assert-Eq @($r.Events[0].details.services).Count 2
    Assert-Eq (@($r.Events[0].details.new) -join ',') 'B'
    # one recovers, one still down: no "recovered" yet
    Assert-Eq (Update-VAServiceHealth $svcCfg @((New-Svc 'A' 'Running'), (New-Svc 'B' 'Stopped')) $h $t0.AddMinutes(40)).Events.Count 0
    Assert-Eq (@($h.servicesAlerted) -join ',') 'A,B'   # same outage until everything is back
    $r = Update-VAServiceHealth $svcCfg @((New-Svc 'A' 'Running'), (New-Svc 'B' 'Running')) $h $t0.AddMinutes(45)
    Assert-Eq (@($r.Events[0].details.recovered) -join ',') 'A,B'
}
It 'reminders repeat while a service stays down; recovery waits for back up for' {
    $tm = [pscustomobject]@{ FirstAlertAfter = 15; RepeatEvery = 60; BackUpFor = 5 }
    $h = New-VAHealthState
    $down = @(New-Svc 'VeeamBackupSvc' 'Stopped'); $up = @(New-Svc 'VeeamBackupSvc' 'Running')
    Update-VAServiceHealth $svcCfg $down $h $t0 -Timing $tm | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(15) -Timing $tm).Events.Count 1
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(70) -Timing $tm).Events.Count 0   # 55 min since the alert
    $r = Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(75) -Timing $tm
    Assert-Eq $r.Events.Count 1
    Assert-Eq $r.Events[0].details.reminder 1
    Assert ($r.Events[0].title -match 'reminder 1') $r.Events[0].title
    Assert-Eq $r.Events[0].report.label 'STILL STOPPED'
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(135) -Timing $tm).Events[0].details.reminder 2
    # back up, but only for 3 minutes before relapsing: no recovery, no new alert, same outage
    Assert-Eq (Update-VAServiceHealth $svcCfg $up $h $t0.AddMinutes(140) -Timing $tm).Events.Count 0
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(143) -Timing $tm).Events.Count 0
    Assert-Eq (Update-VAServiceHealth $svcCfg $up $h $t0.AddMinutes(150) -Timing $tm).Events.Count 0
    $r = Update-VAServiceHealth $svcCfg $up $h $t0.AddMinutes(155) -Timing $tm
    Assert-Eq "$($r.Events.Count)|$($r.Events[0].resolved)" '1|True'
    Assert-Eq "$($h.servicesReminders)|$($h.servicesAlertedAt)|$(@($h.servicesAlerted).Count)" '0||0'
    # repeat 0 = alert once
    $once = [pscustomobject]@{ FirstAlertAfter = 15; RepeatEvery = 0; BackUpFor = 0 }
    $h = New-VAHealthState
    Update-VAServiceHealth $svcCfg $down $h $t0 -Timing $once | Out-Null
    Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(15) -Timing $once | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddHours(10) -Timing $once).Events.Count 0
}
It 'an outage alerted by an older version still gets reminders' {
    $tm = [pscustomobject]@{ FirstAlertAfter = 15; RepeatEvery = 60; BackUpFor = 5 }
    $h = New-VAHealthState
    $h.servicesAlerted = @('VeeamPl9Svc'); $h.serviceDownSince['VeeamPl9Svc'] = '2026-11-06T09:00:00Z'   # no servicesAlertedAt
    $down = @(New-Svc 'VeeamPl9Svc' 'Stopped')
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0 -Timing $tm).Events.Count 0
    Assert-Eq "$($h.servicesAlertedAt)" '2026-11-06T10:00:00Z'
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(60) -Timing $tm).Events[0].details.reminder 1
}
It 'service cards use the job-report layout' {
    $h = New-VAHealthState
    $svc = New-Svc 'VeeamPl9Svc' 'Stopped'
    $why = { param($s, $since) [pscustomobject]@{ Text = "The $($s.DisplayName) service terminated unexpectedly." } }
    Update-VAServiceHealth $svcCfg @($svc) $h $t0 -StopReason $why | Out-Null
    $rep = (Update-VAServiceHealth $svcCfg @($svc) $h $t0.AddMinutes(15) -StopReason $why).Events[0].report
    Assert-Eq "$($rep.header)|$($rep.title)|$($rep.label)|$($rep.icon)" 'Veeam service|Veeam VeeamPl9Svc|STOPPED|❌'
    Assert ($rep.quotes[0].text -match 'terminated unexpectedly') 'stop reason quoted'
    Assert-Eq (@($rep.facts | ForEach-Object { $_.name }) -join ',') 'Service,State,Start type'
    Assert ($rep.summary[0].Contains('time')) 'since is a time part (rendered in local time)'
    Assert-Eq $rep.summary[1] 'down 15m'
    # several: a table, like a job's objects
    $two = New-VAServiceAlertEvent -Down @($svc, (New-Svc 'VeeamCatalogSvc' 'Stopped')) -Since $h.serviceDownSince -Now $t0.AddMinutes(20)
    Assert-Eq "$($two.report.title)|$($two.report.sections[0].type)|$(@($two.report.sections[0].rows).Count)" '2 Veeam services|objects|2'
    # recovery shows how long it was down
    $r = Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamPl9Svc' 'Running') $h $t0.AddMinutes(45)
    Assert-Eq "$($r.Events[0].report.label)|$($r.Events[0].report.summary[-1])" 'RUNNING AGAIN|down 45m'
}
It 'timings: shared under watch.health, overridable per check, graceMinutes still read' {
    $hcfg = (New-MockConfig).watch.health
    $tm = Get-VAHealthTiming $hcfg 'services'
    Assert-Eq "$($tm.FirstAlertAfter)|$($tm.RepeatEvery)|$($tm.BackUpFor)" '15|60|5'
    $hcfg.sessions.repeatEveryMinutes = 240
    Assert-Eq (Get-VAHealthTiming $hcfg 'sessions').RepeatEvery 240
    $hcfg.services.graceMinutes = 10
    Assert-Eq (Get-VAHealthTiming $hcfg 'services').FirstAlertAfter 10
}
It 'stuck sessions and watcher failures send reminders' {
    $tm = [pscustomobject]@{ FirstAlertAfter = 0; RepeatEvery = 60; BackUpFor = 0 }
    $h = New-VAHealthState
    $s = New-RunSession 'r' 13
    Assert-Eq (Update-VAStuckSessions $stuckCfg @($s) $h $t0 -Timing $tm).Events.Count 1
    Assert-Eq (Update-VAStuckSessions $stuckCfg @($s) $h $t0.AddMinutes(30) -Timing $tm).Events.Count 0
    $r = Update-VAStuckSessions $stuckCfg @($s) $h $t0.AddMinutes(60) -Timing $tm
    Assert-Eq "$($r.Events.Count)|$($r.Events[0].details.reminder)" '1|1'
    Assert ($r.Events[0].title -match 'still appears stuck') $r.Events[0].title
    $wc = (New-MockConfig).watch.health.watcher
    $h = New-VAHealthState
    foreach ($m in 0, 5, 10) { Update-VAWatcherHealth $wc $h $t0.AddMinutes($m) -Failed -ErrorMessage 'x' -Timing $tm | Out-Null }
    Assert $h.watchAlerted
    Assert-Eq (Update-VAWatcherHealth $wc $h $t0.AddMinutes(40) -Failed -ErrorMessage 'x' -Timing $tm).Events.Count 0
    $r = Update-VAWatcherHealth $wc $h $t0.AddMinutes(70) -Failed -ErrorMessage 'x' -Timing $tm
    Assert-Eq "$($r.Events.Count)|$($r.Events[0].details.reminder)" '1|1'
}
It 'quiet periods hold service alerts and restart the timers' {
    $h = New-VAHealthState
    $down = @(New-Svc 'VeeamBackupSvc' 'Stopped')
    Update-VAServiceHealth $svcCfg $down $h $t0 | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(20) -Quiet).Events.Count 0
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(30)).Events.Count 0   # 10 min since the quiet run
    Assert-Eq (Update-VAServiceHealth $svcCfg $down $h $t0.AddMinutes(36)).Events.Count 1
}
It 'detects an upgrade from an installer process and settles afterwards' {
    $h = New-VAHealthState; $h.vbrVersion = '13.1.0.411'
    $sig = [pscustomobject]@{ Installers = @('Veeam.Backup.Setup.exe (42)'); MsiInProgress = $false; Version = '13.1.0.411' }
    $q = Update-VAQuietState $hsCfg $sig $h $t0 $true
    Assert $q.Quiet; Assert ($q.Reason -match 'upgrade in progress') $q.Reason
    $done = [pscustomobject]@{ Installers = @(); MsiInProgress = $false; Version = '13.1.1.100' }
    $q = Update-VAQuietState $hsCfg $done $h $t0.AddMinutes(40) $false
    Assert $q.Quiet 'quiet after the version changed'
    Assert-Eq $q.Events.Count 1
    Assert-Eq "$($q.Events[0].kind)|$($q.Events[0].severity)" 'health|info'
    Assert ($q.Events[0].title -match '13\.1\.1\.100') $q.Events[0].title
    Assert-Eq $h.vbrVersion '13.1.1.100'
    $q = Update-VAQuietState $hsCfg $done $h $t0.AddMinutes(75) $false
    Assert (-not $q.Quiet) "still quiet: $($q.Reason)"
    Assert-Eq $q.Events.Count 0
}
It 'Windows Installer activity counts only while Veeam services are down' {
    $sig = [pscustomobject]@{ Installers = @(); MsiInProgress = $true; Version = $null }
    Assert (-not (Update-VAQuietState $hsCfg $sig (New-VAHealthState) $t0 $false).Quiet)
    Assert ((Update-VAQuietState $hsCfg $sig (New-VAHealthState) $t0 $true).Quiet)
}
It 'an installer signal that never goes away stops pausing alerts' {
    $h = New-VAHealthState; $h.upgradeSince = '2026-11-06T03:00:00Z'
    $sig = [pscustomobject]@{ Installers = @('VeeamSetupHelper.exe (7)'); MsiInProgress = $false; Version = $null }
    Assert (-not (Update-VAQuietState $hsCfg $sig $h $t0 $false).Quiet)
}
It 'a whole upgrade, run by run like the watcher, sends no service alert' {
    # 5-minute watcher, first alert after 5 min (the threshold for the live test). Setup wizard first, then
    # installer stages with gaps between them, a run that sees no signal at all, then services back.
    $tm = [pscustomobject]@{ FirstAlertAfter = 5; RepeatEvery = 60; BackUpFor = 5 }
    $h = New-VAHealthState; $h.vbrVersion = '13.1.0.411'
    $sig = { param($inst, $msi, $svc, $ver = '13.1.0.411') [pscustomobject]@{ Installers = @($inst | Where-Object { $_ }); MsiInProgress = $msi; MsiService = $svc; Version = $ver } }
    $up = @(New-Svc 'VeeamBackupSvc' 'Running'), (New-Svc 'VeeamMountSvc' 'Running')
    $down = @(New-Svc 'VeeamBackupSvc' 'Stopped'), (New-Svc 'VeeamMountSvc' 'Stopped')
    $late = @(New-Svc 'VeeamBackupSvc' 'Running'), (New-Svc 'VeeamMountSvc' 'Stopped')
    $runs = @(
        ,@(0, (& $sig $null $false $false), $up, $false)
        ,@(5, (& $sig 'Setup.exe (10)' $false $false), $up, $true)               # wizard open (Veeam-signed, from the ISO)
        ,@(10, (& $sig 'Setup.exe (10)' $true $true), $down, $true)
        ,@(15, (& $sig 'Setup.exe (10)' $true $true), $down, $true)
        ,@(20, (& $sig $null $false $true), $down, $true)                         # between stages: only msiserver up
        ,@(25, (& $sig $null $false $false $null), $down, $false)                 # nothing visible, exe mid-replace
        ,@(30, (& $sig 'Setup.exe (10)' $true $true $null), $down, $true)
        ,@(35, (& $sig $null $false $false '13.1.1.100'), $late, $false)          # done; one service still starting
        ,@(40, (& $sig $null $false $false '13.1.1.100'), $up, $false)
        ,@(45, (& $sig $null $false $false '13.1.1.100'), $up, $false)
    )
    $sent = @()
    foreach ($r in $runs) {
        $now = $t0.AddMinutes($r[0]); $svcs = $r[2]
        $q = Update-VAQuietState $hsCfg $r[1] $h $now ([bool]@($svcs | Where-Object Status -ne 'Running').Count)
        if ($q.Upgrading -ne $r[3]) { throw "upgrading at +$($r[0]): $($q.Upgrading)" }
        $sent += @($q.Events) + @((Update-VAServiceHealth $svcCfg $svcs $h $now -Quiet:$q.Quiet -Timing $tm).Events)
    }
    Assert-Eq (@($sent | ForEach-Object { $_.status }) -join ',') 'Updated'
    Assert-Eq "$($h.upgradeSince)" ''
    # A service that never comes back is reported once the settle period is over.
    $q = Update-VAQuietState $hsCfg (& $sig $null $false $false '13.1.1.100') $h $t0.AddMinutes(70) $true
    Assert (-not $q.Quiet) $q.Reason
    Update-VAServiceHealth $svcCfg $late $h $t0.AddMinutes(70) -Timing $tm | Out-Null
    $r = Update-VAServiceHealth $svcCfg $late $h $t0.AddMinutes(75) -Timing $tm
    Assert-Eq (@($r.Events | ForEach-Object status) -join ',') 'ServiceDown'
}
It 'Windows Installer service running counts only while services are down' {
    $sig = [pscustomobject]@{ Installers = @(); MsiInProgress = $false; MsiService = $true; Version = $null }
    Assert (-not (Update-VAQuietState $hsCfg $sig (New-VAHealthState) $t0 $false).Quiet)
    $q = Update-VAQuietState $hsCfg $sig (New-VAHealthState) $t0 $true
    Assert ($q.Quiet -and $q.Upgrading)
}
It 'settling after an upgrade is quiet but lets the watcher read VBR' {
    $h = New-VAHealthState; $h.quietUntil = '2026-11-06T10:20:00Z'
    $q = Update-VAQuietState $hsCfg ([pscustomobject]@{ Installers = @(); MsiInProgress = $false; MsiService = $false; Version = $null }) $h $t0 $false
    Assert ($q.Quiet -and -not $q.Upgrading) "$($q.Quiet) $($q.Upgrading)"
}
It 'no "watcher not running" alert during or just after an upgrade' {
    $c = New-MockConfig
    $st = [ordered]@{ lastWatchUtc = $t0.AddHours(-2).ToString('o'); health = New-VAHealthState }
    $st.health.upgradeSince = $t0.AddMinutes(-90).ToString('o')
    Assert ($null -eq (Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0)) 'during'
    $st.health.upgradeSince = $null; $st.health.quietUntil = $t0.AddMinutes(10).ToString('o')
    Assert ($null -eq (Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0)) 'settling'
}
It 'maintenance mode is quiet until it ends' {
    $h = New-VAHealthState; $h.maintenanceUntil = '2026-11-06T11:00:00Z'; $h.maintenanceReason = 'patching'
    $q = Update-VAQuietState $hsCfg $null $h $t0 $false
    Assert $q.Quiet; Assert ($q.Reason -match 'patching') $q.Reason
    Assert (-not (Update-VAQuietState $hsCfg $null $h $t0.AddHours(2) $false).Quiet)
}

$stuckCfg = (New-MockConfig).watch.health.sessions
It 'stuck sessions: usual run time, minimum, no history, exclusions' {
    $script:calls = 0
    $typ = { param($s) $script:calls++; switch ($s.id) { 'fast' { [timespan]::FromMinutes(30) } 'slow' { [timespan]::FromHours(2) } default { $null } } }
    $sessions = @(
        (New-RunSession 'fast' 3)                              # 3 h, usually 30 min: limit max(2 h, 1.5 h) -> stuck
        (New-RunSession 'slow' 3)                              # 3 h, usually 2 h: limit 6 h -> fine
        (New-RunSession 'nohist' 3)                            # 3 h, no history: limit 12 h -> fine
        (New-RunSession 'young' 1)                             # under minHours: history not even asked
        (New-RunSession 'copy' 30 'BackupCopyJob')             # backup copy: excluded
        (New-RunSession 'idle' 30 'BackupJob' 'Idle')          # waiting: excluded
    )
    $h = New-VAHealthState
    $r = Update-VAStuckSessions $stuckCfg $sessions $h $t0 -TypicalDuration $typ
    Assert-Eq (@($r.Events | ForEach-Object { $_.details.sessionId }) -join ',') 'fast'
    Assert-Eq $script:calls 3
    $e = $r.Events[0]
    Assert-Eq "$($e.kind)|$($e.severity)" 'health|warning'
    Assert ($e.fingerprint -match '/job/job-fast$') "same fingerprint as the job's report: $($e.fingerprint)"
    # next run: no repeat, history not asked again
    $r = Update-VAStuckSessions $stuckCfg $sessions $h $t0.AddMinutes(5) -TypicalDuration $typ
    Assert-Eq $r.Events.Count 0; Assert-Eq $script:calls 3
    # no history: stuck after 12 h
    $late = @(New-RunSession 'nohist' 12.5)
    $r = Update-VAStuckSessions $stuckCfg $late (New-VAHealthState) $t0 -TypicalDuration $typ
    Assert-Eq $r.Events.Count 1
}
It 'stuck sessions: a per-job limit applies as given, below minHours too' {
    $cfg = (New-MockConfig).watch.health.sessions
    $s = New-RunSession 'quick' 0.1
    $cfg.jobs = @([ordered]@{ job = $s.name; hours = 0.05 })
    Assert-Eq (Update-VAStuckSessions $cfg @($s) (New-VAHealthState) $t0).Events.Count 1
    $other = New-RunSession 'other' 0.1
    Assert-Eq (Update-VAStuckSessions $cfg @($other) (New-VAHealthState) $t0).Events.Count 0
}
It 'stuck sessions: no progress for noProgressMinutes' {
    $h = New-VAHealthState
    $s = New-RunSession 'stall' 0.5 -Pct 55
    Assert-Eq (Update-VAStuckSessions $stuckCfg @($s) $h $t0).Events.Count 0
    $s2 = New-RunSession 'stall' 0.5 -Pct 60 -Now $t0.AddHours(2)   # moved: timer restarts
    $s2.creationTime = $s.creationTime
    Assert-Eq (Update-VAStuckSessions $stuckCfg @($s2) $h $t0.AddHours(2)).Events.Count 0
    $r = Update-VAStuckSessions $stuckCfg @($s2) $h $t0.AddHours(6.1)
    Assert-Eq $r.Events.Count 1
    Assert-Eq $r.Events[0].details.reason 'stalled'
    # finished: forgotten
    $s2.state = 'Stopped'
    Update-VAStuckSessions $stuckCfg @($s2) $h $t0.AddHours(7) | Out-Null
    Assert-Eq @($h.stuckAlerted).Count 0; Assert-Eq $h.sessionProgress.Count 0
}
It 'stuck sessions: per-job limits' {
    $c = (New-MockConfig).watch.health.sessions
    $c.jobs = @([pscustomobject]@{ job = 'Job big*'; hours = 24 })
    $typ = { param($s) [timespan]::FromMinutes(10) }
    Assert-Eq (Update-VAStuckSessions $c @(New-RunSession 'big1' 20) (New-VAHealthState) $t0 -TypicalDuration $typ).Events.Count 0
    Assert-Eq (Update-VAStuckSessions $c @(New-RunSession 'small' 20) (New-VAHealthState) $t0 -TypicalDuration $typ).Events.Count 1
}
It 'watcher failures alert after three in a row, once, and recover' {
    $wc = (New-MockConfig).watch.health.watcher
    $h = New-VAHealthState
    Assert-Eq (Update-VAWatcherHealth $wc $h $t0 -Failed -ErrorMessage 'boom').Events.Count 0
    Assert-Eq (Update-VAWatcherHealth $wc $h $t0.AddMinutes(5) -Failed -ErrorMessage 'boom' -Quiet).Events.Count 0   # not counted
    Assert-Eq $h.watchFailures 1
    Assert-Eq (Update-VAWatcherHealth $wc $h $t0.AddMinutes(10) -Failed -ErrorMessage 'boom').Events.Count 0
    $r = Update-VAWatcherHealth $wc $h $t0.AddMinutes(15) -Failed -ErrorMessage 'Cannot connect'
    Assert-Eq $r.Events.Count 1; Assert ($r.Events[0].text -match 'Cannot connect')
    Assert-Eq (Update-VAWatcherHealth $wc $h $t0.AddMinutes(20) -Failed -ErrorMessage 'x').Events.Count 0
    $r = Update-VAWatcherHealth $wc $h $t0.AddMinutes(25)
    Assert-Eq "$($r.Events.Count)|$($r.Events[0].resolved)" '1|True'
    Assert-Eq $h.watchFailures 0
    Assert-Eq (Update-VAWatcherHealth $wc $h $t0.AddMinutes(30)).Events.Count 0
}
It 'flapping: one card instead of every change, then one when it settles' {
    $f0 = [datetimeoffset]::new(2026, 11, 6, 10, 0, 0, [timespan]::Zero)
    $fs = Get-VAFlapSettings (New-MockConfig)
    Assert-Eq "$($fs.Changes)|$($fs.Within)|$($fs.Settle)" '4|60|30'
    $flaps = [ordered]@{}
    $svc = [pscustomobject]@{ Name = 'VeeamBackupSvc'; DisplayName = 'Veeam Backup Service'; Status = 'Stopped'; StartType = 'Automatic' }
    $down = { New-VAServiceAlertEvent -Down @($svc) -New @($svc) -Since @{ VeeamBackupSvc = (Get-VAIso $f0) } -Now $f0 }
    $up = { New-VAServiceAlertEvent -Recovered @('VeeamBackupSvc') -Services @($svc) -OutageSince (Get-VAIso $f0) -Now $f0 }
    $sent = @()
    for ($i = 0; $i -lt 8; $i++) {
        $e = if ($i % 2) { & $up } else { & $down }
        $sent += @(Invoke-VAFlapGate -Event $e -Flaps $flaps -Settings $fs -Now $f0.AddMinutes($i * 5))
    }
    # down, up, down pass; the 4th change becomes the flapping card; the rest are held
    Assert-Eq $sent.Count 4
    Assert-Eq "$($sent[3].status)|$($sent[3].report.label)" 'Flapping|FLAPPING'
    Assert-Eq @($sent | Where-Object { $_.status -eq 'Flapping' }).Count 1
    $fp = $sent[0].fingerprint
    Assert $flaps[$fp].flapping 'marked flapping'
    # a reminder while flapping is held too
    $rem = New-VAServiceAlertEvent -Down @($svc) -Since @{ VeeamBackupSvc = (Get-VAIso $f0) } -Reminder 1 -Now $f0
    Assert-Eq @(Invoke-VAFlapGate -Event $rem -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(40)).Count 0
    # not yet settled 20 min after the last change (35 min)...
    Assert-Eq @(Get-VAFlapSettledEvents -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(55)).Count 0
    # the reminder says it's down again, so settling now would report a problem; it comes back up at 41 min
    Assert-Eq @(Invoke-VAFlapGate -Event (& $up) -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(41)).Count 0
    Assert-Eq @(Get-VAFlapSettledEvents -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(66)).Count 0
    # ...settled 30 min after that last change, and it ended up running: settled OK
    $s = @(Get-VAFlapSettledEvents -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(72))
    Assert-Eq "$($s.Count)|$($s[0].resolved)|$($s[0].report.label)" '1|True|SETTLED · OK'
    # a settled card that can't be delivered stays due; once delivered the entry goes
    Assert-Eq (Send-VAFlapSettled -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(72) -Send { throw 'targets down' }) 0
    Assert $flaps.Contains($fp) 'kept for a retry'
    $got = [System.Collections.Generic.List[object]]::new()
    Assert-Eq (Send-VAFlapSettled -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(77) -Send { param($e) $got.Add($e) }) 1
    Assert (-not $flaps.Contains($fp)) 'entry cleared'
    # one that ends up down settles as a problem
    $flaps2 = [ordered]@{}
    for ($i = 0; $i -lt 5; $i++) { $null = Invoke-VAFlapGate -Event $(if ($i % 2) { & $up } else { & $down }) -Flaps $flaps2 -Settings $fs -Now $f0.AddMinutes($i) }
    $s = @(Get-VAFlapSettledEvents -Flaps $flaps2 -Settings $fs -Now $f0.AddMinutes(40))
    Assert-Eq "$($s[0].resolved)|$($s[0].severity)|$($s[0].report.label)" 'False|critical|SETTLED · STILL A PROBLEM'
    # stuck sessions and other kinds pass straight through
    $other = New-VAEvent -Kind session -Severity critical -Title 'x' -Fingerprint 'job|1'
    Assert-Eq @(Invoke-VAFlapGate -Event $other -Flaps $flaps -Settings $fs -Now $f0).Count 1
    # disabled: everything passes
    $off = [pscustomobject]@{ Enabled = $false; Changes = 1; Within = 60; Settle = 30 }
    Assert-Eq @(Invoke-VAFlapGate -Event (& $down) -Flaps ([ordered]@{}) -Settings $off -Now $f0).Count 1
}
It 'flapping: an alert that fails to send is not a change' {
    $f0 = [datetimeoffset]::new(2026, 11, 6, 10, 0, 0, [timespan]::Zero)
    $fs = Get-VAFlapSettings (New-MockConfig)
    $flaps = [ordered]@{}
    $svc = [pscustomobject]@{ Name = 'VeeamBackupSvc'; DisplayName = 'Veeam Backup Service'; Status = 'Stopped'; StartType = 'Automatic' }
    $down = New-VAServiceAlertEvent -Down @($svc) -New @($svc) -Since @{ VeeamBackupSvc = (Get-VAIso $f0) } -Now $f0
    # the service stays down while Discord is unreachable for six runs: every attempt fails...
    for ($i = 0; $i -lt 6; $i++) {
        $threw = $false
        try { Send-VAFlapGated -Event $down -Flaps $flaps -Settings $fs -Now $f0.AddMinutes($i * 5) -Send { throw 'discord down' } } catch { $threw = $true }
        Assert $threw 'the failure reaches the caller (so it retries)'
    }
    Assert (-not $flaps.Contains($down.fingerprint)) 'failed sends left no trace'
    # ...and when Discord is back, the real alert goes out, not a "flapping" card
    $got = [System.Collections.Generic.List[object]]::new()
    Send-VAFlapGated -Event $down -Flaps $flaps -Settings $fs -Now $f0.AddMinutes(30) -Send { param($e) $got.Add($e) }
    Assert-Eq "$($got.Count)|$($got[0].status)" '1|ServiceDown'
}
It 'masks webhook secrets in errors' {
    Assert-Eq (Format-VASafeUrl 'https://prod-1.westus.logic.azure.com:443/workflows/abc/triggers/manual/paths/invoke?api-version=1&sig=SECRET') 'https://prod-1.westus.logic.azure.com:443/…'
    Assert-Eq (Format-VASafeUrl 'https://localhost:9419/api/v1/sessions?limit=1') 'https://localhost:9419/api/v1/sessions'
    Assert-Eq (Hide-VAUrlSecret 'POST https://hooks.example/x/TOKEN failed' 'https://hooks.example/x/TOKEN') 'POST https://hooks.example/… failed'
    Assert-Eq (Format-VASafeUrl 'https://user:12345@hooks.example/x/TOKEN') 'https://hooks.example/…'
    Assert-Eq (Format-VASafeUrl 'http://[2001:db8::1]:8080/x/TOKEN') 'http://[2001:db8::1]:8080/…'
    Assert-Eq (Format-VASafeUrl 'https://[::1]:9419/api/v1/x') 'https://[::1]:9419/api/v1/x'
}
It 'sample and preview cards are marked and page nobody' {
    $evt = New-VAWatcherAlertEvent -Failures 3 -Since '2026-11-06T10:00:00Z' -LastError 'x' -LastGood '2026-11-06T09:55:00Z' -Now ([datetimeoffset]'2026-11-06T10:15:00Z')
    $evt.mention = 'Failure'; $evt['mentionExtra'] = @('<@&222222222222222222>')
    $fp = $evt.fingerprint
    $evt = Set-VASampleEvent $evt -Label Preview
    Assert ($evt.report.title.StartsWith('[Preview] ')) "card title: $($evt.report.title)"
    Assert ($evt.title.StartsWith('[Preview] ')) 'event title'
    Assert ($null -eq $evt.mention -and -not $evt.Contains('mentionExtra')) 'mentions kept'
    Assert-Eq $evt.fingerprint "sample:$fp"
    Assert ((ConvertTo-VADiscordEmbeds $evt.report)[0].title.Contains('[Preview]')) 'not on the Discord card'
}
It 'analyzer all clear has a card' {
    $e = New-VAAnalyzerAlertEvent -NewViolations @() -AllViolations @() -LastRun ([pscustomobject]@{ endTime = '2026-11-06T10:00:00Z' })
    Assert-Eq "$($e.resolved)|$($e.report.label)|$($e.report.status)" 'True|ALL CLEAR|success'
}
It 'digest schedule keeps local time across a clock change' {
    $tz = [TimeZoneInfo]::FindSystemTimeZoneById('GMT Standard Time')   # London: BST ends 2026-10-25 02:00
    $d = [pscustomobject]@{ name = 'daily'; schedule = [pscustomobject]@{ every = 'day'; at = '08:00' } }
    # Sunday 01:30 BST is 00:30Z, before Sunday's 08:00: the last occurrence is Saturday 08:00 BST = 07:00Z
    Assert-Eq (Get-VADigestOccurrence -Digest $d -Now ([datetimeoffset]'2026-10-25T00:30:00Z') -TimeZone $tz).ToString('u') '2026-10-24 07:00:00Z'
    # after the change (GMT), Sunday 08:00 is 08:00Z
    Assert-Eq (Get-VADigestOccurrence -Digest $d -Now ([datetimeoffset]'2026-10-25T09:00:00Z') -TimeZone $tz).ToString('u') '2026-10-25 08:00:00Z'
    $w = [pscustomobject]@{ name = 'weekly'; schedule = [pscustomobject]@{ every = 'week'; day = 'Saturday'; at = '08:00' } }
    Assert-Eq (Get-VADigestOccurrence -Digest $w -Now ([datetimeoffset]'2026-10-26T12:00:00Z') -TimeZone $tz).ToString('u') '2026-10-24 07:00:00Z'
    # the run that went out Saturday 08:00 BST counts: no second digest early Sunday
    $due = Get-VADigestDue -Digest $d -LastRun '2026-10-24T07:05:00Z' -Now ([datetimeoffset]'2026-10-25T01:10:00Z') -TimeZone $tz
    Assert (-not $due.Due) 'not due again after the clocks go back'
}
It 'splits a Discord embed over 6000 characters' {
    $fields = 1..12 | ForEach-Object { @{ name = "Field $_"; value = ('x' * 1000) } }
    $big = [ordered]@{ color = 1; title = 'Big'; description = ('d' * 3000); fields = @($fields) }
    $parts = @(Split-VAOversizedEmbed $big)
    Assert ($parts.Count -ge 3) "split into $($parts.Count)"
    foreach ($p in $parts) { Assert ((Measure-VAEmbed $p) -le 6000) "part is $(Measure-VAEmbed $p) chars" }
    Assert-Eq (@($parts | ForEach-Object { @($_.fields).Count } | Measure-Object -Sum).Sum) 12
    Assert-Eq $parts[0].title 'Big'
    Assert-DiscordLimits @($big) | Out-Null
}
It 'a long Discord report that fails partway is not posted twice' {
    $cfg = @{ discord = @{ webhookUrl = 'https://discord.com/api/webhooks/1/aaa' } }
    $embeds = @(1..3 | ForEach-Object { [ordered]@{ color = 1; title = "Part $_"; description = ('x' * 4000) } })   # 3 messages
    # second message fails: no throw, a note follows, nothing is reposted
    $posts = [System.Collections.Generic.List[string]]::new()
    $n = 0
    Send-VADiscord -Config $cfg -Embeds $embeds -Post { param($u, $j, $f) $script:n++; if ($script:n -eq 2) { throw 'HTTP 500' }; $posts.Add($j) }
    Assert-Eq $posts.Count 2
    Assert ($posts[0] -match 'Part 1') 'first part posted'
    Assert ($posts[1] -match 'could not be sent' -and $posts[1] -match '2 more parts') "note: $($posts[1])"
    # first message fails: throws, so the caller retries the whole report
    $threw = $false
    try { Send-VADiscord -Config $cfg -Embeds $embeds -Post { throw 'HTTP 500' } } catch { $threw = $true }
    Assert $threw 'nothing posted yet: safe to retry'
    # a single message that works
    $one = [System.Collections.Generic.List[string]]::new()
    Send-VADiscord -Config $cfg -Embeds @($embeds[0]) -Post { param($u, $j, $f) $one.Add($j) }
    Assert-Eq $one.Count 1
}
It 'flapping state survives a save and reload' {
    $p = Join-Path $tmp 'flap-state.json'; Set-VAStatePath $p
    Update-VAState { param($s) $s.flapping['health|services'] = [ordered]@{ changes = @('2026-11-06T10:00:00Z'); flapping = $true; since = '2026-11-06T10:00:00Z'; last = [ordered]@{ title = 't'; resolved = $false } } } | Out-Null
    $f = (Read-VAState).flapping['health|services']
    Assert-Eq "$($f['changes'][0])|$($f['flapping'])|$($f['since'])" '2026-11-06T10:00:00Z|True|2026-11-06T10:00:00Z'
}
It 'health state survives a save and reload' {
    $p = Join-Path $tmp 'health-state.json'; Set-VAStatePath $p
    Update-VAState { param($s) $s.health.serviceDownSince['VeeamBackupSvc'] = '2026-11-06T10:00:00Z'; $s.health.servicesAlerted = @('VeeamBackupSvc')
        $s.health.sessionProgress['x'] = [ordered]@{ p = '1|2|3'; at = '2026-11-06T09:00:00Z'; t = 1800 }; $s.health.watchFailures = 2 } | Out-Null
    $h = (Read-VAState).health
    Assert-Eq $h.serviceDownSince['VeeamBackupSvc'] '2026-11-06T10:00:00Z'
    Assert-Eq $h.sessionProgress['x']['at'] '2026-11-06T09:00:00Z'
    Assert-Eq "$($h.servicesAlerted)|$($h.watchFailures)" 'VeeamBackupSvc|2'
    # the watcher's save leaves maintenance alone
    Set-VAMaintenance -Until $t0.AddHours(1) -Reason 'patching' | Out-Null
    $h.watchFailures = 0; Save-VAHealthState $h
    $h2 = (Read-VAState).health
    Assert-Eq "$($h2.maintenanceReason)|$($h2.watchFailures)" 'patching|0'
    Set-VAMaintenance -Off | Out-Null
    Assert ($null -eq (Read-VAState).health.maintenanceUntil)
}
It 'digest health note and stale-watcher alert' {
    $st = New-VAState
    Assert ($null -eq (Get-VAHealthNote -State $st -Now $t0))
    $st.lastWatchUtc = $t0.AddMinutes(-3).ToString('o')
    $st.health.servicesAlerted = @('VeeamBackupSvc')
    Assert ((Get-VAHealthNote -State $st -Now $t0) -match 'VeeamBackupSvc')
    $c = New-MockConfig
    Assert ($null -eq (Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0))
    $st.lastWatchUtc = $t0.AddHours(-2).ToString('o')
    $e = Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0
    Assert ($e -and $e.kind -eq 'health') 'stale event'
    Assert ((Get-VAHealthNote -State $st -Now $t0) -match 'last completed 2h') (Get-VAHealthNote -State $st -Now $t0)
    $st.health.staleAlertedAt = $t0.AddHours(-1).ToString('o')
    Assert ($null -eq (Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0)) 'once a day'
}
It 'health events render for Discord, Teams and plain text' {
    $h = New-VAHealthState
    Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Stopped') $h $t0 | Out-Null
    $evts = @(
        (Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Stopped') $h $t0.AddMinutes(20)).Events
        (Update-VAStuckSessions $stuckCfg @(New-RunSession 'r' 13) (New-VAHealthState) $t0).Events
        (New-VAWatcherAlertEvent -Failures 3 -Since $t0.ToString('o') -LastError 'Cannot connect to the local Veeam backup server')
        (New-VAVersionChangeEvent -From '13.1.0.411' -To '13.1.1.100')
    )
    Assert-Eq $evts.Count 4
    $o = Get-VADiscordRenderOptions (New-MockConfig)
    foreach ($ev in $evts) {
        $e = ConvertTo-VADiscordEmbeds $ev.report @o
        Assert-DiscordLimits @($e) | Out-Null
        $samples.Add(@{ Content = ''; Embeds = @($e) })
        New-VATeamsPayload -Report $ev.report | ConvertFrom-Json | Out-Null
        Assert ((ConvertTo-VAPlainText -Report $ev.report).Length -gt 10)
        ConvertTo-VAEventJson $ev | ConvertFrom-Json | Out-Null
    }
}
It 'config defaults include the health block' {
    $c = New-MockConfig
    Assert-Eq "$($c.watch.health.firstAlertAfterMinutes)|$($c.watch.health.repeatEveryMinutes)|$($c.watch.health.backUpForMinutes)" '15|60|5'
    Assert (@($c.watch.health.services.required) -contains 'VeeamBackupSvc')
    Assert-Eq $c.watch.health.watcher.failureAlertAfter 3
}

It 'the "watcher not running" alert ignores an upgrade that has lasted longer than upgrade.maxHours' {
    $c = New-MockConfig
    $st = [ordered]@{ lastWatchUtc = $t0.AddDays(-10).ToString('o'); health = New-VAHealthState }
    $st.health.upgradeSince = $t0.AddDays(-10).ToString('o')
    $e = Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0
    Assert ($e -and $e.details.check -eq 'watcherStale') 'a watcher dead since mid-upgrade was not reported'
    $st.health.upgradeSince = $t0.AddMinutes(-10).ToString('o')
    Assert ($null -eq (Get-VAWatcherStaleEvent -Config $c -State $st -Now $t0)) 'a fresh upgrade should still pause the alert'
}
It 'stuck sessions: an all-zero progress signature is not a stall' {
    $zero = { param($now) [pscustomobject]@{ id = 'z'; jobId = 'job-z'; name = 'Job z'; sessionType = 'BackupJob'; state = 'Working'; endTime = $null
            creationTime = $now.AddMinutes(-30).ToString('o'); progress = [pscustomobject]@{ progressPercent = 0; processedSize = 0; transferredSize = 0 } } }
    $h = New-VAHealthState
    Assert-Eq (Update-VAStuckSessions $stuckCfg @(& $zero $t0) $h $t0).Events.Count 0
    $later = $t0.AddMinutes(241)
    $s = & $zero $t0; $s.creationTime = $later.AddMinutes(-30).ToString('o')
    Assert-Eq (Update-VAStuckSessions $stuckCfg @($s) $h $later).Events.Count 0
}
It 'watcher alert keeps a multi-line error inside the quote' {
    $e = New-VAWatcherAlertEvent -Failures 3 -Since $t0.AddMinutes(-15) -LastError "Cannot connect`r`n  at line 1`n`nTry later" -Now $t0
    Assert-Eq $e.report.quotes[0].text 'Cannot connect at line 1 Try later'
}
It 'service alert text names the computer after "on"' {
    $h = New-VAHealthState
    Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Stopped') $h $t0 | Out-Null
    $e = (Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Stopped') $h $t0.AddMinutes(16)).Events[0]
    Assert ($e.markdown -match "not running on $([regex]::Escape($env:COMPUTERNAME)):") $e.markdown
    $r = (Update-VAServiceHealth $svcCfg @(New-Svc 'VeeamBackupSvc' 'Running') $h $t0.AddMinutes(26)).Events
    Assert ($r.Count -eq 1 -and $r[0].markdown -match "Running again on $([regex]::Escape($env:COMPUTERNAME)):") "$($r.markdown)"
}
It 'an alerted service that leaves the snapshot is dropped without a "running again" card' {
    $h = New-VAHealthState
    $other = New-Svc 'VeeamBrokerSvc' 'Running'
    Update-VAServiceHealth $svcCfg @((New-Svc 'VeeamBackupSvc' 'Stopped'), $other) $h $t0 | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg @((New-Svc 'VeeamBackupSvc' 'Stopped'), $other) $h $t0.AddMinutes(16)).Events.Count 1
    Assert-Eq (@($h.servicesAlerted) -join ',') 'VeeamBackupSvc'
    foreach ($m in 26, 40, 60) { Assert-Eq (Update-VAServiceHealth $svcCfg @($other) $h $t0.AddMinutes($m)).Events.Count 0 }
    Assert-Eq @($h.servicesAlerted).Count 0
    Assert ($null -eq $h.servicesAlertedAt) 'reminder clock kept'
}
It 'a required service reported Missing stays alerted' {
    $h = New-VAHealthState
    $miss = [pscustomobject]@{ Name = 'VeeamBackupSvc'; DisplayName = 'VeeamBackupSvc'; Status = 'Missing'; StartType = '' }
    Update-VAServiceHealth $svcCfg @($miss) $h $t0 | Out-Null
    Assert-Eq (Update-VAServiceHealth $svcCfg @($miss) $h $t0.AddMinutes(16)).Events.Count 1
    Assert-Eq (Update-VAServiceHealth $svcCfg @($miss) $h $t0.AddMinutes(30)).Events.Count 0
    Assert-Eq (@($h.servicesAlerted) -join ',') 'VeeamBackupSvc'
}
It 'service include/exclude names with brackets match literally' {
    $r = (Get-VAServiceSnapshot ([ordered]@{ include = @('Veeam[x]*'); exclude = @(); required = @('NoSuchSvc[1]') }))
    Assert-Eq (@($r | Where-Object Status -eq 'Missing' | ForEach-Object Name) -join ',') 'NoSuchSvc[1]'
}
It 'Test-VANameMatch: literal brackets match, wildcards work, a bad pattern matches nothing' {
    Assert (Test-VANameMatch 'Repo [old]' 'Repo [old]') 'a name with brackets matches itself'
    Assert (Test-VANameMatch 'Veeam[x' 'Veeam[x') 'even when the pattern is not a valid wildcard'
    Assert (-not (Test-VANameMatch 'Veeam[xy' 'Veeam[x')) 'an invalid pattern matches nothing else'
    Assert (Test-VANameMatch 'Veeam Backup' 'Veeam*') '* still works'
    Assert (Test-VANameMatch 'Job 1' 'Job ?') '? still works'
    Assert (-not (Test-VANameMatch 'Other' 'Veeam*')) 'no match'
    Assert (-not (Test-VANameMatch 'x' '')) 'empty pattern'
    Assert (-not (Test-VANameMatch 'x' $null)) 'null pattern'
    Assert (-not (Test-VANameMatch $null 'a*')) 'null name'
    Assert (Test-VAWildcardPattern 'Veeam*') 'valid'
    Assert (-not (Test-VAWildcardPattern 'Veeam[x')) 'invalid'
}
It 'Test-VAJobMatch: an invalid exclude pattern does not throw' {
    $m = @{ jobs = @('*'); exclude = @('Veeam[x') }
    Assert (Test-VAJobMatch $m 'Backup 1' 'Backup') 'still matches'
    Assert (-not (Test-VAJobMatch @{ jobs = @('Veeam[x') } 'Backup 1' 'Backup')) 'a bad include matches nothing'
    Assert (Test-VAJobMatch @{ jobs = @('SQL [Prod]') } 'SQL [Prod]' 'Backup') 'a name with brackets matches itself'
    Assert (-not (Test-VAJobMatch @{ jobTypes = @('Back[up') } 'x' 'Backup')) 'a bad job type matches nothing'
}
It 'Get-VAStuckLimitHours: a rule for a name with brackets applies to that job' {
    $c = (New-MockConfig).watch.health.sessions
    $c.jobs = @([pscustomobject]@{ job = 'Backup [SQL]'; hours = 30 }, [pscustomobject]@{ job = 'Veeam[x'; hours = 99 })
    Assert-Eq (Get-VAStuckLimitHours $c 'Backup [SQL]' $null) 30
    Assert-Eq (Get-VAStuckLimitHours $c 'Other' $null) 12
    # and the stuck check agrees: the rule's hours apply as given (a 0.05 h rule fires below minHours)
    $c.jobs = @([pscustomobject]@{ job = 'Job [SQL]'; hours = 0.05 })
    $s = New-RunSession 'quick' 0.1; $s.name = 'Job [SQL]'
    Assert-Eq (Update-VAStuckSessions $c @($s) (New-VAHealthState) $t0).Events.Count 1
}
It 'stuck sessions: REST progress is top-level, so a stall is seen' {
    $c = (New-MockConfig).watch.health.sessions
    $rest = { param($pct, $now) [pscustomobject]@{ id = 'rest1'; jobId = 'job-rest1'; name = 'REST job'; sessionType = 'BackupJob'; state = 'Working'
            endTime = $null; creationTime = $t0.AddHours(-0.5).ToString('o'); progressPercent = $pct } }
    Assert-Eq (Get-VASessionProgressSignature (& $rest 55)) '55||'
    $h = New-VAHealthState
    Assert-Eq (Update-VAStuckSessions $c @(& $rest 55) $h $t0).Events.Count 0
    $r = Update-VAStuckSessions $c @(& $rest 55) $h $t0.AddMinutes(250)
    Assert-Eq $r.Events.Count 1
    Assert-Eq $r.Events[0].details.reason 'stalled'
    Assert ("$($r.Events | ConvertTo-Json -Depth 6 -Compress)" -match '55') 'the event shows the percent'
}
It 'stuck sessions: a REST placeholder end time (0001-01-01) still means running' {
    $c = (New-MockConfig).watch.health.sessions
    $s = New-RunSession 'placeholder' 13
    $s.endTime = [datetime]'0001-01-01'
    Assert-Eq (Update-VAStuckSessions $c @($s) (New-VAHealthState) $t0).Events.Count 1
    $done = New-RunSession 'done' 13
    $done.endTime = $t0.UtcDateTime.AddHours(-1)
    Assert-Eq (Update-VAStuckSessions $c @($done) (New-VAHealthState) $t0).Events.Count 0
}
It 'invalid wildcard patterns and refused Discord names in the config are warnings, not errors' {
    $p = Join-Path $tmp 'bad-patterns.json'
    @'
{"discord":{"webhookUrl":"https://discord.com/api/webhooks/1/a-b","username":"My Discord bot"},
 "targets":[{"type":"discord","name":"oncall","webhookUrl":"https://discord.com/api/webhooks/2/c-d","username":"Veeam Discord Bot"},
            {"type":"discord","name":"fine","webhookUrl":"https://discord.com/api/webhooks/3/e-f","username":"Veeam Alerts"}],
 "routing":{"rules":[{"name":"r","match":{"jobs":["Veeam[x"]},"failure":"immediate"}]},
 "watch":{"repositories":{"exclude":["Veeam[x","Repo [old]"]},"health":{"services":{"exclude":["Svc[1"]}}}}
'@ | Set-Content $p
    $c = Get-VAConfig -Path $p
    Assert-Eq (@($c.watch.repositories.exclude) -join ',') 'Veeam[x,Repo [old]'
    $w = @(Get-VAConfigWarnings)
    foreach ($want in "watch.repositories.exclude: pattern 'Veeam[x' is not a valid wildcard and matches nothing (excludes nothing)",
        "watch.health.services.exclude: pattern 'Svc[1'", "routing.rules[1].match.jobs: pattern 'Veeam[x'",
        "Target 'oncall': username 'Veeam Discord Bot' is refused by Discord", "discord.username: username 'My Discord bot' is refused") {
        Assert (@($w | Where-Object { $_.StartsWith($want) }).Count -eq 1) "missing warning '$want' in: $($w -join '; ')"
    }
    Assert (-not @($w | Where-Object { $_.Contains("Repo [old]") -or $_.Contains("'fine'") }).Count) 'valid patterns and names are not flagged'
}

Write-Host 'Delivery outages, stuck resolution, culture and entry scripts'
Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force
Set-VAStatePath (Join-Path $tmp 'outage-state.json')

function New-OutageConfig([string[]]$Names) {
    $c = New-MockConfig; $c.discord.webhookUrl = ''
    $c.targets = @($Names | ForEach-Object { [pscustomobject]@{ type = $_; name = $_ } })
    $c
}
$script:attempts = @{}
$script:flakyMode = 'outage'
Register-VATargetType -Type flaky -Send {
    param($Target, $Event, $Context)
    $script:attempts['flaky'] = 1 + $script:attempts['flaky']
    if ($script:flakyMode -eq 'ok') { return }
    $ex = [System.Exception]::new($script:flakyMode)
    if ($script:flakyMode -eq 'outage') { $ex.Data['Outage'] = $true }
    throw $ex
}
Register-VATargetType -Type steady -Send { param($Target, $Event, $Context) $script:attempts['steady'] = 1 + $script:attempts['steady'] }
$anEvent = New-VAEvent -Kind test -Severity critical -Title 'outage test'

It 'Send-VAEvent -Outages: skips a target after two outages; the healthy one still gets everything' {
    $c = New-OutageConfig 'flaky', 'steady'; $o = @{}; $script:attempts = @{}; $script:flakyMode = 'outage'
    1..4 | ForEach-Object { Assert-Eq (Send-VAEvent -Config $c -Event $anEvent -Outages $o) 1 }
    Assert-Eq $script:attempts['flaky'] 2
    Assert-Eq $script:attempts['steady'] 4
    $only = New-OutageConfig 'flaky'
    $why = try { Send-VAEvent -Config $only -Event $anEvent -Outages $o; '' } catch { $_.Exception.Message }
    Assert-Eq $why 'All targets failed: flaky: skipped, unreachable or misconfigured earlier in this run'
    Assert-Eq $script:attempts['flaky'] 2
}
It 'Send-VAEvent -Outages: a rejection does not count, and a success resets the count' {
    $c = New-OutageConfig 'flaky', 'steady'; $o = @{}; $script:attempts = @{}
    foreach ($mode in 'rejected 400', 'rejected 400', 'rejected 400', 'outage', 'ok', 'outage', 'rejected 400', 'outage', 'ok') {
        $script:flakyMode = $mode
        $null = Send-VAEvent -Config $c -Event $anEvent -Outages $o
    }
    Assert-Eq $script:attempts['flaky'] 9
    Assert-Eq $o['flaky'] 0
}
It 'Send-VAEvent without -Outages tries every target every time' {
    $c = New-OutageConfig 'flaky', 'steady'; $script:attempts = @{}; $script:flakyMode = 'outage'
    1..4 | ForEach-Object { $null = Send-VAEvent -Config $c -Event $anEvent }
    Assert-Eq $script:attempts['flaky'] 4
}

# Stand-ins inside the module, so no request leaves the machine and no retry waits.
$setFakeWeb = {
    param([int]$Code)
    & (Get-Module VeeamAware) {
        param($Code)
        $script:fakeCode = $Code
        function script:Invoke-WebRequest {
            if (-not $script:fakeCode) { throw 'connection refused' }
            [pscustomobject]@{ StatusCode = $script:fakeCode; Content = '{}'; Headers = @{} }
        }
        function script:Start-Sleep { }
    } $Code
}
$clearFakeWeb = { & (Get-Module VeeamAware) { Remove-Item function:Invoke-WebRequest, function:Start-Sleep -ErrorAction SilentlyContinue } }
function Get-SendError([scriptblock]$Send) { try { & $Send; $null } catch { $_.Exception } }

It 'outage marks: set for no response, 429 and 5xx, not for other 4xx' {
    try {
        foreach ($case in @(@(0, $true), @(429, $true), @(500, $true), @(503, $true), @(400, $false), @(404, $false))) {
            & $setFakeWeb $case[0]
            $ex = Get-SendError { Invoke-VAHttpJson -Method POST -Uri 'https://example.invalid/x' -Body '{}' -Attempts 1 }
            Assert ($null -ne $ex) "no error for $($case[0])"
            Assert-Eq ([bool]$ex.Data['Outage']) $case[1]
        }
        foreach ($case in @(@(0, $true), @(429, $true), @(502, $true), @(400, $false))) {
            & $setFakeWeb $case[0]
            $ex = Get-SendError { Send-VADiscordRaw -Uri 'https://example.invalid/x' -Json '{}' }
            Assert ($null -ne $ex) "no Discord error for $($case[0])"
            Assert-Eq ([bool]$ex.Data['Outage']) $case[1]
        }
    }
    finally { & $clearFakeWeb }
}
It 'outage marks survive a target type and reach Send-VAEvent (Discord and webhook)' {
    $c = New-MockConfig
    $c.targets = @([pscustomobject]@{ type = 'webhook'; name = 'hook'; url = 'https://example.invalid/h' })
    $evt = New-VASessionEvent -Config $c -Summary (Get-VASessionSummary -Session (New-MockSession -Result 'Failed') -TaskSessions @() -Log @())
    $o = @{}
    try {
        & $setFakeWeb 0
        $null = Get-SendError { Send-VAEvent -Config $c -Event $evt -Outages $o }
    }
    finally { & $clearFakeWeb }
    Assert-Eq $o['discord'] 1
    Assert-Eq $o['hook'] 1
}

It 'a malware event with an empty machine name is still built' {
    $m = [pscustomobject]@{ id = 'm-empty'; type = 'YaraScan'; machine = [pscustomobject]@{ displayName = '' }; detectionTimeUtc = '2026-11-06T10:00:00Z' }
    $e = New-VAMalwareAlertEvent $m
    Assert-Eq $e.details.machine 'Unknown machine'
    Assert-Eq $e.report.title 'Unknown machine'
    Assert ($e.fingerprint -like '*/malware/unknown machine') $e.fingerprint
    Assert-Eq $m.machine.displayName ''
}

It 'a success after a stuck alert resolves it; a failure does not' {
    $c = New-MockConfig
    $make = {
        param($Result, [switch]$WasStuck)
        $s = Get-VASessionSummary -Session (New-MockSession -Result $Result) -TaskSessions @() -Log @()
        $s | Add-Member -NotePropertyName HistoryKnown -NotePropertyValue $true -Force
        $s | Add-Member -NotePropertyName Recent -NotePropertyValue @('Success', $Result) -Force
        (New-VASessionEvent -Config $c -Summary $s -WasStuck:$WasStuck).resolved
    }
    Assert-Eq (& $make 'Success') $false
    Assert-Eq (& $make 'Success' -WasStuck) $true
    Assert-Eq (& $make 'Failed' -WasStuck) $false
    Assert-Eq (& $make 'Warning' -WasStuck) $false
}
It 'stuckSent outlives the session, holds 200 ids, and is read back from state' {
    $c = (New-MockConfig).watch.health.sessions
    $h = New-VAHealthState
    $s = New-RunSession 'gone' 13
    $null = Update-VAStuckSessions $c @($s) $h $t0
    $s.state = 'Stopped'
    $null = Update-VAStuckSessions $c @($s) $h $t0.AddMinutes(5)
    Assert-Eq $h.stuckAlerted.Count 0
    Assert-Eq (@($h.stuckSent) -join ',') 'gone'
    Assert (Test-VAStuckAlerted -State @{ health = $h } -SessionId 'gone')
    Assert (-not (Test-VAStuckAlerted -State @{ health = $h } -SessionId 'other'))
    Assert (Test-VAStuckAlerted -State @{ health = @{ stuckAlerted = @('old') } } -SessionId 'old') 'an alert from an earlier version counts'
    $h.stuckSent = @(1..200 | ForEach-Object { "s$_" })
    $null = Update-VAStuckSessions $c @(New-RunSession 'newest' 13) $h $t0
    Assert-Eq $h.stuckSent.Count 200
    Assert-Eq $h.stuckSent[-1] 'newest'
    Assert-Eq @((ConvertTo-VAHealthState @{ stuckSent = 'one' }).stuckSent).Count 1
}

It 'timestamps stay readable under da-DK and th-TH' {
    $was = [cultureinfo]::CurrentCulture
    try {
        foreach ($name in 'da-DK', 'th-TH') {
            [cultureinfo]::CurrentCulture = [cultureinfo]::new($name)
            Assert-Eq (Get-VAIso ([datetimeoffset]::new(2026, 11, 6, 10, 5, 9, [timespan]::Zero))) '2026-11-06T10:05:09Z'
            $e = New-VAEvent -Kind test -Severity info -Title 't' -OccurredAt '2026-11-06T10:05:09Z'
            Assert-Eq $e.occurredAt '2026-11-06T10:05:09Z'
            Assert-Eq (New-VAEmbed -Title 't' -Timestamp '2026-11-06T10:05:09Z').timestamp '2026-11-06T10:05:09Z'
        }
    }
    finally { [cultureinfo]::CurrentCulture = $was }
}

# ---- The real entry scripts, in a copy of the install with a fake VBR and a fake target ----------------------
$e2e = Join-Path $tmp 'e2e'
New-Item -ItemType Directory (Join-Path $e2e 'plugins\targets'), (Join-Path $e2e 'config') -Force | Out-Null
Copy-Item (Join-Path $root '*.ps1') $e2e
foreach ($d in 'src', 'assets') { Copy-Item (Join-Path $root $d) $e2e -Recurse }
@'
# Test stand-in: a VBR made of mock.json, and a target that writes to sent.txt.
function script:Get-Mock($Name) { $p = (Get-Content -Raw (Join-Path $script:VARoot 'mock.json') | ConvertFrom-Json).PSObject.Properties[$Name]; if ($p) { @($p.Value) } }
function Connect-VASource { param($Config, $Credential) $script:VASource = 'mock' }
function Disconnect-VASource { }
function Get-VASessions { param([datetimeoffset]$EndedAfter, [datetimeoffset]$DetailAfter) Get-Mock sessions }
function Get-VASession { param($Id) Get-Mock sessions | Where-Object { $_.id -eq $Id } }
function Get-VATaskSessions { param($SessionId) }
function Get-VASessionLog { param($SessionId) }
function Get-VAJobHistory { param($JobId, $Count) Get-Mock history }
function Get-VAJobRepositoryId { param($JobId) '' }
function Get-VARepositoryStates { Get-Mock repos }
function Get-VAMalwareEvents { Get-Mock malware }
function Get-VAAuthorizationEvents { Get-Mock auth }
function Get-VAAnalyzerLastRun { }
function Get-VAAnalyzerBestPractices { }
function Get-VAServiceSnapshot { param($Settings) }
function Get-VAUpgradeSignals { param($Settings) [pscustomobject]@{ Installers = @(); MsiInProgress = $false; MsiService = $false; Version = '13.0.1' } }
Register-VATargetType -Type fake -Send {
    param($Target, $Event, $Context)
    if (Get-Mock down) {
        [IO.File]::AppendAllText((Join-Path $Context.Root 'sent.txt'), "tried|$($Event.title)`n")
        $ex = [System.Exception]::new('no response'); $ex.Data['Outage'] = $true; throw $ex
    }
    foreach ($bad in @(Get-Mock reject)) { if ($Event.title -like $bad) { throw 'returned 400: bad message' } }
    [IO.File]::AppendAllText((Join-Path $Context.Root 'sent.txt'), "$($Event.kind)|$($Event.resolved)|$($Event.title)`n")
}
'@ | Set-Content (Join-Path $e2e 'plugins\targets\zz-test.ps1')

function New-RunMock([string]$Name, [string]$Result = 'Success', [int]$MinutesAgo = 5) { New-MockSession -Name $Name -Result $Result -MinutesAgo $MinutesAgo }
function Set-Sandbox($Mock, $State = @{}, $Target = @{}, $Watch = @{ health = @{ enabled = $false } }) {
    Remove-Item (Join-Path $e2e 'state'), (Join-Path $e2e 'logs'), (Join-Path $e2e 'sent.txt') -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory (Join-Path $e2e 'state') | Out-Null
    $now = [datetimeoffset]::UtcNow
    $s = @{ lastWatchUtc = $now.AddMinutes(-30).ToString('o'); sessionsSeenUtc = $now.AddMinutes(-30).ToString('o'); digests = @{ daily = $now.ToString('o') } }
    foreach ($k in $State.Keys) { $s[$k] = $State[$k] }
    $t = @{ type = 'fake'; name = 'main' }; foreach ($k in $Target.Keys) { $t[$k] = $Target[$k] }
    @{ discord = @{ webhookUrl = '' }; targets = @($t); update = @{ notify = $false }; watch = $Watch
        digests = @(@{ name = 'daily'; schedule = @{ every = 'day'; at = '00:00' }; sections = @('jobs'); targets = @('main') }) } |
        ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'config\config.json')
    $Mock | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'mock.json')
    $s | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'state\state.json')
}
function Invoke-Sandbox([string]$Script, [string[]]$Arguments = @()) {
    $script:output = (& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File (Join-Path $e2e $Script) @Arguments 2>&1) -join "`n"
    $LASTEXITCODE
}
function Get-Sent { @(Get-Content (Join-Path $e2e 'sent.txt') -ErrorAction SilentlyContinue) }
function Get-SandboxState { Get-Content -Raw (Join-Path $e2e 'state\state.json') | ConvertFrom-Json -AsHashtable }
$twoDaysAgo = [datetimeoffset]::UtcNow.AddDays(-2).ToString('o')

It 'digest script: a digest without a repositories section is sent and its marker moves' {
    Set-Sandbox @{ sessions = @(New-RunMock 'Nightly') } @{ digests = @{ daily = $twoDaysAgo } }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareDigest.ps1' '-Scheduled'
    Assert ($code -eq 0) "exit $code`: $output"
    Assert (@(Get-Sent | Where-Object { $_ -like 'digest|*' }).Count -eq 1) "not sent: $output"
    Assert (([datetimeoffset](Get-SandboxState).digests.daily) -gt [datetimeoffset]::UtcNow.AddHours(-1)) 'marker did not move'
}
It 'digest names a target that keeps failing, until it works again' {
    Set-Sandbox @{ sessions = @(New-RunMock 'Job'); reject = @('Job*') }
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    $s = Get-SandboxState
    Assert ($s.targetErrors.main.error -match '400') "not recorded: $output"
    $cfg = New-MockConfig; $cfg.targets = @([pscustomobject]@{ type = 'webhook'; name = 'main'; url = 'https://x.example' })
    $note = Get-VATargetNote -Config $cfg -State $s -Now ([datetimeoffset]::UtcNow.AddHours(3))
    Assert ($note -match "'main' has delivery problems for 3h.*400") "$note"
    Assert-Eq (Get-VATargetNote -Config (New-MockConfig) -State $s) ''   # a target that is gone
    $s.digests.daily = $twoDaysAgo; $s | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'state\state.json')
    $null = Invoke-Sandbox 'Invoke-VeeamAwareDigest.ps1' '-Name', 'daily', '-WhatIf'
    Assert ((Get-SandboxState).targetErrors.Contains('main')) 'a preview changed the state'
    Assert-Eq (Invoke-Sandbox 'Invoke-VeeamAwareDigest.ps1' '-Scheduled') 0
    Assert (-not (Get-SandboxState).targetErrors.Contains('main')) 'still listed after a delivery'
}
It 'watcher: a first session that always fails with 400 does not hold back the later ones' {
    Set-Sandbox @{ sessions = @((New-RunMock 'Poison' 'Success' 20), (New-RunMock 'Second' 'Success' 15), (New-RunMock 'Third' 'Failed' 10)); reject = @('Poison*') }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert ($code -eq 1) "exit $code`: $output"
    Assert-Eq ((Get-Sent | ForEach-Object { ($_ -split '\|')[2] }) -join ',') 'Second: Success,Third: Failed'
    Assert-Eq @((Get-SandboxState).notifiedSessions).Count 2
}
It 'watcher: stops trying sessions once every target has been unreachable twice' {
    Set-Sandbox @{ sessions = @((New-RunMock 'One' 'Success' 20), (New-RunMock 'Two' 'Success' 15), (New-RunMock 'Three' 'Success' 10), (New-RunMock 'Four' 'Success' 5)); down = $true }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert ($code -eq 1) "exit $code`: $output"
    Assert-Eq (Get-Sent).Count 2
    Assert (@([regex]::Matches($output, 'Session \S+ not sent')).Count -eq 2) $output
    Assert-Eq @((Get-SandboxState).notifiedSessions).Count 0
}
It 'watcher: a failing four-eyes request does not stop the later ones or the digests' {
    $auth = @([pscustomobject]@{ id = 'a1'; name = 'Delete backup'; state = 'Pending' }, [pscustomobject]@{ id = 'a2'; name = 'Remove repository'; state = 'Pending' })
    Set-Sandbox @{ auth = $auth; reject = @('*Delete backup') } @{ digests = @{ daily = $twoDaysAgo } }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert ($code -eq 1) "exit $code`: $output"
    Assert (@(Get-Sent | Where-Object { $_ -like '*Remove repository' }).Count -eq 1) "second request not sent: $output"
    Assert (@(Get-Sent | Where-Object { $_ -like 'digest|*' }).Count -eq 1) "digest not sent: $output"
    Assert-Eq (@((Get-SandboxState).seenAuthEvents) -join ',') 'a2'
}
It 'watcher: unreadable repository space is not a recovery' {
    $repo = New-MockRepo 'Main' 0 0
    Set-Sandbox @{ repos = @($repo) } @{ repositoryLevels = @{ "$($repo.id)" = 'critical' } }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert ($code -eq 0) "exit $code`: $output"
    Assert-Eq (Get-Sent).Count 0
    Assert-Eq (Get-SandboxState).repositoryLevels["$($repo.id)"] 'critical'
}
It 'watcher: an unreadable last-read time is warned about, not fatal' {
    Set-Sandbox @{ sessions = @(New-RunMock 'Nightly') } @{ sessionsSeenUtc = 'not a date' }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert ($code -eq 0) "exit $code`: $output"
    Assert-Eq (Get-Sent).Count 1
}

# A green run before this one, so that only the stuck alert can make a success "resolve" something.
$greenBefore = @([pscustomobject]@{ id = 'earlier'; result = 'Success'; endTime = [datetimeoffset]::UtcNow.AddDays(-1).ToString('o') })
$stuckWatch = @{ health = @{ services = @{ enabled = $false } } }
$running = New-MockSession -Name 'Long job'
$running.state = 'Working'; $running.endTime = $null; $running.creationTime = [datetimeoffset]::UtcNow.AddHours(-13).ToString('o')
It 'watcher: a stuck alert that cannot be sent is not recorded as sent' {
    Set-Sandbox @{ sessions = @($running); reject = @('*appears stuck') } -Watch $stuckWatch
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    $h = (Get-SandboxState).health
    Assert ($output -like '*Health alert not delivered*') $output
    Assert-Eq @($h.stuckSent).Count 0
    Assert-Eq @($h.stuckAlerted).Count 0
}
It 'watcher: the success of a session reported stuck resolves it, even to a critical-only target' {
    Set-Sandbox @{ sessions = @($running) } -Target @{ minSeverity = 'critical'; kinds = @('session', 'health') } -Watch $stuckWatch
    $stuck = @{ sessions = @{ $running.id = @{ p = '100||'; at = [datetimeoffset]::UtcNow.ToString('o') } } }
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert-Eq (@((Get-SandboxState).health.stuckSent) -join ',') $running.id
    $done = New-RunMock 'Long job'; $done.id = $running.id
    @{ sessions = @($done); history = $greenBefore } | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'mock.json')
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert (@(Get-Sent | Where-Object { $_ -eq 'session|True|Long job: Success' }).Count -eq 1) "got: $(Get-Sent); $output"
}
It 'post-job worker: the success of a session reported stuck resolves it' {
    $done = New-RunMock 'Long job'
    Set-Sandbox @{ sessions = @($done); history = $greenBefore } @{ health = @{ stuckSent = @($done.id) } } -Target @{ minSeverity = 'critical' }
    $code = Invoke-Sandbox 'Invoke-VeeamAwareSession.ps1' '-SessionId', $done.id
    Assert ($code -eq 0) "exit $code`: $output"
    Assert-Eq (Get-Sent) 'session|True|Long job: Success'
}

It 'hook: starts the worker although the parent process lookup fails' {
    $hook = Join-Path $e2e 'VeeamAware.ps1'
    $cmd = "function Get-CimInstance { throw 'WMI is broken' }; function Start-Process { Write-Host 'WORKER'; @{ Id = 1 } }; & '$hook' -JobId 11111111-2222-3333-4444-555555555555"
    $out = (& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -Command $cmd 2>&1) -join "`n"
    Assert ($out -like '*WORKER*') "worker not started: $out $(Get-Content (Join-Path $e2e 'logs\hook-*.log') -ErrorAction SilentlyContinue)"
}

It 'register -Overwrite: your script is on disk before the job is changed' {
    # Run without the administrator and Veeam module requirements, against a fake job that cannot be changed.
    $text = (Get-Content -Raw (Join-Path $root 'Register-VeeamAwareJob.ps1')) -replace '(?m)^#Requires.*$' -replace '(?m)^Import-Module Veeam.*$'
    $script2 = Join-Path $e2e 'register-under-test.ps1'
    Set-Content $script2 $text
    $fakes = @'
function Connect-VBRServer { }
function Get-VBRJob { [pscustomobject]@{ Id = [guid]'11111111-2222-3333-4444-555555555555'; Name = 'Prod'; JobType = 'Backup' } }
function Get-VBRJobOptions { [pscustomobject]@{ JobScriptCommand = [pscustomobject]@{ PostScriptEnabled = $true; PostScriptCommandLine = 'C:\mine.cmd' } } }
function Set-VBRJobOptions { $f = Join-Path $PWD 'state\replaced-post-job-scripts.json'; Write-Host "ONDISK=$((Test-Path $f) -and (Get-Content -Raw $f) -like '*mine.cmd*')"; throw 'interrupted' }
'@
    Remove-Item (Join-Path $e2e 'state') -Recurse -Force -ErrorAction SilentlyContinue
    $run = { param($switches) (& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -Command "Set-Location '$e2e'; $fakes; try { & '$script2' -Overwrite $switches } catch { }" 2>&1) -join "`n" }
    $null = & $run ''
    Assert (-not (Test-Path (Join-Path $e2e 'state'))) 'a review run wrote something'
    $out = & $run '-Apply'
    Assert ($out -like '*ONDISK=True*') $out
}

It 'stored times in another calendar read as not set, and the health checks carry on' {
    $hs = (New-MockConfig).watch.health
    $down = @([pscustomobject]@{ Name = 'VeeamBackupSvc'; DisplayName = 'Veeam Backup Service'; Status = 'Stopped'; StartType = 'Automatic' })
    $timing = Get-VAHealthTiming $hs 'services'
    foreach ($bad in '2569-11-06T10:00:00Z', '1448-05-26T10:00:00Z') {
        $h = ConvertTo-VAHealthState @{ serviceDownSince = @{ VeeamBackupSvc = $bad } }
        $null = Update-VAServiceHealth -Settings $hs.services -Services $down -Health $h -Now $t0 -Timing $timing
        $r = Update-VAServiceHealth -Settings $hs.services -Services $down -Health $h -Now $t0.AddMinutes($timing.FirstAlertAfter + 1) -Timing $timing
        Assert-Eq $r.Events.Count 1

        $h = ConvertTo-VAHealthState @{ servicesAlerted = @('VeeamBackupSvc'); servicesAlertedAt = $bad; servicesUpSince = $bad; servicesOutageSince = $bad }
        $up = @([pscustomobject]@{ Name = 'VeeamBackupSvc'; DisplayName = 'Veeam Backup Service'; Status = 'Running'; StartType = 'Automatic' })
        $null = Update-VAServiceHealth -Settings $hs.services -Services $up -Health $h -Now $t0 -Timing $timing
        Assert-Eq $h.servicesUpSince (Get-VAIso $t0)
        $null = Update-VAServiceHealth -Settings $hs.services -Services $up -Health $h -Now $t0.AddMinutes($timing.BackUpFor + 1) -Timing $timing
        Assert-Eq @($h.servicesAlerted).Count 0

        $h = ConvertTo-VAHealthState @{ servicesAlerted = @('VeeamBackupSvc'); servicesAlertedAt = $bad; serviceDownSince = @{ VeeamBackupSvc = $bad } }
        $null = Update-VAServiceHealth -Settings $hs.services -Services $down -Health $h -Now $t0 -Timing $timing
        Assert-Eq $h.servicesAlertedAt (Get-VAIso $t0)
        $r = Update-VAServiceHealth -Settings $hs.services -Services $down -Health $h -Now $t0.AddMinutes($timing.RepeatEvery + 1) -Timing $timing
        Assert-Eq $r.Events.Count 1

        $s = New-RunSession 'stall' 0.5 -Pct 55
        $h = ConvertTo-VAHealthState @{ sessionProgress = @{ stall = @{ p = (Get-VASessionProgressSignature $s); at = $bad; ra = $bad } } }
        Assert-Eq (Update-VAStuckSessions $hs.sessions @($s) $h $t0).Events.Count 0
        Assert-Eq $h.sessionProgress['stall']['at'] (Get-VAIso $t0)

        $h = ConvertTo-VAHealthState @{ upgradeSince = $bad }
        $sig = [pscustomobject]@{ Installers = @('Setup.exe (1)'); MsiInProgress = $false; MsiService = $false; Version = '13.0.1' }
        Assert (Update-VAQuietState -Settings $hs -Signals $sig -Health $h -Now $t0 -ServicesDown $false).Upgrading
        Assert-Eq $h.upgradeSince (Get-VAIso $t0)
    }
}
It 'watcher: a healthy digest-only target does not keep the session loop going' {
    Set-Sandbox @{ sessions = @((New-RunMock 'One' 'Success' 20), (New-RunMock 'Two' 'Success' 15), (New-RunMock 'Three' 'Success' 10), (New-RunMock 'Four' 'Success' 5)); down = $true }
    $p = Join-Path $e2e 'config\config.json'
    $c = Get-Content -Raw $p | ConvertFrom-Json
    $c.targets = @($c.targets) + [pscustomobject]@{ type = 'fake'; name = 'digests'; kinds = @('digest') }
    $c | ConvertTo-Json -Depth 9 | Set-Content $p
    $code = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert ($code -eq 1) "exit $code`: $output"
    Assert-Eq (Get-Sent).Count 2
    Assert (@([regex]::Matches($output, 'Session \S+ not sent')).Count -eq 2) $output
    Assert-Eq @((Get-SandboxState).notifiedSessions).Count 0
}

# ---- Starting stopped services ------------------------------------------------------------------------------
function New-StartCase([string]$Mode = 'any', [double]$DownMinutes = 10, $Tries = @(), [string]$Status = 'Stopped', [string]$StartType = 'Automatic', [string[]]$Names = @('VeeamMountSvc')) {
    $set = (Get-VADefaultConfig).watch.health.services; $set.autoStart.mode = $Mode
    $h = New-VAHealthState
    $svcs = @(foreach ($n in $Names) {
            $h.serviceDownSince[$n] = Get-VAIso $t0.AddMinutes(-$DownMinutes)
            if (@($Tries).Count) { $h.serviceStarts[$n] = [ordered]@{ tries = @($Tries | ForEach-Object { Get-VAIso $t0.AddMinutes(-$_) }); error = $null; since = $null; why = $null; pending = $false } }
            $s = New-Svc $n $Status; $s.StartType = $StartType; $s
        })
    @{ Settings = $set; Health = $h; Services = $svcs }
}
function Invoke-StartCase($Case, [hashtable]$With = @{}) {
    $a = @{ Settings = $Case.Settings; Services = $Case.Services; Health = $Case.Health; Now = $t0; Start = { } }
    foreach ($k in $With.Keys) { $a[$k] = $With[$k] }
    Invoke-VAServiceStarts @a
}
function Get-StartTried($Case, [hashtable]$With = @{}) { (Invoke-StartCase $Case $With).Tried -join ',' }
It 'service start: off by default, and a mode it does not know counts as off' {
    Assert-Eq (Get-VADefaultConfig).watch.health.services.autoStart.mode 'off'
    Assert-Eq (Get-StartTried (New-StartCase 'off')) ''
    $p = Join-Path $tmp 'autostart.json'
    foreach ($bad in '{ "mode": "yes" }', '"any"', 'true') {
        "{ `"discord`": { `"webhookUrl`": `"https://discord.com/api/webhooks/1/abc`" }, `"watch`": { `"health`": { `"services`": { `"autoStart`": $bad } } } }" | Set-Content $p
        Assert-Eq (Get-VAConfig -Path $p).watch.health.services.autoStart.mode 'off'
        Assert (@(Get-VAConfigWarnings) -match 'autoStart').Count "no warning for $bad"
    }
}
It 'service start: only stopped automatic services, after afterMinutes' {
    Assert-Eq (Get-StartTried (New-StartCase)) 'VeeamMountSvc'
    Assert-Eq (Get-StartTried (New-StartCase -DownMinutes 4.9)) 'VeeamMountSvc'   # a run that came a few seconds early
    Assert-Eq (Get-StartTried (New-StartCase -DownMinutes 4)) ''
    foreach ($s in 'StartPending', 'Paused', 'Missing', 'Running') { Assert-Eq (Get-StartTried (New-StartCase -Status $s)) '' }
    foreach ($s in 'Manual', 'Disabled') { Assert-Eq (Get-StartTried (New-StartCase -StartType $s)) '' }
    $c = New-StartCase; $c.Health.serviceDownSince.Clear()
    Assert-Eq (Get-StartTried $c) ''
}
It 'service start: maxAttempts per outage and maxPerDay in 24 hours, and the alert says when they stop it' {
    Assert-Eq (Get-StartTried (New-StartCase -DownMinutes 20 -Tries 10)) 'VeeamMountSvc'
    Assert-Eq (Get-StartTried (New-StartCase -DownMinutes 20 -Tries 15, 10)) ''
    Assert-Eq (Get-StartTried (New-StartCase -Tries 1700, 1600, 1500)) 'VeeamMountSvc'
    $r = Invoke-StartCase (New-StartCase -Tries 300, 200, 100)
    Assert-Eq $r.Tried.Count 0; Assert ($r.Notes['VeeamMountSvc'] -match '3 times in 24 hours')
}
It 'service start: "crashed" goes by the exit code Windows keeps' {
    $code = { param($c) @{ ExitCode = { $c }.GetNewClosure() } }
    foreach ($failed in 1067, 1053, 50) { Assert-Eq (Get-StartTried (New-StartCase 'crashed') (& $code $failed)) 'VeeamMountSvc' }
    Assert-Eq (Get-StartTried (New-StartCase 'crashed') @{ ExitCode = { 1077 }; FailedStart = { $true } }) 'VeeamMountSvc'   # failed at boot
    foreach ($case in @(0, 'without an error'), @(1077, 'since the last boot'), @($null, 'no exit code')) {
        $r = Invoke-StartCase (New-StartCase 'crashed') (& $code $case[0])
        Assert-Eq $r.Tried.Count 0; Assert ($r.Notes['VeeamMountSvc'] -match $case[1]) "$($r.Notes['VeeamMountSvc'])"
    }
    Assert-Eq (Get-StartTried (New-StartCase 'crashed') @{ ExitCode = { throw 'no access' } }) ''
    Assert-Eq (Get-StartTried (New-StartCase 'any') (& $code 0)) 'VeeamMountSvc'
}
It 'service start: the real exit code and dependency lookups work on this machine' {
    $s = Get-CimInstance Win32_Service | Where-Object State -eq 'Stopped' | Select-Object -First 1
    Assert-Eq (Get-VAServiceExitCode ([pscustomobject]@{ Name = $s.Name })) $s.ExitCode
    Assert ($null -eq (Get-VAServiceExitCode ([pscustomobject]@{ Name = "No'Such\Svc" })))
    $null = Get-VAStoppedDependency ([pscustomobject]@{ Name = 'Winmgmt' })
    Assert (-not (Get-VAServiceFailedStart ([pscustomobject]@{ Name = 'NoSuchSvc'; DisplayName = 'No Such Service' })))
    Assert ((Get-VAUptime).TotalSeconds -gt 0)
}
It 'service start: a failed start at boot is recognised for the right service' {
    $svc = [pscustomobject]@{ Name = 'VeeamMountSvc'; DisplayName = 'Veeam Mount Service' }
    $ev = { param([string[]]$v) [pscustomobject]@{ Properties = @($v | ForEach-Object { [pscustomobject]@{ Value = $_ } }) } }
    Assert (Get-VAServiceFailedStart $svc -Events @(& $ev 'Veeam Mount Service', '%%1053'))
    Assert (-not (Get-VAServiceFailedStart $svc -Events @(& $ev 'Veeam Backup Service', 'Veeam Mount Service', '%%1068'))) 'it was only what another one waited for'
    Assert (-not (Get-VAServiceFailedStart $svc -Events @()))
}
It 'service start: finds a stopped dependency, also an indirect one, but not an on-demand one' {
    $dep = { param($n, $st = 'Running', $type = 'Automatic') [pscustomobject]@{ Name = $n; DisplayName = "D $n"; Status = $st; StartType = $type } }
    $tree = @{ A = @((& $dep 'B'), (& $dep 'M' 'Stopped' 'Manual')); B = @(& $dep 'C' 'Stopped'); M = @(); C = @(); N = $null; L = @(& $dep 'L') }
    $look = { param($n) if (-not $tree.ContainsKey($n)) { throw "no service $n" }; [pscustomobject]@{ ServicesDependedOn = $tree[$n] } }
    Assert-Eq (Get-VAStoppedDependency ([pscustomobject]@{ Name = 'A' }) -Lookup $look) 'D C'
    foreach ($n in 'N', 'M', 'L') { Assert-Eq (Get-VAStoppedDependency ([pscustomobject]@{ Name = $n }) -Lookup $look) '' }
    $r = Invoke-StartCase (New-StartCase) @{ StoppedDependency = { throw 'was uninstalled' } }
    Assert-Eq $r.Tried.Count 0; Assert ($r.Notes['VeeamMountSvc'] -match 'could not check')
}
It 'service start: one that needs another stopped service is left alone' {
    foreach ($mode in 'any', 'crashed') {
        $r = Invoke-StartCase (New-StartCase $mode) @{ ExitCode = { 1067 }; StoppedDependency = { 'Veeam Data Service' } }
        Assert-Eq $r.Tried.Count 0; Assert ($r.Notes['VeeamMountSvc'] -match 'needs Veeam Data Service')
    }
}
It 'service start: the database goes first, and while it is down the others keep their tries' {
    $names = 'VeeamAgentSvc', 'VeeamBackupSvc', 'postgresql-x64-17'
    Assert-Eq (Get-StartTried (New-StartCase -Names $names)) 'postgresql-x64-17,VeeamBackupSvc,VeeamAgentSvc'
    $c = New-StartCase -Names $names
    $r = Invoke-StartCase $c @{ Start = { param($s) if ($s.Name -like 'postgres*') { throw 'logon failure' } } }
    Assert-Eq ($r.Tried -join ',') 'postgresql-x64-17'
    Assert ($r.Notes['VeeamBackupSvc'] -match 'waiting for')
    Assert (-not $c.Health.serviceStarts.Contains('VeeamBackupSvc')) 'a try was used up'
}
It 'service start: each try is saved before Windows is asked, and the run has a time limit' {
    $c = New-StartCase -Names 'VeeamASvc', 'VeeamBSvc'; $log = [System.Collections.Generic.List[string]]::new()
    $null = Invoke-StartCase $c @{ Save = { $log.Add("save$(@($c.Health.serviceStarts.Keys).Count)") }; Start = { param($s) $log.Add($s.Name) } }
    Assert-Eq ($log -join ',') 'save1,VeeamASvc,save2,VeeamBSvc'
    $r = Invoke-StartCase (New-StartCase -Names 'VeeamASvc', 'VeeamBSvc') @{ Start = { Start-Sleep -Milliseconds 60 }; BudgetSeconds = 0.05 }
    Assert-Eq ($r.Tried -join ',') 'VeeamASvc'; Assert ($r.Notes['VeeamBSvc'] -match 'took long')
    $script:asked = $false
    foreach ($tries in @(), @(300)) {
        $c = New-StartCase -Tries $tries
        $r = Invoke-StartCase $c @{ Save = { throw 'state locked' }; Start = { $script:asked = $true } }
        Assert (-not $script:asked) 'started without saving the try'
        Assert-Eq $r.Tried.Count 0; Assert ($r.Notes['VeeamMountSvc'] -match 'could not be saved')
        $left = @($c.Health.serviceStarts.Values | ForEach-Object { $_['tries']; if ($_['pending']) { 'pending' } })
        Assert-Eq $left.Count $tries.Count
    }
}
It 'service start: held during upgrades, installers, maintenance, Veeam tools and right after boot' {
    $auto = (Get-VADefaultConfig).watch.health.services.autoStart
    $sig = { param($i, $busy) [pscustomobject]@{ Installers = @($i | Where-Object { $_ }); MsiInProgress = [bool]$busy; MsiService = $false } }
    $ok = @{ Auto = $auto; Quiet = [pscustomobject]@{ Quiet = $false; Reason = $null }; Signals = (& $sig); Uptime = [timespan]::FromDays(1); Processes = @('svchost') }
    Assert-Eq (Get-VAServiceStartHold @ok) ''
    foreach ($case in @('Quiet', [pscustomobject]@{ Quiet = $true; Reason = 'maintenance mode' }, 'maintenance'), @('Signals', (& $sig 'VeeamSetup.exe (1)'), 'installer running'),
        @('Signals', (& $sig $null $true), 'Windows Installer'), @('Uptime', [timespan]::FromMinutes(9), '10 minutes'), @('Processes', @('Veeam.Backup.DBConfig'), 'DBConfig is running')) {
        $a = $ok.Clone(); $a[$case[0]] = $case[1]
        $hold = Get-VAServiceStartHold @a
        Assert ($hold -match $case[2]) "$($case[0]): '$hold'"
        $r = Invoke-StartCase (New-StartCase) @{ Hold = $hold }
        Assert-Eq $r.Tried.Count 0; Assert ($r.Notes['VeeamMountSvc'] -like 'paused:*')
    }
}
It 'service start: a slow start is reported once it runs, and a failed send can be retried' {
    $c = New-StartCase; $null = Invoke-StartCase $c
    $up = { param($min, [switch]$Quiet) @(Update-VAServiceStarts -Services $c.Services -Health $c.Health -Now $t0.AddMinutes($min) -Quiet:$Quiet) }
    $c.Services[0].Status = 'StartPending'
    Assert-Eq (& $up 0).Count 0
    $c.Services[0].Status = 'Running'
    Assert-Eq (& $up 5 -Quiet).Count 0   # maintenance began meanwhile: the card waits
    $before = $c.Health.serviceStarts
    $e = @(& $up 10)
    Assert-Eq $e.Count 1; Assert-Eq $e[0].status 'ServiceStarted'; Assert $e[0].resolved; Assert-Eq $e[0].report.status 'warning'
    Assert $before['VeeamMountSvc']['pending'] 'the snapshot was changed, so a failed send could not be retried'
    Assert-Eq (& $up 15).Count 0
}
It 'service start: a repair by somebody else is never claimed' {
    foreach ($accepted in $true, $false) {
        $c = New-StartCase; $null = Invoke-StartCase $c @{ Start = { if (-not $accepted) { throw 'Access is denied' } } }
        $null = Update-VAServiceStarts -Services $c.Services -Health $c.Health -Now $t0   # stopped again in the same pass
        Assert-Eq $c.Services[0].StartNote "tried once: $(if ($accepted) { 'it stopped again right after starting' } else { 'Access is denied' })"
        $c.Services[0].Status = 'Running'
        Assert-Eq @(Update-VAServiceStarts -Services $c.Services -Health $c.Health -Now $t0.AddMinutes(5)).Count 0
    }
}
It 'service start: several services make one card, and the normal alert says what was tried or why not' {
    $c = New-StartCase -Names 'VeeamASvc', 'VeeamBSvc', 'VeeamCSvc'; $null = Invoke-StartCase $c
    foreach ($s in $c.Services) { $s.Status = 'Running' }
    $e = @(Update-VAServiceStarts -Services $c.Services -Health $c.Health -Now $t0)
    Assert-Eq $e.Count 1; Assert-Eq @($e[0].details.services).Count 3
    $one = New-VAServiceStartedEvent -Started @([pscustomobject]@{ Service = $c.Services[0]; Since = Get-VAIso $t0.AddMinutes(-7); Why = $null; Tries = 1 }) -Now $t0
    foreach ($r in $e[0].report, $one.report) { Assert-DiscordLimits (ConvertTo-VADiscordEmbeds $r); $null = New-VATeamsPayload $r; Assert ((ConvertTo-VAPlainText $r) -match 'STARTED AGAIN') }
    $c = New-StartCase -Names 'VeeamASvc', 'VeeamBSvc'
    $null = Update-VAServiceStarts -Services $c.Services -Health $c.Health -Now $t0 -Notes @{ VeeamASvc = 'not tried: it was stopped without an error'; VeeamBSvc = 'paused: x' }
    foreach ($down in @($c.Services[0]), $c.Services) {
        $a = New-VAServiceAlertEvent -Down $down -New $down -Since @{ VeeamASvc = Get-VAIso $t0; VeeamBSvc = Get-VAIso $t0 } -Now $t0
        Assert ((ConvertTo-VAPlainText $a.report) -match 'stopped without an error') 'the alert does not say why nothing was tried'
    }
}
It 'service start: tries survive the state file' {
    $c = New-StartCase; $null = Invoke-StartCase $c
    $h = ConvertTo-VAHealthState ($c.Health | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable)
    Assert-Eq (@($h.serviceStarts['VeeamMountSvc']['tries']) -join ',') (Get-VAIso $t0)
    Assert $h.serviceStarts['VeeamMountSvc']['pending']
    Assert-Eq (ConvertTo-VAHealthState @{ serviceStarts = @{ X = 'junk' } }).serviceStarts.Count 0
}
@'
function Get-VAServiceSnapshot { param($Settings)
    foreach ($s in @(Get-Mock services)) { if (Test-Path (Join-Path $script:VARoot "state\started-$($s.Name)")) { $s.Status = 'Running' }; $s } }
function Start-VAService { param($Service)
    if (Get-Mock die) { [Environment]::Exit(9) }
    Set-Content (Join-Path $script:VARoot "state\started-$($Service.Name)") 'x' }
function Get-VAServiceExitCode { param($Service) Get-Mock exitCode }
function Get-VAStoppedDependency { param($Service) if (Get-Mock badLookup) { throw 'was uninstalled' } }
function Get-VAServiceFailedStart { param($Service) $false }
function Get-VAServiceStopReason { param($Service, $Since) }
function Get-VAUptime { if (Get-Mock badUptime) { throw 'no uptime' }; [timespan]::FromDays(1) }
'@ | Add-Content (Join-Path $e2e 'plugins\targets\zz-test.ps1')
$startWatch = @{ health = @{ enabled = $true; sessions = @{ enabled = $false }; services = @{ autoStart = @{ mode = 'crashed' } } } }
$startHealth = { @{ vbrVersion = '13.0.1'; serviceDownSince = @{ VeeamMountSvc = [datetimeoffset]::UtcNow.AddMinutes(-20).ToString('o') } } }
$startFlag = Join-Path $e2e 'state\started-VeeamMountSvc'
It 'watcher: starts a crashed service before it alerts; a card that fails to send goes out next time' {
    $mock = @{ services = @(New-Svc 'VeeamMountSvc' 'Stopped'); exitCode = 1067 }
    Set-Sandbox ($mock + @{ reject = @('*started again*') }) @{ health = (& $startHealth) } -Watch $startWatch
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert (Test-Path $startFlag) "not started: $output"
    Assert-Eq @(Get-Sent).Count 0
    $mock | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'mock.json')
    Assert-Eq (Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1') 0
    $sent = @(Get-Sent)
    Assert-Eq $sent.Count 1; Assert ($sent[0] -like 'health|True|*started again*') "$sent"
    Assert-Eq @((Get-SandboxState).health.serviceStarts.VeeamMountSvc.tries).Count 1
}
It 'watcher: a run killed while starting a service has already counted the try' {
    Set-Sandbox @{ services = @(New-Svc 'VeeamMountSvc' 'Stopped'); exitCode = 1067; die = $true } @{ health = (& $startHealth) } -Watch $startWatch
    Assert-Eq (Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1') 9
    Assert-Eq @((Get-SandboxState).health.serviceStarts.VeeamMountSvc.tries).Count 1
}
It 'watcher: trouble with starting services never costs the normal alert' {
    foreach ($trouble in 'badLookup', 'badUptime') {
        Set-Sandbox @{ services = @(New-Svc 'VeeamMountSvc' 'Stopped'); exitCode = 1067; $trouble = $true } @{ health = (& $startHealth) } -Watch $startWatch
        $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
        Assert (-not (Test-Path $startFlag)) "started despite $trouble"
        Assert-Eq @(@(Get-Sent) -like 'health|False|Not running*').Count 1
    }
}
It 'watcher: starts nothing that was stopped cleanly, with -WhatIf, in maintenance or while off' {
    $mock = @{ services = @(New-Svc 'VeeamMountSvc' 'Stopped'); exitCode = 1067 }
    $off = @{ health = @{ enabled = $true; sessions = @{ enabled = $false } } }
    $maint = (& $startHealth) + @{ maintenanceUntil = [datetimeoffset]::UtcNow.AddHours(1).ToString('o') }
    foreach ($case in @(
            @{ Name = 'clean stop'; Mock = @{ services = $mock.services; exitCode = 0 }; Alert = 1 }, @{ Name = '-WhatIf'; Args = '-WhatIf'; Alert = 0 }
            @{ Name = 'maintenance'; Health = $maint; Alert = 0 }, @{ Name = 'off'; Watch = $off; Alert = 1 })) {
        Set-Sandbox $(if ($case.Contains('Mock')) { $case.Mock } else { $mock }) @{ health = $(if ($case.Contains('Health')) { $case.Health } else { & $startHealth }) } -Watch $(if ($case.Contains('Watch')) { $case.Watch } else { $startWatch })
        $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1' @(if ($case.Contains('Args')) { $case.Args })
        Assert (-not (Test-Path $startFlag)) "started: $($case.Name)"
        if ($case.Name -ne '-WhatIf') { Assert-Eq @(@(Get-Sent) -like 'health|False|Not running*').Count $case.Alert }
    }
}

It 'stuck sessions: an all-clear when the session ends, with any result, once' {
    $set = (Get-VADefaultConfig).watch.health.sessions
    $run = { param($h, $list, $min) @((Update-VAStuckSessions -Settings $set -Sessions $list -Health $h -Now $t0.AddMinutes($min)).Events) }
    $new = { param($id) $s = New-RunSession $id 30; $s | Add-Member result ([pscustomobject]@{ result = 'None'; message = '' }) -Force; $s }
    $h = New-VAHealthState; $s = & $new 'a'
    Assert-Eq @(& $run $h @($s) 0)[0].details.check 'stuckSession'
    $s.state = 'Stopped'; $s.endTime = $t0.AddMinutes(3).ToString('o'); $s.result.result = 'Failed'; $s.result.message = 'Agent gone'
    $h2 = ConvertTo-VAHealthState ($h | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable)
    $e = @(& $run $h2 @($s) 5)
    Assert-Eq $e.Count 1; Assert $e[0].resolved; Assert-Eq $e[0].details.check 'stuckEnded'
    Assert ($e[0].title -like '*no longer stuck (finished: failed)'); Assert-Eq $e[0].report.status 'failed'
    Assert ((ConvertTo-VAPlainText $e[0].report) -match 'Agent gone'); Assert-DiscordLimits (ConvertTo-VADiscordEmbeds $e[0].report)
    Assert-Eq @(& $run $h2 @($s) 10).Count 0
    # VBR no longer lists it: the name comes from the state.
    # Missing from the list may be a hiccup, so that only counts after half an hour; coming back in between resets it.
    $s.state = 'Working'; $s.endTime = $null
    Assert-Eq @(& $run $h @() 5).Count 0; Assert-Eq @(& $run $h @() 30).Count 0
    Assert-Eq @(& $run $h @($s) 35).Count 0
    $h = ConvertTo-VAHealthState ($h | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable)
    Assert-Eq @(& $run $h @() 40).Count 0; Assert-Eq @(& $run $h @() 55).Count 0
    $e = @(& $run $h @() 71); Assert-Eq $e.Count 1; Assert ($e[0].title -like '*no longer stuck (no longer running)')
    # Still running but idle now: not known to be fine, so nothing is said until it ends.
    $h = New-VAHealthState; $s = & $new 'b'; $null = & $run $h @($s) 0; $s.state = 'Idle'
    Assert-Eq @(& $run $h @($s) 5).Count 0
    $s.state = 'Stopped'; $s.result.result = 'Success'
    Assert-Eq @(& $run $h @($s) 10)[0].details.check 'stuckEnded'
}
It 'stuck sessions: the all-clear goes where the alert went and the job report does not' {
    $c = New-MockConfig; $c.discord.webhookUrl = ''
    $c.targets = @(
        @{ type = 'webhook'; name = 'all'; url = 'https://a.example' }, @{ type = 'webhook'; name = 'health'; url = 'https://b.example'; kinds = @('health'); minSeverity = 'warning' }
        @{ type = 'webhook'; name = 'critical'; url = 'https://c.example'; minSeverity = 'critical' }, @{ type = 'webhook'; name = 'jobs'; url = 'https://d.example'; kinds = @('session') }
        @{ type = 'webhook'; name = 'quiet'; url = 'https://e.example'; kinds = @('health'); includeResolved = $false } | ForEach-Object { [pscustomobject]$_ })
    $who = { param($type, $result, $by = @{ WatcherReports = $true }) $s = New-MockSession -Name 'Job' -Type $type -Result $result
        (Get-VAStuckEndedTargets -Config $c -Session $s @by -Event (New-VAStuckEndedEvent -Id 'x' -Session $s)) -join ',' }
    Assert-Eq (& $who 'BackupJob' 'Success') 'health'
    Assert-Eq (& $who 'BackupJob' 'Failed') 'health'
    Assert-Eq (& $who 'AgentBackup' 'Success') 'all,health'   # its report only goes to the digest
    Assert-Eq (& $who 'AgentBackup' 'Failed') 'health'
    Assert-Eq (& $who 'BackupJob' 'Failed' @{}) 'all,health'   # no hook and missedSessions off: no report is coming
    $c.targets[0]['includeDeferred'] = $true
    Assert-Eq (& $who 'AgentBackup' 'Success') 'all,health'    # the watcher sends no digest-routed reports
    Assert-Eq (& $who 'AgentBackup' 'Success' @{ Reported = $true }) 'health'
    Assert-Eq ((Get-VAStuckEndedTargets -Config $c -Event (New-VAStuckEndedEvent -Id 'x' -Name 'Job')) -join ',') 'all,health'
    Assert ((ConvertTo-VAEventJson ([ordered]@{ title = 't'; onlyTargets = @('x') })) -notmatch 'onlyTargets')
}
It 'watcher: a health-only target hears that a stuck job ended, and only that' {
    $s = New-RunMock 'Long job' 'Success' 5
    $state = @{ vbrVersion = '13.0.1'; stuckAlerted = @($s.id); stuckSent = @($s.id); sessionProgress = @{ $s.id = @{ p = '40||'; at = [datetimeoffset]::UtcNow.AddHours(-9).ToString('o'); n = 'Long job' } } }
    $w = @{ health = @{ enabled = $true; services = @{ enabled = $false } } }
    Set-Sandbox @{ sessions = @($s) } @{ health = $state } @{ kinds = @('health'); minSeverity = 'warning' } $w
    Assert-Eq (Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1') 0
    Assert-Eq ((Get-Sent) -join ';') 'health|True|Long job is no longer stuck (finished: success)'
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'; Assert-Eq @(Get-Sent).Count 1
    Set-Sandbox @{ sessions = @($s) } @{ health = $state } @{} $w
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert-Eq ((Get-Sent) -join ';') 'session|True|Long job: Success'
}
It 'watcher: one undeliverable stuck message neither repeats nor holds up the others' {
    $old = [datetimeoffset]::UtcNow.AddHours(-30)
    $gone = New-RunMock 'Gone' 'Success' 5; $alsoGone = New-RunMock 'Also gone' 'Success' 5
    $stuck = New-MockSession -Name 'Stuck'; $stuck.state = 'Working'; $stuck.endTime = $null; $stuck.creationTime = $old.ToString('o')
    $prog = @{}; foreach ($x in $gone, $alsoGone) { $prog[$x.id] = @{ p = '40||'; at = $old.ToString('o'); n = $x.name } }
    $state = @{ vbrVersion = '13.0.1'; stuckAlerted = @($gone.id, $alsoGone.id); stuckSent = @($gone.id, $alsoGone.id); sessionProgress = $prog }
    Set-Sandbox @{ sessions = @($gone, $alsoGone, $stuck); reject = @('Gone is no longer*') } @{ health = $state } @{ kinds = @('health'); minSeverity = 'warning' } @{ health = @{ enabled = $true; services = @{ enabled = $false } } }
    1..3 | ForEach-Object { $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1' }
    Assert-Eq ((Get-Sent | ForEach-Object { ($_ -split '\|')[2] }) -join ';') 'Stuck appears stuck;Also gone is no longer stuck (finished: success)'
    Assert (@((Get-SandboxState).health.stuckAlerted) -contains $gone.id) 'the failed one is not retried'
    # Once it can be delivered it goes out, and only that.
    @{ sessions = @($gone, $alsoGone, $stuck) } | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'mock.json')
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert-Eq @(Get-Sent).Count 3; Assert (@(Get-Sent)[-1] -like '*Gone is no longer stuck*')
}
It 'watcher: a late all-clear goes only to the target that missed it, also when the session is no longer listed' {
    # "main" gets the job's own report; "mail" is health-only and down. The reject list matches by title.
    $job = New-RunMock 'Job A' 'Failed' 5
    $state = @{ vbrVersion = '13.0.1'; stuckAlerted = @($job.id); stuckSent = @($job.id); sessionProgress = @{ $job.id = @{ p = '40||'; at = [datetimeoffset]::UtcNow.AddHours(-9).ToString('o'); n = 'Job A'; j = $job.jobId } } }
    Set-Sandbox @{ sessions = @($job); reject = @('*no longer stuck*') } @{ health = $state } @{} @{ health = @{ enabled = $true; services = @{ enabled = $false } } }
    $cfg = Get-Content -Raw (Join-Path $e2e 'config\config.json') | ConvertFrom-Json
    $cfg.targets = @($cfg.targets) + [pscustomobject]@{ type = 'fake'; name = 'mail'; kinds = @('health'); minSeverity = 'warning' }
    $cfg | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'config\config.json')
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert-Eq ((Get-Sent) -join ';') 'session|False|Job A: Failed'
    $kept = (Get-SandboxState).health.sessionProgress[$job.id]
    Assert-Eq (@($kept.to) -join ',') 'mail'; Assert-Eq $kept.r 'Failed'
    # Gone from the list, still undeliverable, then working again.
    @{ sessions = @(); reject = @('*no longer stuck*') } | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'mock.json')
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'; Assert-Eq @(Get-Sent).Count 1
    @{ sessions = @() } | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $e2e 'mock.json')
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'
    Assert-Eq @(Get-Sent).Count 2; Assert-Eq @(Get-Sent)[-1] 'health|True|Job A is no longer stuck (finished: failed)'
    Assert ($output -match "to fake target 'mail'" -and $output -notmatch "to fake target 'main'") 'it went to the wrong target'
    $null = Invoke-Sandbox 'Invoke-VeeamAwareWatch.ps1'; Assert-Eq @(Get-Sent).Count 2
    Assert-Eq @((Get-SandboxState).health.stuckAlerted).Count 0
}
It 'setup: a target can get only server health, and change what it gets later' {
    $j = '{ "discord": {} }' | ConvertFrom-Json
    $spec = ConvertFrom-VATargetSpec 'teams:ops@health=https://contoso.example/x'
    $null = Add-VASetupTarget -Json $j -Type teams -Name $spec.Name -Url $spec.Url -MinSeverity $spec.MinSeverity
    $null = Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/abc' -MinSeverity health
    Assert-Eq ((Get-VASetupTargets $j).Scope -join ',') 'health,health'
    $round = $j | ConvertTo-Json -Depth 9 | ConvertFrom-Json
    $c = New-MockConfig; $c.discord.webhookUrl = ''; $c.targets = @($round.targets); $t = @(Get-VATargets $c)[0]
    $wants = { param($kind, $sev, $res = $false) Test-VATargetWants $c $t (New-VAEvent -Kind $kind -Severity $sev -Title 't' -Resolved:$res -Report (New-VATestReport)) }
    Assert (& $wants 'health' 'critical'); Assert (& $wants 'health' 'success' $true); Assert (-not (& $wants 'health' 'info'))
    foreach ($k in 'session', 'malware', 'repository', 'digest') { Assert (-not (& $wants $k 'critical')) $k }
    Set-VASetupScope -Json $j -Name 'ops' -Scope critical; Set-VASetupScope -Json $j -Name 'discord' -Scope info
    Assert-Eq ((Get-VASetupTargets $j).Scope -join ',') 'info,critical'
    Assert (-not $j.targets[0].PSObject.Properties['kinds'] -and -not $j.discord.PSObject.Properties['kinds'])
    $j.targets[0] | Add-Member kinds @('malware', 'health'); Assert-Eq (Get-VASetupTargets $j)[1].Scope 'custom'
    Assert-Eq (Get-VASetupScope ([pscustomobject]@{ minSeverity = 'Warning' }) 'teams') 'warning'
    # A digest must not be left with only a target that takes none.
    $j | Add-Member digests @([pscustomobject]@{ name = 'daily'; targets = @('ops') }, [pscustomobject]@{ name = 'weekly'; targets = @('ops', 'discord') })
    Set-VASetupScope -Json $j -Name 'ops' -Scope health
    Assert-Eq "$($j.digests[0].targets) | $($j.digests[1].targets)" '* | discord'
    Assert-Eq (Get-VASetupScope ([pscustomobject]@{ kinds = @('health'); minSeverity = 'critical' }) 'teams') 'custom'
    # The Discord block keeps nothing from a removed health-only target.
    Set-VASetupScope -Json $j -Name 'discord' -Scope health; Remove-VASetupTarget -Json $j -Name 'discord'
    $null = Add-VASetupTarget -Json $j -Type discord -Url 'https://discord.com/api/webhooks/1/abc'
    Assert-Eq (Get-VASetupTargets $j)[0].Scope 'info'
}

# ---- Questions about new features ---------------------------------------------------------------------------
It 'new features: asked until answered, and only when they apply' {
    $path = 'watch.health.services.autoStart.mode'
    $j = '{ "watch": { "health": { "services": { "exclude": [] } } } }' | ConvertFrom-Json
    Assert-Eq (@(Get-VANewFeatures $j).Path -join ',') $path
    Set-VASetupValue $j $path 'off'
    Assert-Eq @(Get-VANewFeatures $j).Count 0
    Assert-Eq @(Get-VANewFeatures ('{}' | ConvertFrom-Json)).Count 1
    foreach ($off in '{ "watch": { "health": { "enabled": false } } }', '{ "watch": { "health": { "services": { "enabled": false } } } }') {
        Assert-Eq @(Get-VANewFeatures ($off | ConvertFrom-Json)).Count 0
    }
}
It 'new features: every question has a real setting whose default is one of its answers' {
    foreach ($f in @(Get-VANewFeatures ('{}' | ConvertFrom-Json))) {
        $d = Get-VASetupValue ('{}' | ConvertFrom-Json) $f.Path
        Assert (@($f.Options.Keys) -contains "$d") "$($f.Path): default '$d' is not an option"
    }
}
It 'new features: the installer writes the answer, also when Enter keeps the default' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Install-VeeamAware.ps1'), [ref]$null, [ref]$null)
    foreach ($n in 'Read-Choice', 'Read-Feature', 'Edit-NewFeatures') {
        . ([scriptblock]::Create($ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true).Extent.Text))
    }
    foreach ($case in @(@('', 'off'), @('2', 'crashed'), @('3', 'any'))) {
        $answer = $case[0]
        function Read-VAInput { param($Prompt, $Default, $Note, $Wait) $answer }
        $json = '{ "watch": { "health": { "enabled": true } } }' | ConvertFrom-Json
        Edit-NewFeatures @(Get-VANewFeatures $json) 6>$null
        Assert-Eq $json.watch.health.services.autoStart.mode $case[1]
        Assert-Eq @(Get-VANewFeatures $json).Count 0
    }
}

It 'new features: the prompt is on screen before anything waits for a key' {
    $r = & (Get-Module VeeamAware) {
        $script:seen = ''
        function Write-Host { param($Object, [switch]$NoNewline, $ForegroundColor) $script:seen += "$Object" }
        function Read-Host { ' 2 ' }
        $script:atWait = $null
        $answered = Read-VAInput 'What now' '1' 'number' -Wait { $script:atWait = $script:seen; $true }
        $none = Read-VAInput 'What now' '1' 'number' -Wait { $false }
        @{ AtWait = $script:atWait; Answered = $answered; None = $none; Plain = (Read-VAInput 'What now' '1' 'number') }
    }
    Assert-Eq $r.AtWait '  What now (number) [1]: '
    Assert-Eq $r.Answered '2'; Assert-Eq $r.Plain '2'; Assert ($null -eq $r.None) 'no answer must not look like Enter'
}
It 'new features: an update asks, gives up when nobody answers, and never touches other settings' {
    $src = Get-Content -Raw (Join-Path $root 'Install-VeeamAware.ps1')
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$null, [ref]$null)
    foreach ($n in 'Read-Choice', 'Read-Feature') { . ([scriptblock]::Create($ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true).Extent.Text)) }
    # The installer's own block, told that there is a console (the test run may not have one).
    $block = [regex]::Match($src, '(?s)# 7\. New features.*?(?=# 8\. Done)').Value -replace '\[Environment\]::UserInteractive', '$console' -replace '-not \[Console\]::Is(In|Out)putRedirected', '$true'
    $configPath = Join-Path $tmp 'ask.json'
    $run = {
        param($someone, $answer, $noPrompt = $false, $console = $true)
        '{ "watch": { "intervalMinutes": 5 } }' | Set-Content $configPath
        $json = Get-Content -Raw $configPath | ConvertFrom-Json
        $Update = $true; $NoPrompt = $noPrompt
        # While the question waits, somebody edits the file.
        function Wait-FirstKey { '{ "watch": { "intervalMinutes": 7 } }' | Set-Content $configPath; $someone }
        function Read-VAInput { param($Prompt, $Default, $Note, $Wait) if (-not (& $Wait)) { return $null }; if ($answer -eq 'throw') { throw 'NonInteractive' }; $answer }
        . ([scriptblock]::Create($block)) 3>$null 6>$null
        Get-Content -Raw $configPath | ConvertFrom-Json
    }
    $j = & $run $true '2'
    Assert-Eq $j.watch.health.services.autoStart.mode 'crashed'; Assert-Eq $j.watch.intervalMinutes 7
    foreach ($case in @($false, '2'), @($true, 'throw'), @($true, '2', $true), @($true, '2', $false, $false)) {
        $j = & $run @case
        Assert-Eq @(Get-VANewFeatures $j).Count 1
    }
}

Write-Host 'Updates'
It 'orders versions, pre-releases before their release' {
    Assert-Eq (Compare-VAVersion 'v0.3.0' '0.2.9') 1
    Assert-Eq (Compare-VAVersion '0.3.0-preview.1' '0.3.0') -1
    Assert-Eq (Compare-VAVersion '0.3.0-preview.10' '0.3.0-preview.2') 1
    Assert-Eq (Compare-VAVersion 'v1.0' '1.0.0') 0
    Assert ($null -eq (ConvertTo-VASemVer 'nightly'))
}
It 'picks the newest release per channel' {
    $rel = @(
        [pscustomobject]@{ tag_name = 'v0.3.0'; prerelease = $false; draft = $false }
        [pscustomobject]@{ tag_name = 'v0.4.0-preview.2'; prerelease = $true; draft = $false }
        [pscustomobject]@{ tag_name = 'v0.5.0'; prerelease = $false; draft = $true }
        [pscustomobject]@{ tag_name = 'docs-update'; prerelease = $false; draft = $false }
    )
    Assert-Eq (Select-VARelease $rel 'stable').tag_name 'v0.3.0'
    Assert-Eq (Select-VARelease $rel 'preview').tag_name 'v0.4.0-preview.2'
    $rel += [pscustomobject]@{ tag_name = 'v0.4.0'; prerelease = $false; draft = $false }
    Assert-Eq (Select-VARelease $rel 'preview').tag_name 'v0.4.0'   # preview users get the stable release too
}
It 'update check never throws and reports a missing repository' {
    $c = New-MockConfig; $c.update.repository = 'not a repo'
    $u = Get-VAUpdateInfo -Config $c -Force
    Assert (-not $u.Available); Assert ("$($u.Error)" -match 'repository')
}
It 'install.ps1 accepts a package only when it matches its SHA256 file' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'install.ps1'), [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-PackageHash' }, $true)
    Assert ($null -ne $fn) 'Test-PackageHash not found in install.ps1'
    . ([scriptblock]::Create($fn.Extent.Text))
    $pkg = Join-Path $tmp 'pkg.zip'; $sum = Join-Path $tmp 'pkg.zip.sha256'
    Set-Content $pkg 'package bytes'
    $h = (Get-FileHash -Algorithm SHA256 -LiteralPath $pkg).Hash
    Set-Content $sum "$($h.ToLower())  pkg.zip"
    Assert (Test-PackageHash $pkg $sum) 'matching hash rejected'
    Set-Content $sum $h
    Assert (Test-PackageHash $pkg $sum) 'uppercase hash rejected'
    Set-Content $sum ('0' * 64 + '  pkg.zip')
    Assert (-not (Test-PackageHash $pkg $sum)) 'wrong hash accepted'
    Set-Content $sum ''
    Assert (-not (Test-PackageHash $pkg $sum)) 'empty sum file accepted'
    Set-Content $sum 'not a checksum'
    Assert (-not (Test-PackageHash $pkg $sum)) 'garbage sum file accepted'
    Set-Content $sum $h.Substring(0, 63)
    Assert (-not (Test-PackageHash $pkg $sum)) 'short hash accepted'
}

Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force

if ($env:VEEAMAWARE_TEST_WEBHOOK) {
    Write-Host 'Live Discord'
    $live = New-MockConfig; $live.discord.webhookUrl = $env:VEEAMAWARE_TEST_WEBHOOK; $live.discord.mentions.onFailure = @()
    It 'posts sample messages to the test webhook' { foreach ($s in $samples) { Send-VADiscord -Config $live -Embeds $s.Embeds } }
}

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "`n$($script:passes) passed, $($script:failures) failed"
exit $script:failures
