# Target registry and router: delivers events to every configured target that wants them.
#
# Target types are modules that call Register-VATargetType. Built-in ones live in src\Targets\ (discord, teams,
# webhook); add your own by dropping a .ps1 into plugins\targets\ (see docs\writing-a-target.md).
#
# Targets come from config "targets": [...]. Each entry has a "type", a unique "name", its type's options and
# these common filters:
#   minSeverity      info | warning | critical   (default: info; resolutions always pass when includeResolved)
#   kinds            list of event kinds, or ["*"] (default)
#   includeResolved  send "problem cleared" events (default true)
#   includeDeferred  also receive sessions routed to the digest only, as they finish (default false)
#   enabled          default true
# The top-level "discord" block is shorthand for a Discord target named "discord".
# Digests go to the targets listed in each digest's "targets", regardless of minSeverity.

$script:VATargetTypes = [ordered]@{}
$script:VAPluginErrors = [System.Collections.Generic.List[string]]::new()

function Register-VATargetType {
    <#
    .SYNOPSIS
    Registers a target type. Scriptblocks:
      Send      param($Target, $Event, $Context)  deliver; throw on failure. With $Context.WhatIf, write the payload
                                                   to the output instead of sending it.
      Validate  param($Target, $Context)          return one string per problem (optional)
      Wants     param($Target, $Event)            return $false to skip an event the common filters allowed (optional)
      Test      param($Target, $Context)          connectivity check for Test-VeeamAwareTarget.ps1 (optional;
                                                   the default sends a "VeeamAware is connected" test event)
    $Target is the config entry as an ordered hashtable; $Event is a veeamaware.event/v1 hashtable (its .report
    is the neutral layout to render); $Context has Config, WhatIf, Server, Version and Root.
    #>
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]*$')][string]$Type,
        [Parameter(Mandatory)][scriptblock]$Send,
        [scriptblock]$Validate,
        [scriptblock]$Wants,
        [scriptblock]$Test,
        [string]$Description
    )
    $source = $MyInvocation.ScriptName
    if ($script:VATargetTypes.Contains($Type)) { Write-Verbose "Target type '$Type' from $source replaces the one from $($script:VATargetTypes[$Type].Source)" }
    $script:VATargetTypes[$Type] = [pscustomobject]@{
        Type = $Type; Description = $Description; Send = $Send; Validate = $Validate; Wants = $Wants; Test = $Test; Source = $source
    }
}

function Get-VATargetType {
    param([string]$Type)
    if ($Type) { if ($script:VATargetTypes.Contains($Type)) { return $script:VATargetTypes[$Type] } return $null }
    return @($script:VATargetTypes.Values)
}

function Get-VATargetModuleFiles {
    <#
    Target type modules in load order: src\Targets\*.ps1, then plugins\targets\*.ps1 (a plugin may replace a
    built-in type of the same name), then any folders in $env:VEEAMAWARE_PLUGIN_PATH (';'-separated, for
    developing a plugin). VeeamAware.psm1 dot-sources them. Plugins run as the Veeam service account, so keep
    plugins\ writable by administrators only.
    #>
    $dirs = @((Join-Path $PSScriptRoot 'Targets'), (Join-Path $script:VARoot 'plugins\targets'))
    if ($env:VEEAMAWARE_PLUGIN_PATH) { $dirs += @($env:VEEAMAWARE_PLUGIN_PATH -split ';' | Where-Object { $_ }) }
    foreach ($dir in $dirs) {
        if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Filter '*.ps1' -File | Sort-Object Name }
    }
}

function Get-VAPluginErrors { $script:VAPluginErrors.ToArray() }

function New-VATargetContext {
    param($Config, [switch]$WhatIf)
    if (-not $Config) { $Config = $script:VAActiveConfig }
    [pscustomobject]@{ Config = $Config; WhatIf = [bool]$WhatIf; Server = $env:COMPUTERNAME; Version = $script:VAVersion; Root = $script:VARoot }
}

function Get-VATargets {
    <# -IncludeDisabled: also targets with "enabled": false (to check that names other settings use exist). #>
    param([Parameter(Mandatory)]$Config, [switch]$IncludeDisabled)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($t in @(Get-VAProp $Config 'targets' @())) {
        if (-not $t) { continue }
        $h = if ($t -is [System.Collections.IDictionary]) { $t } else { ConvertTo-VAHashtable $t }
        # A target missing "name" or "type" is reported by Get-VATargetIssues; until then everything that reads
        # $t.name / $t.type (routing, digests) must not throw under StrictMode.
        foreach ($k in 'name', 'type') { if (-not $h.Contains($k)) { $h[$k] = '' } }
        if (-not $IncludeDisabled -and $h.Contains('enabled') -and -not $h.enabled) { continue }
        $list.Add($h)
    }
    # The top-level "discord" block is the target named "discord", alongside any Discord entries in "targets"
    # (one per channel). It is skipped only when a "targets" entry posts to the same webhook and thread, i.e.
    # it was moved there and the old block left behind, which would otherwise post everything twice.
    $legacy = Get-VAProp $Config 'discord'
    $same = {
        param($t) (Get-VAProp $t 'type') -eq 'discord' -and "$(Get-VAProp $t 'webhookUrl')".TrimEnd('/') -eq "$(Get-VAProp $legacy 'webhookUrl')".TrimEnd('/') -and
        "$(Get-VAProp $t 'threadId')" -eq "$(Get-VAProp $legacy 'threadId')"
    }
    $legacyOn = $IncludeDisabled -or ($null -eq (Get-VAProp $legacy 'enabled')) -or [bool](Get-VAProp $legacy 'enabled')
    if ($legacy -and $legacyOn -and "$(Get-VAProp $legacy 'webhookUrl')" -match '^https://' -and -not @($list | Where-Object { & $same $_ })) {
        $d = ConvertTo-VAHashtable $legacy
        $d.type = 'discord'; $d.name = 'discord'; $d._legacy = $true
        $list.Insert(0, $d)
    }
    return $list.ToArray()   # unrolled so callers can pipe it; wrap in @() when a count is needed
}

function ConvertTo-VAHashtable {
    param($Object)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}; foreach ($k in $Object.Keys) { $h[$k] = ConvertTo-VAHashtable $Object[$k] }; return $h
    }
    if ($Object -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}; foreach ($p in $Object.PSObject.Properties) { $h[$p.Name] = ConvertTo-VAHashtable $p.Value }; return $h
    }
    if ($Object -is [array]) { return , @($Object | ForEach-Object { ConvertTo-VAHashtable $_ }) }
    return $Object
}

function Get-VATargetOption {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$Name, $Default)
    if ($Target.Contains($Name) -and $null -ne $Target[$Name] -and "$($Target[$Name])" -ne '') { return $Target[$Name] }
    return $Default
}

function Get-VATargetIssues {
    <# Every target problem as @{ Target; Message }. Target is the offending target, or $null for global ones. #>
    param([Parameter(Mandatory)]$Config)
    $issues = [System.Collections.Generic.List[object]]::new()
    $add = { param($t, $m) $issues.Add([pscustomobject]@{ Target = $t; Message = $m }) }
    foreach ($e in $script:VAPluginErrors) { & $add $null "Target plugin failed to load: $e" }
    $targets = @(Get-VATargets $Config)
    if (-not $targets.Count) { & $add $null 'No notification target configured: set discord.webhookUrl or add an entry to "targets".' }
    $names = @{}
    $ctx = New-VATargetContext -Config $Config
    foreach ($t in $targets) {
        # Get-VAProp: a target missing "name" or "type" would otherwise throw under StrictMode.
        $n = "$(Get-VAProp $t 'name')"; $typeName = "$(Get-VAProp $t 'type')"
        if (-not $n) { & $add $t "A target of type '$typeName' has no name."; continue }
        if ($names.ContainsKey($n)) {
            & $add $t "Duplicate target name '$n'.$(if ($n -eq 'discord') { ' The top-level "discord" block is the target named "discord"; give the other Discord target its own name.' })"
            continue
        }
        $names[$n] = $true
        $bad = [System.Collections.Generic.List[string]]::new()
        if ("$(Get-VATargetOption $t 'minSeverity' 'info')" -notin 'info', 'success', 'warning', 'critical') { $bad.Add("Target '$n': minSeverity must be info, warning or critical.") }
        $type = if ($typeName) { Get-VATargetType $typeName }   # Get-VATargetType '' would list every type
        if (-not $type) {
            $known = (Get-VATargetType | ForEach-Object Type) -join ', '
            $bad.Add("Target '$n': $(if ($typeName) { "unknown type '$typeName'" } else { 'no type set' }) (available: $known).")
        }
        elseif ($type.Validate) {
            try { foreach ($msg in @(& $type.Validate $t $ctx)) { if ($msg) { $bad.Add("Target '$n': $msg") } } }
            catch { $bad.Add("Target '$n': validation failed: $($_.Exception.Message)") }
        }
        foreach ($m in $bad) { & $add $t $m }
    }
    return $issues.ToArray()
}

function Test-VATargetConfig {
    param([Parameter(Mandatory)]$Config)
    @(Get-VATargetIssues $Config | ForEach-Object Message)
}

function Test-VATargetWants {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Event)
    $kinds = @(Get-VATargetOption $Target 'kinds' @('*'))
    if ($kinds -notcontains '*' -and $kinds -notcontains $Event.kind) { return $false }
    $type = Get-VATargetType "$($Target.type)"
    if (-not $type) { return $false }
    if ($type.Wants) {
        # A plugin's hook must not take down delivery to every other target.
        try { if (-not (& $type.Wants $Target $Event)) { return $false } }
        catch { Write-VALog "Target '$($Target.name)': its Wants hook failed, skipping this event: $($_.Exception.Message)" -Level Warning; return $false }
    }
    if ($Event.kind -in 'digest', 'test') { return $true }   # the digest's own "targets" list already chose this target
    if ($Event.deferred -and -not (Get-VATargetOption $Target 'includeDeferred' $false)) { return $false }
    if ($Event.resolved) { return [bool](Get-VATargetOption $Target 'includeResolved' $true) }
    return (Get-VASeverityRank $Event.severity) -ge (Get-VASeverityRank (Get-VATargetOption $Target 'minSeverity' 'info'))
}

function Send-VATargetEvent {
    <# Delivers one event to one target through its type's Send hook. Returns what the hook wrote (WhatIf payloads). #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Event, [switch]$WhatIf)
    $type = Get-VATargetType "$($Target.type)"
    if (-not $type) { throw "unknown target type '$($Target.type)'" }
    & $type.Send $Target $Event (New-VATargetContext -Config $Config -WhatIf:$WhatIf)
}

function Send-VAEvent {
    <#
    .SYNOPSIS
    Sends one event to every interested target. A failing target is logged and does not stop the others.
    Returns the number of targets that accepted it; throws only if every interested target failed.
    $Outages (target name -> outage failures in a row) is kept by a caller that sends many events: a target
    unreachable twice running is skipped, so it does not cost a full retry cycle for every event after that.
    -Track remembers in the state which targets are failing, for the digest.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Event, [string[]]$OnlyTargets, [switch]$WhatIf, [hashtable]$Outages, [switch]$Track)
    $wanted = @(Get-VATargets $Config | Where-Object {
            (-not $OnlyTargets -or $OnlyTargets -contains $_.name) -and (Test-VATargetWants -Config $Config -Target $_ -Event $Event)
        })
    if (-not $wanted.Count) { Write-VALog "No target wants $($Event.kind) event '$($Event.title)'" -Level Debug; return 0 }
    $ok = 0
    $errors = @()
    foreach ($t in $wanted) {
        if ($null -ne $Outages -and $Outages[$t.name] -ge 2) {
            $errors += "$($t.name): skipped, unreachable or misconfigured earlier in this run"
            Write-VALog "Target '$($t.name)' skipped for '$($Event.title)': unreachable or misconfigured earlier in this run" -Level Error
            continue
        }
        try {
            # Collect sender output (WhatIf payloads) so it never leaks into this function's return value.
            $output = @(Send-VATargetEvent -Config $Config -Target $t -Event $Event -WhatIf:$WhatIf)
            $ok++
            if ($null -ne $Outages) { $Outages[$t.name] = 0 }
            # A hook can report "delivered, but" with a custom object that has a TargetWarning. Hooks may output anything
            # else too, and looking into a foreign object could throw after the delivery.
            $warning = @($output | Where-Object { $_ -is [System.Management.Automation.PSCustomObject] } | ForEach-Object { Get-VAProp $_ 'TargetWarning' } | Where-Object { $_ }) -join '; '
            if ($warning) { Write-VALog "Target '$($t.name)': $warning" -Level Warning }
            if ($Track -and -not $WhatIf) { Set-VATargetResult -Target $t.name -ErrorText $warning }
            if ($WhatIf) {
                Write-Host "----- WhatIf: $($t.type) target '$($t.name)' would receive:"
                $output | ForEach-Object { Write-Host $_ }
            }
            else { Write-VALog "Delivered $($Event.kind) event '$($Event.title)' to $($t.type) target '$($t.name)'" }
        }
        catch {
            # Only an outage counts: a rejected event (bad data, bad webhook) says nothing about the next one.
            # TargetDown (wrong password, certificate...) would fail for every event: skip the target from now on.
            if ($null -ne $Outages -and $_.Exception.Data['TargetDown']) { $Outages[$t.name] = 2 }
            elseif ($null -ne $Outages) { $Outages[$t.name] = if ($_.Exception.Data['Outage']) { [int]$Outages[$t.name] + 1 } else { 0 } }
            $errors += "$($t.name): $($_.Exception.Message)"
            if ($Track -and -not $WhatIf) { Set-VATargetResult -Target $t.name -ErrorText $_.Exception.Message }
            Write-VALog "Target '$($t.name)' failed for '$($Event.title)': $($_.Exception.Message)" -Level Error
        }
    }
    if ($ok -eq 0) { throw ('All targets failed: ' + ($errors -join ' | ')) }
    return $ok
}

function Test-VATarget {
    <# Connectivity check for one target: its type's Test hook, or a "VeeamAware is connected" test event. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Target, [string]$SourceText, [switch]$WhatIf)
    $type = Get-VATargetType "$($Target.type)"
    if (-not $type) { throw "unknown target type '$($Target.type)'" }
    $ctx = New-VATargetContext -Config $Config -WhatIf:$WhatIf
    if ($type.Test) { return (& $type.Test $Target $ctx) }
    $evt = New-VAEvent -Kind test -Severity info -Title 'VeeamAware test' -Text "Test event from VeeamAware on $env:COMPUTERNAME." `
        -Report (New-VATestReport -SourceText $SourceText)
    & $type.Send $Target $evt $ctx
}

# ---- HTTP helper for target types ------------------------------------------------------------------------

function Get-VAUserAgent { "VeeamAware/$script:VAVersion PowerShell/$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)" }

function Format-VASafeUrl {
    <#
    A URL for logs and error messages. Webhook URLs carry their secret in the path or query (Discord's token,
    Teams' sig=, most generic webhooks), so only scheme and host are kept. The local VBR REST API keeps its
    path (no secrets there), never the query.
    #>
    param([AllowNull()][string]$Url)
    # Any user:password@ part is dropped; an IPv6 host keeps its brackets.
    if ("$Url" -notmatch '^(?<scheme>https?://)(?:[^/@?#]*@)?(?<hp>(?<host>\[[^\]]+\]|[^/?#:]+)(?::\d+)?)(?<path>/[^?#]*)?') { return '(url)' }
    $base = "$($Matches['scheme'])$($Matches['hp'])"
    if ($Matches['host'] -in 'localhost', '127.0.0.1', '[::1]') { return "$base$($Matches['path'])" }
    "$base/…"
}

function Hide-VAUrlSecret {
    <# Replaces the full URL in a message (an error text that echoes it back) with its safe form. #>
    param([AllowNull()][string]$Text, [AllowNull()][string]$Url)
    if (-not $Text -or -not $Url) { return $Text }
    $Text.Replace($Url, (Format-VASafeUrl $Url))
}

function Invoke-VAHttpJson {
    <#
    JSON request with retries on 429/5xx/network errors. Returns the parsed response body (or $null).
    An error meaning "the service is unreachable or overloaded" has Data['Outage'] set (see Send-VAEvent).
    #>
    param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Uri, [System.Collections.IDictionary]$Headers = @{},
        [string]$Body, [int]$TimeoutSec = 30, [int]$Attempts = 4)
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $params = @{ Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutSec = $TimeoutSec; SkipHttpErrorCheck = $true; UserAgent = Get-VAUserAgent }
        if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
            $params.Body = [System.Text.Encoding]::UTF8.GetBytes($Body); $params.ContentType = 'application/json; charset=utf-8'
        }
        try { $resp = Invoke-WebRequest @params }
        catch {
            if ($attempt -eq $Attempts) {
                $ex = [System.Exception]::new("Request to $(Format-VASafeUrl $Uri) failed: $(Hide-VAUrlSecret "$($_.Exception.Message)" $Uri)")
                $ex.Data['Outage'] = $true
                throw $ex
            }
            Start-Sleep -Seconds (2 * $attempt); continue
        }
        $code = [int]$resp.StatusCode
        if ($code -ge 200 -and $code -lt 300) {
            if ([string]::IsNullOrWhiteSpace($resp.Content)) { return $null }
            try { return ($resp.Content | ConvertFrom-Json) } catch { return $resp.Content }
        }
        if (($code -eq 429 -or $code -ge 500) -and $attempt -lt $Attempts) {
            $wait = 2 * $attempt
            $ra = "$($resp.Headers['Retry-After'])"
            if ($ra -match '^\d+$') { $wait = [Math]::Min(60, [int]$ra) }
            Start-Sleep -Seconds $wait; continue
        }
        $ex = [System.Exception]::new("$Method $(Format-VASafeUrl $Uri) returned $code`: $(Hide-VAUrlSecret (Limit-VAText "$($resp.Content)" 500) $Uri)")
        $ex.Data['StatusCode'] = $code
        if ($code -eq 429 -or $code -ge 500) { $ex.Data['Outage'] = $true }
        throw $ex
    }
}
