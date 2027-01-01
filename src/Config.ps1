# Configuration loading (defaults merged with config\config.json) and the encrypted REST credential.

function Get-VADefaultConfig {
    [ordered]@{
        discord       = [ordered]@{
            webhookUrl  = ''
            threadId    = ''           # optional: post into a thread / forum post of the webhook's channel
            username    = 'VeeamAware'
            avatarUrl   = ''
            statusBadges = $true       # upload a small status image as each report's thumbnail
            ansiColors   = $true       # colour the object table (Discord desktop/web; mobile shows it uncoloured)
            mentions   = [ordered]@{   # Discord mention strings, e.g. "<@123456789>" (user) or "<@&987654321>" (role)
                onFailure  = @()
                onWarning  = @()
                onSuccess  = @()
                onSecurity = @()        # malware, analyzer violations, four-eyes requests
            }
        }
        targets       = @()   # extra targets: discord | webhook (see docs\targets.md)
        vbr           = [ordered]@{
            dataSource           = 'auto'      # auto | rest | powershell (Community Edition: powershell)
            powershellProfile    = ''          # optional site override merged over src\Profiles\PowerShell\*.psd1
            server               = 'localhost'
            port                 = 443         # 13.1+ serves REST on 443; use 9419 on 13.0.x
            apiVersions          = @('1.3-rev2', '1.3-rev1', '1.3-rev0')  # tried in order until one is accepted
            skipCertificateCheck = $true       # VBR ships a self-signed certificate; keep server=localhost when true
            credentialFile       = 'secrets\vbr-credential.json'
            timeoutSeconds       = 60
        }
        # What happens to each finished job session. Rules are checked in order; the first whose "match" fits
        # the job decides, per result, one of: immediate | digest | both | off. See docs\configuration.md, "Routing".
        routing       = [ordered]@{
            rules = @(
                [ordered]@{
                    name    = 'Veeam Agents: failures now, the rest in the digest'
                    match   = [ordered]@{ jobTypes = @('AgentBackup', 'AgentPolicy') }
                    success = 'digest'; warning = 'digest'; failure = 'immediate'
                }
                [ordered]@{
                    name    = 'Everything else: report every run'
                    match   = [ordered]@{ jobs = @('*') }
                    success = 'immediate'; warning = 'immediate'; failure = 'immediate'
                }
            )
        }
        # Scheduled summaries. Each digest has its own schedule, job filter, sections and targets.
        digests       = @(
            [ordered]@{
                name          = 'daily'
                enabled       = $true
                schedule      = [ordered]@{ every = 'day'; at = '08:00' }   # every: day | week (then also day = 'Monday')
                targets       = @('*')                                    # target names, or * for all
                jobs          = [ordered]@{ include = @('*'); exclude = @(); jobTypes = @() }
                content       = 'all'          # all = every session; routed = only sessions routed to digest/both
                sections      = @('agents', 'jobs', 'repositories', 'security')
                skipWhenEmpty = $false
            }
        )
        notifications = [ordered]@{
            objectDetail       = 'all'        # all | problems | none
            maxObjects         = 15
            maxLogLines        = 6
            sessionWaitMinutes = 45            # how long the worker waits for the session to finish
        }
        watch         = [ordered]@{
            enabled              = $true
            intervalMinutes      = 5
            missedSessions       = $true      # report sessions no post-job hook reported (agent policies, jobs without the hook)
            malware              = $true
            securityAnalyzer     = $true
            authorizationRequests = $true
            repositories         = [ordered]@{
                enabled               = $true
                warnPercentFree       = 15
                criticalPercentFree   = 5
                notifyRecovery        = $true
                exclude               = @()
            }
            # Something that keeps going wrong and coming back (services, watcher, repositories): after
            # "changes" alerts/recoveries within withinMinutes, one "flapping" card instead of each change, then
            # one "settled" card once it has stayed the same for settleMinutes. See src\Flapping.ps1.
            flapping             = [ordered]@{
                enabled       = $true
                changes       = 4
                withinMinutes = 60
                settleMinutes = 30
            }
            # Server health (src\Health.ps1). Quiet while Veeam is upgrading or maintenance mode is on.
            # Alert timing (see src\Health.ps1); each check can override any of the three.
            health               = [ordered]@{
                enabled                = $true
                firstAlertAfterMinutes = 15      # a service must be down this long before the first alert
                repeatEveryMinutes     = 60      # reminder while a problem lasts (0 = alert once)
                backUpForMinutes       = 5       # a recovery must hold this long before "recovered"
                services = [ordered]@{
                    enabled        = $true
                    include        = @('Veeam*', 'postgresql*', 'MSSQL$VEEAMSQL*')   # name or display name; automatic start only
                    exclude        = @()
                    required       = @('VeeamBackupSvc')   # always checked; "Missing" when not installed
                    notifyRecovery = $true
                    # Start a stopped service again (automatic-start services only; see src\Health.ps1).
                    autoStart      = [ordered]@{
                        mode         = 'off'   # off | crashed (ended with an error or failed to start) | any
                        afterMinutes = 5       # down this long before the first try
                        maxAttempts  = 2       # tries per outage
                        maxPerDay    = 3       # tries per service in 24 hours, so a crash loop ends
                        # Veeam tools that stop the services themselves (best guess at their names; docs say use maintenance mode)
                        holdWhileRunning = @('*Veeam*DBConfig*', '*Veeam*Config*Restore*')
                    }
                }
                sessions = [ordered]@{
                    enabled           = $true
                    minHours          = 2        # never "stuck" before this
                    usualFactor       = 3        # stuck after 3x the job's typical run time...
                    hours             = 12       # ...or after this when the job has no history
                    noProgressMinutes = 240      # or no progress at all for this long (0 = off)
                    excludeTypes      = @('BackupCopyJob', 'FileBackupCopy')   # keep a session open all the time
                    excludeStates     = @('Idle')
                    excludeJobs       = @()
                    jobs              = @()      # fixed limits: [{ "job": "Big*", "hours": 24 }]
                }
                watcher  = [ordered]@{
                    failureAlertAfter = 3        # failed watcher runs in a row before an alert (0 = off)
                    notifyRecovery    = $true
                }
                upgrade  = [ordered]@{
                    enabled             = $true
                    quietMinutes        = 30     # stay quiet this long after an upgrade ends / VBR's version changes
                    maxHours            = 6      # an "installer" seen longer than this no longer pauses alerts
                    notifyVersionChange = $true
                    processNames        = @('*Veeam*Setup*', '*Veeam*Upgrade*')
                }
            }
        }
        logging       = [ordered]@{
            level         = 'Info'
            retentionDays = 14
        }
        # Updates come from GitHub releases. stable = full releases only; preview = pre-releases too.
        update        = [ordered]@{
            channel    = 'stable'
            notify     = $true        # the digest mentions a newer release on the channel
            repository = ''           # owner/repo; empty = the project's own repository
        }
    }
}

function Merge-VAConfig {
    param($Base, $Override)
    if ($null -eq $Override) { return $Base }
    foreach ($prop in $Override.PSObject.Properties) {
        if ($prop.Name -like '_*') { continue }  # "_comment" keys in the example file
        $existing = if ($Base.Contains($prop.Name)) { $Base[$prop.Name] } else { $null }
        if ($existing -is [System.Collections.IDictionary] -and $prop.Value -is [System.Management.Automation.PSCustomObject]) {
            $Base[$prop.Name] = Merge-VAConfig $existing $prop.Value
        }
        else {
            $Base[$prop.Name] = $prop.Value
        }
    }
    return $Base
}

function Get-VAConfig {
    # -AllowNoTargets: the installer loads the config before any target is set up ("set up later").
    param([string]$Path = (Join-Path $script:VARoot 'config\config.json'), [switch]$AllowNoTargets)
    $config = Get-VADefaultConfig
    if (Test-Path $Path) {
        $json = Get-Content -Raw -Path $Path | ConvertFrom-Json
        $script:VAConfigMigrations = Convert-VALegacyConfig $json   # pre-release settings -> routing/digests (in memory)
        $config = Merge-VAConfig $config $json
    }
    elseif ($Path) {
        throw "Config file not found: $Path. Run Install-VeeamAware.ps1 or copy config\config.example.json."
    }
    # A broken target (bad URL, unknown type, plugin that didn't load) or a digest naming a missing target only
    # sets that target aside: failing the whole config here would stop every alert, the stale-watcher check
    # included, before anything is even logged. The scripts log these warnings once their log is open.
    $warnings = @(@(Repair-VAConfigValues -Config $config -Default (Get-VADefaultConfig)) + @(Set-VAInvalidTargetsAside $config))
    $soft = @(Test-VADigestTargetNames $config)
    $errors = @(Test-VAConfig $config | Where-Object { $_ -notin $soft -and $_ -notin $warnings -and -not ($AllowNoTargets -and $_ -like 'No notification target configured*') })
    $script:VAConfigWarnings = @($warnings + $soft + @(Test-VAConfigPatterns $config) | Where-Object { $_ })
    if ($errors) { throw ("Invalid configuration:`n - " + (@($script:VAConfigWarnings + $errors) -join "`n - ")) }
    $script:VAActiveConfig = $config   # display settings (badges, ANSI) for embed builders that take no -Config
    return $config
}

function Repair-VAConfigValues {
    <#
    Puts back the default for a setting whose value can't work (text where a number belongs, an unknown log
    level), returning a warning for each. Otherwise the [int] cast or the logger's ValidateSet would throw in
    every script, after validation said the file was fine.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Default, [string]$Prefix = '')
    foreach ($k in @($Default.Keys)) {
        if (-not $Config.Contains($k)) { continue }
        $d = $Default[$k]; $v = $Config[$k]; $path = "$Prefix$k"
        if ($d -is [System.Collections.IDictionary]) {
            if ($v -is [System.Collections.IDictionary]) { Repair-VAConfigValues -Config $v -Default $d -Prefix "$path." }
            continue
        }
        if (($d -is [int] -or $d -is [long] -or $d -is [double]) -and $null -ne $v -and -not ($v -is [bool])) {
            $n = 0.0
            if (-not [double]::TryParse("$v", [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$n)) {
                $Config[$k] = $d
                "$path must be a number (got '$v'); using $d."
            }
        }
    }
    if (-not $Prefix -and $Config.logging -is [System.Collections.IDictionary] -and "$($Config.logging.level)" -notin 'Debug', 'Info', 'Warning', 'Error') {
        $was = $Config.logging.level; $Config.logging.level = 'Info'
        "logging.level must be Debug, Info, Warning or Error (got '$was'); using Info."
    }
    if (-not $Prefix) {
        # Anything but a known mode counts as off: a typo must never start services.
        $auto = Get-VAProp $Config 'watch.health.services.autoStart'
        if ($null -ne $auto -and "$(Get-VAProp $auto 'mode' 'off')" -notin 'off', 'crashed', 'any') {
            $was = Get-VAProp $auto 'mode' $auto
            $Config.watch.health.services.autoStart = $Default.watch.health.services.autoStart
            "watch.health.services.autoStart.mode must be off, crashed or any (got '$was'); using off."
        }
        elseif ($null -ne $auto -and $auto -isnot [System.Collections.IDictionary]) {
            $Config.watch.health.services.autoStart = $Default.watch.health.services.autoStart
            'watch.health.services.autoStart must be { "mode": "off" | "crashed" | "any" }; using off.'
        }
    }
}

function Set-VAInvalidTargetsAside {
    <#
    Disables (in memory) every target with a configuration problem and returns one warning per problem.
    Targets become hashtables here so the flag sticks; the top-level "discord" block gets enabled = false.
    #>
    param([Parameter(Mandatory)]$Config)
    $Config['targets'] = @(@(Get-VAProp $Config 'targets' @()) | Where-Object { $_ } | ForEach-Object {
            if ($_ -is [System.Collections.IDictionary]) { $_ } else { ConvertTo-VAHashtable $_ } })
    foreach ($issue in @(Get-VATargetIssues $Config)) {
        $t = $issue.Target
        if ($null -eq $t) {
            if ($issue.Message -like 'No notification target configured*') { continue }   # nothing to set aside
            "$($issue.Message)"; continue
        }
        if ($t.Contains('_legacy') -and $t._legacy) {
            if ($Config.discord -is [System.Collections.IDictionary]) { $Config.discord['enabled'] = $false }
            else { $Config.discord | Add-Member enabled $false -Force }
        }
        else { $t['enabled'] = $false }
        "$($issue.Message) This target is skipped until it is fixed."
    }
}

function Test-VAConfigPatterns {
    <#
    One warning per wildcard pattern that isn't valid ("Veeam[x") and per Discord username Discord refuses. These are
    warnings, not errors: a bad exclude matches nothing (excludes nothing) and a bad name falls back to the default,
    while a config error would stop the watcher.
    #>
    param([Parameter(Mandatory)]$Config)
    $check = {
        param($Path, $Patterns, $Effect)
        foreach ($p in @($Patterns | Where-Object { $_ })) {
            if (-not (Test-VAWildcardPattern "$p")) { "${Path}: pattern '$p' is not a valid wildcard and matches nothing ($Effect)." }
        }
    }
    $i = 0
    foreach ($rule in @(Get-VAProp $Config 'routing.rules' @())) {
        $i++
        if (-not $rule) { continue }
        $m = Get-VAProp $rule 'match'
        & $check "routing.rules[$i].match.jobs" (Get-VAProp $m 'jobs') 'the rule never applies for it'
        & $check "routing.rules[$i].match.jobTypes" (Get-VAProp $m 'jobTypes') 'the rule never applies for it'
        & $check "routing.rules[$i].match.exclude" (Get-VAProp $m 'exclude') 'excludes nothing'
    }
    $i = 0
    foreach ($d in @(Get-VAProp $Config 'digests' @())) {
        $i++
        if (-not $d) { continue }
        & $check "digests[$i].jobs.include" (Get-VAProp $d 'jobs.include') 'includes nothing'
        & $check "digests[$i].jobs.exclude" (Get-VAProp $d 'jobs.exclude') 'excludes nothing'
        & $check "digests[$i].jobs.jobTypes" (Get-VAProp $d 'jobs.jobTypes') 'includes nothing'
    }
    & $check 'watch.repositories.exclude' (Get-VAProp $Config 'watch.repositories.exclude') 'excludes nothing'
    $h = 'watch.health'
    & $check "$h.services.include" (Get-VAProp $Config "$h.services.include") 'includes nothing'
    & $check "$h.services.exclude" (Get-VAProp $Config "$h.services.exclude") 'excludes nothing'
    & $check "$h.services.required" (Get-VAProp $Config "$h.services.required") 'requires nothing'
    & $check "$h.sessions.excludeJobs" (Get-VAProp $Config "$h.sessions.excludeJobs") 'excludes nothing'
    & $check "$h.sessions.excludeTypes" (Get-VAProp $Config "$h.sessions.excludeTypes") 'excludes nothing'
    & $check "$h.sessions.excludeStates" (Get-VAProp $Config "$h.sessions.excludeStates") 'excludes nothing'
    $i = 0
    foreach ($r in @(Get-VAProp $Config "$h.sessions.jobs" @())) {
        $i++
        if ($r) { & $check "$h.sessions.jobs[$i].job" (Get-VAProp $r 'job') 'the limit never applies' }
    }
    & $check "$h.upgrade.processNames" (Get-VAProp $Config "$h.upgrade.processNames") 'matches no process'

    # The name Discord posts as: Discord refuses some, and the sender falls back to 'VeeamAware'.
    $named = @(@{ Label = 'discord.username'; Value = Get-VAProp $Config 'discord.username' })
    foreach ($t in @(Get-VAProp $Config 'targets' @())) {
        if ($t -and "$(Get-VAProp $t 'type')" -eq 'discord') { $named += @{ Label = "Target '$(Get-VAProp $t 'name' '')'"; Value = Get-VAProp $t 'username' } }
    }
    foreach ($n in $named) {
        $u = "$($n.Value)"
        if (-not $u) { continue }   # empty = the default name
        $problem = Test-VASetupDiscordName $u
        if ($problem) { "$($n.Label): username '$u' is refused by Discord ($problem); posts use 'VeeamAware' instead." }
    }
}

function Get-VAConfigWarnings {
    <# Problems the last Get-VAConfig worked around (a target set aside, a digest naming a missing target). #>
    if (Get-Variable -Name VAConfigWarnings -Scope Script -ErrorAction SilentlyContinue) { @($script:VAConfigWarnings | Where-Object { $_ }) }
}

function Write-VAConfigWarnings {
    <# Logs what Get-VAConfig worked around; the scripts call this right after Initialize-VALog. #>
    foreach ($w in @(Get-VAConfigWarnings)) { Write-VALog "Configuration: $w" -Level Warning }
}

function Get-VAConfigMigrations {
    <# What the last Get-VAConfig translated from older config layouts (in memory; the file is unchanged). #>
    if (Get-Variable -Name VAConfigMigrations -Scope Script -ErrorAction SilentlyContinue) { @($script:VAConfigMigrations | Where-Object { $_ }) }
}

function Test-VAConfig {
    param([Parameter(Mandatory)]$Config)
    $errors = [System.Collections.Generic.List[string]]::new()
    if ($Config.discord.webhookUrl -and "$($Config.discord.webhookUrl)" -notmatch '^https://') {
        $errors.Add('discord.webhookUrl must be a Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>), or empty.')
    }
    foreach ($e in (Test-VATargetConfig $Config)) { $errors.Add($e) }
    if ($Config.notifications.objectDetail -notin 'all', 'problems', 'none') { $errors.Add('notifications.objectDetail must be all, problems or none.') }
    if ("$($Config.vbr.dataSource)" -notin 'auto', 'rest', 'powershell') { $errors.Add('vbr.dataSource must be auto, rest or powershell.') }
    foreach ($e in (Test-VARoutingConfig $Config)) { $errors.Add($e) }
    $r = $Config.watch.repositories
    if ([double]$r.criticalPercentFree -gt [double]$r.warnPercentFree) { $errors.Add('watch.repositories.criticalPercentFree must not exceed warnPercentFree.') }
    if ($Config.vbr.skipCertificateCheck -and $Config.vbr.server -notin 'localhost', '127.0.0.1', '::1', $env:COMPUTERNAME) {
        $errors.Add('vbr.skipCertificateCheck is only allowed when vbr.server is the local machine.')
    }
    return $errors
}

function Resolve-VAPath {
    param([Parameter(Mandatory)][string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return (Join-Path $script:VARoot $Path)
}

# The REST credential is encrypted with DPAPI (LocalMachine scope) because the post-job script runs as the
# Veeam Backup Service account (Local System by default) while the installer runs as an administrator.
# The installer restricts the secrets folder ACL to SYSTEM and Administrators.
$script:VAEntropy = [System.Text.Encoding]::UTF8.GetBytes('VeeamAware/vbr-credential/v1')

function Save-VASecret {
    <# Stores a single secret string (webhook token, API key, signing secret) with the same DPAPI protection. #>
    param([Parameter(Mandatory)][securestring]$Secret, [Parameter(Mandatory)][string]$Path, [string]$Label = 'secret')
    Save-VACredential -Credential ([pscredential]::new($Label, $Secret)) -Path $Path
}

function Get-VASecret {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-VACredential (Resolve-VAPath $Path)).GetNetworkCredential().Password
}

function Save-VACredential {
    param([Parameter(Mandatory)][pscredential]$Credential, [Parameter(Mandatory)][string]$Path)
    $plain = [System.Text.Encoding]::UTF8.GetBytes($Credential.GetNetworkCredential().Password)
    # An empty value would save fine but never read back (ConvertTo-SecureString throws on an empty string).
    if ($plain.Length -eq 0) { throw "The secret or password is empty, so nothing was saved to $Path." }
    try {
        $cipher = [System.Security.Cryptography.ProtectedData]::Protect($plain, $script:VAEntropy, 'LocalMachine')
    }
    finally { [Array]::Clear($plain, 0, $plain.Length) }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [ordered]@{ username = $Credential.UserName; password = [Convert]::ToBase64String($cipher); scope = 'LocalMachine' } |
        ConvertTo-Json | Set-Content -Path $Path -Encoding utf8NoBOM
}

function Get-VACredential {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { throw "REST credential file not found: $Path. Run Install-VeeamAware.ps1 -UseRest to store one (licensed editions only)." }
    $data = Get-Content -Raw $Path | ConvertFrom-Json
    $plain = [System.Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($data.password), $script:VAEntropy, 'LocalMachine')
    try {
        $secure = [System.Text.Encoding]::UTF8.GetString($plain) | ConvertTo-SecureString -AsPlainText -Force
    }
    finally { [Array]::Clear($plain, 0, $plain.Length) }
    return [pscredential]::new($data.username, $secure)
}
