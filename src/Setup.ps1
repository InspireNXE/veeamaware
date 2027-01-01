# Target setup for Install-VeeamAware.ps1: reads and edits the targets in a parsed config.json (the object
# from ConvertFrom-Json), so the installer's prompts stay thin and the editing logic is testable.
#
# The first Discord target named "discord" lives in the top-level "discord" block (so discord.* settings in
# docs\configuration.md apply to it); every other target goes in "targets". Disabled entries are not listed.
# Adding a target with the same name replaces a disabled shipped example, but never a disabled target of the
# user's own (its name counts as taken).

$script:VASetupTypes = [ordered]@{
    discord = @{ Label = 'Discord channel'; Hint = 'Channel settings > Integrations > Webhooks > New Webhook > Copy Webhook URL'
        Pattern = '^https://(?:(?:ptb|canary)\.)?discord(?:app)?\.com/api/webhooks/\d+/[\w-]+$'; Example = 'https://discord.com/api/webhooks/<id>/<token>' }
    teams   = @{ Label = 'Microsoft Teams channel'; Hint = 'Channel ... > Workflows > "Post to a channel when a webhook request is received"'
        Pattern = '^https://\S+$'; Example = 'https://...' }
    webhook = @{ Label = 'Generic JSON webhook (n8n, Home Assistant, your own API)'; Hint = 'Receives veeamaware.event/v1 JSON by POST'
        Pattern = '^https?://\S+$'; Example = 'https://n8n.example.com/webhook/veeam' }
    # No URL of its own: smtp://server:port stands in for one here and is never written to the config.
    email   = @{ Label = 'E-mail (your mail server, or a relay)'; Hint = 'Sent over SMTP. The password is encrypted on this server and never stored in config.json.'
        Pattern = '^smtp://\S+$'; Example = 'smtp://mail.example.com:587' }
    m365    = @{ Label = 'E-mail from a Microsoft 365 mailbox'; Hint = 'Needs an app registration in Microsoft Entra: see docs\targets.md, "Microsoft 365". For a connector that trusts this server''s IP address, choose the other e-mail type.'
        Pattern = '^m365://\S+$'; Example = 'm365://veeam@example.com' }
}
$script:VASetupMailTypes = @('email', 'm365')
$script:VASetupSeverities = [ordered]@{ info = 'Everything (successes too)'; warning = 'Warnings and failures'; critical = 'Failures only'
    health = 'Only server health: stopped services, stuck jobs, the watcher failing (no job reports or digests)' }

function Test-VAPlaceholderUrl { param([AllowNull()][string]$Url) "$Url" -notmatch '^https?://' -or "$Url" -match 'replace-me' }

function Format-VAMaskedUrl {
    <# "https://discord.com/…" — enough to recognise a target without printing the token. #>
    param([string]$Url)
    if ("$Url" -match '^(?:smtp|m365)://(.+)$') { $Matches[1] }
    elseif ("$Url" -match '^(https?://[^/?#]+)') { "$($Matches[1])/…" } else { '(not set)' }
}

function Get-VASetupTargets {
    <# The enabled targets in a parsed config: Name, Type, Url, MinSeverity, Scope (what it gets), InBlock (top-level discord). #>
    param([Parameter(Mandatory)]$Json)
    $d = Get-VAProp $Json 'discord'
    if ($d -and -not (Test-VAPlaceholderUrl (Get-VAProp $d 'webhookUrl'))) {
        [pscustomobject]@{ Name = 'discord'; Type = 'discord'; Url = "$($d.webhookUrl)"; MinSeverity = "$(Get-VAProp $d 'minSeverity' 'info')".ToLowerInvariant(); Scope = Get-VASetupScope $d 'discord'; InBlock = $true }
    }
    foreach ($t in @(Get-VAProp $Json 'targets' @())) {
        if (-not $t -or -not (Get-VAProp $t 'enabled' $true)) { continue }
        $url = "$(Get-VAProp $t 'url' (Get-VAProp $t 'webhookUrl' ''))"
        if ("$(Get-VAProp $t 'type')" -eq 'email') { $m = Get-VAEmailSettings (ConvertTo-VAHashtable $t); $url = "smtp://$($m.Server):$($m.Port)" }
        if ("$(Get-VAProp $t 'type')" -eq 'm365') { $url = "m365://$(Get-VAProp $t 'from' '')" }
        [pscustomobject]@{ Name = "$(Get-VAProp $t 'name')"; Type = "$(Get-VAProp $t 'type')"; Url = $url; InBlock = $false
            MinSeverity = "$(Get-VAProp $t 'minSeverity' $(if ("$(Get-VAProp $t 'type')" -in $script:VASetupMailTypes) { 'warning' } else { 'info' }))".ToLowerInvariant(); Scope = Get-VASetupScope $t "$(Get-VAProp $t 'type')" }
    }
}

function Test-VAExampleTarget {
    <# $true for a shipped example entry (placeholder or example.com URL), which setup may replace. Setup only:
       Test-VAPlaceholderUrl is shared with the Validate blocks, which must not treat example.com as unset. #>
    param($Target)
    if ("$(Get-VAProp $Target 'type')" -eq 'email') { return ("$(Get-VAProp $Target 'server')" -match '(^|\.)example\.(com|org|net)$') }
    if ("$(Get-VAProp $Target 'type')" -eq 'm365') { return ("$(Get-VAProp $Target 'from')" -match '@(.*\.)?example\.(com|org|net)$') }
    $url = "$(Get-VAProp $Target 'url' (Get-VAProp $Target 'webhookUrl' ''))"
    if (Test-VAPlaceholderUrl $url) { return $true }
    try { $h = ([uri]$url).Host } catch { return $false }
    return ($h -match '(^|\.)example\.(com|org|net)$')
}

function Get-VAKeptDisabledNames {
    <# Names of disabled targets that are not shipped examples: the user's own, switched off. #>
    param([Parameter(Mandatory)]$Json)
    @(@(Get-VAProp $Json 'targets' @()) | Where-Object { $_ -and -not (Get-VAProp $_ 'enabled' $true) -and -not (Test-VAExampleTarget $_) } |
            ForEach-Object { "$(Get-VAProp $_ 'name')" })
}

function Get-VASetupScope {
    <# What a target gets: a key of Get-VASetupSeverities, or 'custom' when "kinds" was set by hand. #>
    param($Entry, [string]$Type)
    $kinds = @(Get-VAProp $Entry 'kinds' @('*'))
    $sev = "$(Get-VAProp $Entry 'minSeverity' $(if ($Type -in $script:VASetupMailTypes) { 'warning' } else { 'info' }))".ToLowerInvariant()
    # Health with "critical" is something else: stuck jobs and a failing watcher are warnings.
    if ($kinds.Count -eq 1 -and $kinds[0] -eq 'health' -and $sev -ne 'critical') { return 'health' }
    if ($kinds -notcontains '*') { return 'custom' }
    if ($sev -eq 'success') { 'info' } else { $sev }
}

function Set-VASetupScope {
    <# Changes what an existing target gets. This replaces a "kinds" list set by hand. #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][ValidateSet('info', 'warning', 'critical', 'health')][string]$Scope)
    $t = @(Get-VASetupTargets $Json | Where-Object Name -eq $Name)
    if (-not $t) { throw "No target named '$Name'." }
    $o = if ($t[0].InBlock) { $Json.discord } else { @($Json.targets | Where-Object { $_ -and "$(Get-VAProp $_ 'name')" -eq $Name -and (Get-VAProp $_ 'enabled' $true) })[0] }
    if ($Scope -eq 'health') { $o | Add-Member kinds ([string[]]@('health')) -Force; Remove-VASetupDigestTarget -Json $Json -Name $Name } else { $o.PSObject.Properties.Remove('kinds') }
    $o | Add-Member minSeverity $(if ($Scope -eq 'health') { 'warning' } else { $Scope }) -Force
}

function Get-VAFreeTargetName {
    <# "discord", then "discord-2", "discord-3"... skipping names already in use (a target of the user's own that is switched off counts). #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Base)
    $used = @(Get-VASetupTargets $Json | ForEach-Object Name) + @(Get-VAKeptDisabledNames $Json)
    if ($used -notcontains $Base) { return $Base }
    for ($i = 2; ; $i++) { if ($used -notcontains "$Base-$i") { return "$Base-$i" } }
}

function Test-VASetupTarget {
    <# Problems with a target about to be added (empty = fine). #>
    param([Parameter(Mandatory)]$Json, [string]$Type, [string]$Name, [string]$Url)
    if (-not $script:VASetupTypes.Contains($Type)) { return "Unknown type '$Type' (use $($script:VASetupTypes.Keys -join ', '))." }
    $spec = $script:VASetupTypes[$Type]
    if ("$Url".Trim() -notmatch $spec.Pattern) { return "That doesn't look like a $($spec.Label) URL ($($spec.Example))." }
    if ("$Name" -notmatch '^[A-Za-z0-9][\w.-]*$') { return 'Names use letters, digits, dot, dash and underscore.' }
    if (@(Get-VASetupTargets $Json | Where-Object Name -eq $Name).Count) { return "A target named '$Name' already exists." }
    if (@(Get-VAKeptDisabledNames $Json) -contains $Name) { return "A target named '$Name' already exists (switched off)." }
    if ($Type -in $script:VASetupMailTypes) { return }   # one mail server or mailbox can serve several targets
    $dup = @(Get-VASetupTargets $Json | Where-Object { $_.Url.TrimEnd('/') -eq "$Url".Trim().TrimEnd('/') })
    if ($dup.Count) { return "Target '$($dup[0].Name)' already posts to that URL." }
}

function Test-VASetupDiscordName {
    <# Problems with the name a Discord target posts as (empty = fine). Discord refuses these itself. #>
    param([string]$Name)
    if (-not "$Name".Trim()) { return 'The name cannot be empty.' }
    if ("$Name".Length -gt 80) { return 'Discord allows at most 80 characters.' }
    if ("$Name" -match '(?i)discord|clyde') { return "Discord doesn't allow 'discord' or 'clyde' in the name." }
}

function Add-VASetupTarget {
    <# Adds a target to the parsed config. Extra options (tokenFile...) come in $Options. Returns its name. #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Type, [string]$Name, [Parameter(Mandatory)][string]$Url,
        [ValidateSet('info', 'warning', 'critical', 'health')][string]$MinSeverity = 'info', [hashtable]$Options = @{})
    $health = $MinSeverity -eq 'health'   # see Get-VASetupScope
    if ($health) { $MinSeverity = 'warning'; $Options = $Options.Clone(); $Options['kinds'] = [string[]]@('health') }
    if (-not $Name) { $Name = Get-VAFreeTargetName $Json $Type }
    $problem = Test-VASetupTarget -Json $Json -Type $Type -Name $Name -Url $Url
    if ($problem) { throw $problem }
    $Url = $Url.Trim()
    if ($Type -in $script:VASetupMailTypes) {
        $bad = @(if ($Type -eq 'email') { Get-VAEmailProblems (Get-VAEmailSettings $Options) } else { Get-VAM365Problems (Get-VAM365Settings $Options) })
        if ($bad) { throw "E-mail target '$Name': $($bad -join ' ') Add it with the installer's menu or in config.json (docs\targets.md)." }
    }

    # The first Discord target named "discord" fills the top-level block (keeping its mentions etc.).
    $d = Get-VAProp $Json 'discord'
    if ($Type -eq 'discord' -and $Name -eq 'discord' -and (-not $d -or (Test-VAPlaceholderUrl (Get-VAProp $d 'webhookUrl')))) {
        if (-not $d) { $Json | Add-Member discord ([pscustomobject]@{}); $d = $Json.discord }
        $d | Add-Member webhookUrl $Url -Force
        if ($MinSeverity -ne 'info') { $d | Add-Member minSeverity $MinSeverity -Force }
        elseif ($d.PSObject.Properties['minSeverity']) { $d.PSObject.Properties.Remove('minSeverity') }
        if (-not $health -and (Get-VASetupScope $d 'discord') -eq 'health') { $d.PSObject.Properties.Remove('kinds') }   # left from an earlier target
        foreach ($k in $Options.Keys) { $d | Add-Member $k $Options[$k] -Force }
        return $Name
    }

    $entry = [ordered]@{ type = $Type; name = $Name; enabled = $true }
    if ($Type -eq 'discord') { $entry.webhookUrl = $Url } elseif ($Type -notin $script:VASetupMailTypes) { $entry.url = $Url }
    $entry.minSeverity = $MinSeverity
    foreach ($k in $Options.Keys) { $entry[$k] = $Options[$k] }
    # A disabled shipped example with this name is replaced rather than duplicated. Test-VASetupTarget has
    # already refused a name held by the user's own disabled target.
    $list = @(@(Get-VAProp $Json 'targets' @()) | Where-Object { $_ -and ("$(Get-VAProp $_ 'name')" -ne $Name -or -not (Test-VAExampleTarget $_)) })
    $list += [pscustomobject]$entry
    $Json | Add-Member targets $list -Force
    return $Name
}

function Set-VASetupCertificate {
    <# Saves the certificate an e-mail target trusts in config.json; an empty -Sha256 goes back to the normal check. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name, [string]$Sha256)
    $json = Get-Content -Raw $Path | ConvertFrom-Json
    $t = @(Get-VAProp $json 'targets' @() | Where-Object { $_ -and "$(Get-VAProp $_ 'name')" -eq $Name -and "$(Get-VAProp $_ 'type')" -eq 'email' })
    if ($t.Count -ne 1) { throw "No e-mail target named '$Name' in $Path." }
    if ($Sha256) { $t[0] | Add-Member certificateSha256 $Sha256 -Force }
    # The normal check means just that: without the fingerprint, a left-over "accept any" would take over.
    else { foreach ($k in 'certificateSha256', 'allowUntrustedCertificate') { $t[0].PSObject.Properties.Remove($k) } }
    $json | ConvertTo-Json -Depth 20 | Set-Content $Path -Encoding utf8NoBOM
}

function Remove-VASetupTarget {
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Name)
    $t = @(Get-VASetupTargets $Json | Where-Object Name -eq $Name)
    if (-not $t) { throw "No target named '$Name'." }
    if ($t[0].InBlock) { $Json.discord.webhookUrl = '' }
    else { $Json | Add-Member targets @(@(Get-VAProp $Json 'targets' @()) | Where-Object { $_ -and "$(Get-VAProp $_ 'name')" -ne $Name }) -Force }
    Remove-VASetupDigestTarget -Json $Json -Name $Name
}

function Remove-VASetupDigestTarget {
    <# Takes a target that is gone, or takes no digests, off the digests that name it; one left with none goes to all. #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Name)
    foreach ($d in @(Get-VAProp $Json 'digests' @() | Where-Object { $_ })) {
        $to = @(Get-VAProp $d 'targets' @('*'))
        if ($to -contains $Name) {
            $rest = @($to | Where-Object { $_ -ne $Name })
            $d | Add-Member -NotePropertyName targets -NotePropertyValue ([string[]]$(if ($rest) { $rest } else { @('*') })) -Force
        }
    }
}

function Get-VASetupSecretFiles {
    <# The secret files config.json points at, as written there: one target's (-Name), else every target's and the REST credential's. #>
    param([Parameter(Mandatory)]$Json, [string]$Name)
    $targets = @(Get-VAProp $Json 'targets' @() | Where-Object { $_ })
    if ($Name) { $targets = @($targets | Where-Object { "$(Get-VAProp $_ 'name')" -eq $Name }) }
    $files = @(foreach ($t in $targets) { foreach ($k in 'tokenFile', 'signingSecretFile', 'passwordFile', 'secretFile') { "$(Get-VAProp $t $k '')" } })
    if (-not $Name) { $files += "$(Get-VASetupValue $Json 'vbr.credentialFile' 'secrets\vbr-credential.json')" }
    @($files | Where-Object { $_ })
}

function Remove-VASetupOrphanSecrets {
    <# Deletes secret files a removed target used, once nothing in the final config uses them. Returns what it deleted. #>
    param([Parameter(Mandatory)]$Json, [string[]]$Candidates = @(), [string]$Root = $script:VARoot)
    $full = { param($p) [IO.Path]::GetFullPath($(if ([IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $Root $p })) }
    $secrets = (& $full 'secrets').TrimEnd('\') + '\'
    $inUse = @(Get-VASetupSecretFiles $Json | ForEach-Object { & $full $_ })
    foreach ($c in @($Candidates | Where-Object { $_ } | Select-Object -Unique)) {
        $p = & $full $c
        # Only files inside secrets\, never one the config still points at.
        if (-not $p.StartsWith($secrets, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $p -PathType Leaf) -or $inUse -contains $p) { continue }
        try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop; $p }
        catch { Write-Warning "Could not delete $p`: $($_.Exception.Message)" }
    }
}

function Test-VAMentionText {
    <# Discord mention strings typed in the installer: space or comma separated <@id>, <@&id>, @here, @everyone. #>
    param([string]$Text)
    $items = @("$Text" -split '[\s,]+' | Where-Object { $_ })
    return (-not @($items | Where-Object { $_ -notmatch '^<@[!&]?\d+>$|^@(everyone|here)$' }).Count)
}

function Get-VASetupMentions {
    <# A Discord target's mention list for one kind ("Failure", "Security"...). #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Kind)
    $t = if ($Name -eq 'discord' -and @(Get-VASetupTargets $Json | Where-Object { $_.Name -eq 'discord' -and $_.InBlock }).Count) { Get-VAProp $Json 'discord' }
    else { @(Get-VAProp $Json 'targets' @()) | Where-Object { $_ -and "$(Get-VAProp $_ 'name')" -eq $Name } | Select-Object -First 1 }
    @(Get-VAProp $t "mentions.on$Kind" @() | Where-Object { $_ })
}

function Set-VASetupMentions {
    <# Sets a Discord target's mention list for the given kinds (top-level discord block or a targets entry). #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Kinds, [string[]]$Mentions = @())
    $t = @(Get-VASetupTargets $Json | Where-Object Name -eq $Name)
    if (-not $t) { throw "No target named '$Name'." }
    if ($t[0].Type -ne 'discord') { throw "Mentions are Discord only; '$Name' is $($t[0].Type)." }
    $o = if ($t[0].InBlock) { $Json.discord } else { @($Json.targets | Where-Object { $_ -and "$(Get-VAProp $_ 'name')" -eq $Name })[0] }
    if (-not (Get-VAProp $o 'mentions') -or $o.mentions -isnot [System.Management.Automation.PSCustomObject]) { $o | Add-Member mentions ([pscustomobject]@{}) -Force }
    foreach ($k in $Kinds) { $o.mentions | Add-Member "on$k" @($Mentions | Where-Object { $_ }) -Force }
}

function Set-VASetupDigestTargets {
    <# Points a digest at some targets by name; none or all of them = "*". #>
    param([Parameter(Mandatory)]$Digest, [string[]]$Names = @(), [string[]]$All = @())
    $pick = @($Names | Where-Object { $_ } | Select-Object -Unique)
    $value = if (-not $pick.Count -or ($All.Count -and -not @($All | Where-Object { $pick -notcontains $_ }).Count)) { @('*') } else { $pick }
    $Digest | Add-Member -NotePropertyName targets -NotePropertyValue ([string[]]$value) -Force   # one name must stay a list, not unroll to a string
}

function ConvertFrom-VATargetSpec {
    <# "-Target" values: "discord=https://...", "teams:ops=https://...", "webhook:n8n@warning=https://...". #>
    param([Parameter(Mandatory)][string]$Spec)
    if ($Spec -notmatch '^\s*(?<type>[a-z]+)(?::(?<name>[\w.-]+))?(?:@(?<sev>info|warning|critical|health))?\s*=\s*(?<url>\S+)\s*$') {
        throw "Can't read -Target '$Spec'. Use type[:name][@severity]=url, e.g. teams:ops@warning=https://..."
    }
    [pscustomobject]@{ Type = $Matches['type']; Name = "$($Matches['name'])"; MinSeverity = $(if ($Matches['sev']) { $Matches['sev'] } else { 'info' }); Url = $Matches['url'] }
}

function Get-VASetupTypes { $script:VASetupTypes }
function Get-VASetupSeverities { $script:VASetupSeverities }

# ---- Settings (installer menu) -------------------------------------------------------------------------------
#
# The installer edits config.json in place: values are read from the effective config (defaults + file), so a
# prompt's default is whatever is set now, and only the keys the user changes are written to the file.

function Get-VASetupValue {
    <# The effective value of a dotted path: config.json's value, else VeeamAware's default. #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Path, $Default = $null)
    $copy = $Json | ConvertTo-Json -Depth 20 | ConvertFrom-Json   # Merge-VAConfig changes what it is given
    $effective = Merge-VAConfig (Get-VADefaultConfig) $copy
    Get-VAProp $effective $Path $Default
}

function Set-VASetupValue {
    <# Sets a dotted path in the parsed config.json, creating the objects on the way. #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Path, [AllowNull()]$Value)
    $parts = $Path.Split('.')
    $o = $Json
    foreach ($p in $parts[0..($parts.Count - 2)]) {
        $next = $o.PSObject.Properties[$p]
        if (-not $next -or $next.Value -isnot [System.Management.Automation.PSCustomObject]) {
            $o | Add-Member -NotePropertyName $p -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $o = $o.$p
    }
    $o | Add-Member -NotePropertyName $parts[-1] -NotePropertyValue $Value -Force
}

function Get-VASetupDigest {
    <# The first digest in config.json (the one the installer edits), creating "daily" when there is none. #>
    param([Parameter(Mandatory)]$Json)
    $list = @(Get-VAProp $Json 'digests' @())
    if (-not $list) {
        $d = [pscustomobject]@{ name = 'daily'; enabled = $true; schedule = [pscustomobject]@{ every = 'day'; at = '08:00' }; targets = @('*') }
        $Json | Add-Member digests @($d) -Force
        return $d
    }
    return $list[0]
}

$script:VAAgentModes = [ordered]@{
    failures = @{ Label = 'Failures right away, everything else in the digest'; Short = 'failures right away, the rest in the digest'; success = 'digest'; warning = 'digest'; failure = 'immediate' }
    problems = @{ Label = 'Warnings and failures right away, successes in the digest'; Short = 'warnings and failures right away'; success = 'digest'; warning = 'immediate'; failure = 'immediate' }
    all      = @{ Label = 'Every run right away'; Short = 'every run right away'; success = 'immediate'; warning = 'immediate'; failure = 'immediate' }
    digest   = @{ Label = 'Digest only'; Short = 'digest only'; success = 'digest'; warning = 'digest'; failure = 'digest' }
}
function Get-VAAgentModes { $script:VAAgentModes }

function Get-VASetupAgentMode {
    <# How agent job results are routed now: a key of Get-VAAgentModes, 'custom' or $null (no agent rule). #>
    param([Parameter(Mandatory)]$Json)
    $rules = @(Get-VASetupValue $Json 'routing.rules' @())
    $r = $rules | Where-Object { @(Get-VAProp $_ 'match.jobTypes' @()) -contains 'AgentBackup' } | Select-Object -First 1
    if (-not $r) { return $null }
    foreach ($k in $script:VAAgentModes.Keys) {
        $m = $script:VAAgentModes[$k]
        if ("$(Get-VAProp $r 'success')" -eq $m.success -and "$(Get-VAProp $r 'warning')" -eq $m.warning -and "$(Get-VAProp $r 'failure')" -eq $m.failure) { return $k }
    }
    'custom'
}

function Set-VASetupAgentMode {
    <# Points the agent routing rule at a mode, adding the rule (first) when config.json has none. #>
    param([Parameter(Mandatory)]$Json, [Parameter(Mandatory)][string]$Mode)
    $m = $script:VAAgentModes[$Mode]; if (-not $m) { throw "Unknown agent mode '$Mode'." }
    $rules = @(Get-VASetupValue $Json 'routing.rules' @())
    $r = $rules | Where-Object { @(Get-VAProp $_ 'match.jobTypes' @()) -contains 'AgentBackup' } | Select-Object -First 1
    if (-not $r) {
        $r = [pscustomobject]@{ name = 'Veeam Agents'; match = [pscustomobject]@{ jobTypes = @('AgentBackup', 'AgentPolicy') } }
        $rules = @($r) + $rules
    }
    # A rule that comes from the defaults is a dictionary; Add-Member would hang note properties on it that never reach the file.
    $set = { param($k, $v) if ($r -is [System.Collections.IDictionary]) { $r[$k] = $v } else { $r | Add-Member -NotePropertyName $k -NotePropertyValue $v -Force } }
    foreach ($k in 'success', 'warning', 'failure') { & $set $k $m[$k] }
    & $set 'name' "Veeam Agents: $($m.Label.ToLowerInvariant())"
    Set-VASetupValue $Json 'routing.rules' @($rules)
}

# Settings added after the first release that are worth asking about once. The installer asks those config.json
# has no value for yet, during an update too, and writes the answer even when it is the default, so each is asked
# only once. To announce a new feature, add an entry: Path (the key that marks it answered), Title, Hint, Prompt,
# Options (answer -> what it means) and optionally When (skip it while it returns $false).
$script:VASetupFeatures = @(
    [ordered]@{
        Path = 'watch.health.services.autoStart.mode'; Title = 'Start stopped services'
        Hint = 'When a Veeam service or its database stops, VeeamAware can start it again and tell you. It pauses during Veeam upgrades, other installs and maintenance mode, and tries only a few times a day. With option 3, turn on maintenance mode (Set-VeeamAwareMaintenance.ps1) before you stop a service yourself or restore the Veeam configuration. Change this any time: Install-VeeamAware.ps1, Health alerts.'
        Prompt = 'What to do when a service stops'
        Options = [ordered]@{ off = 'Only alert me'; crashed = 'Start it if it crashed or failed to start; if it just stopped, only alert'; any = 'Always start it, even if somebody stopped it on purpose' }
        When = { param($Json) [bool](Get-VASetupValue $Json 'watch.health.enabled' $true) -and [bool](Get-VASetupValue $Json 'watch.health.services.enabled' $true) }
    }
)
function Get-VASetupFeature { param([Parameter(Mandatory)][string]$Path) $script:VASetupFeatures | Where-Object { $_.Path -eq $Path } | Select-Object -First 1 }

function Get-VANewFeatures {
    <# The feature questions this config.json has no answer for (the key is not in the file) and that apply to it. #>
    param([Parameter(Mandatory)]$Json)
    foreach ($f in $script:VASetupFeatures) {
        if ($null -ne (Get-VAProp $Json $f.Path)) { continue }
        if ($f.Contains('When') -and -not (& $f.When $Json)) { continue }
        $f
    }
}

function Format-VAMinutes {
    param([int]$Minutes)
    if ($Minutes -le 0) { return 'never' }
    if ($Minutes % 1440 -eq 0) { return "$($Minutes / 1440) d" }
    if ($Minutes % 60 -eq 0) { return "$($Minutes / 60) h" }
    "$Minutes min"
}

function Get-VASetupSummary {
    <# The installer menu: one line per settings group, showing what is set now. #>
    param([Parameter(Mandatory)]$Json)
    $targets = @(Get-VASetupTargets $Json)
    $h = Get-VASetupValue $Json 'watch.health'
    $health = if (-not (Get-VAProp $h 'enabled' $true)) { 'off' } else {
        $tm = Get-VAHealthTiming $h 'services'
        "on, alert after $(Format-VAMinutes $tm.FirstAlertAfter), repeat $(if ($tm.RepeatEvery -gt 0) { "every $(Format-VAMinutes $tm.RepeatEvery)" } else { 'never' })$(if (-not (Get-VAProp $h 'sessions.enabled' $true)) { ', stuck jobs off' })$(if (($auto = "$(Get-VAProp $h 'services.autoStart.mode' 'off')") -ne 'off') { ", starts $(if ($auto -eq 'crashed') { 'crashed' } else { 'stopped' }) services" })"
    }
    $d = @(Get-VASetupValue $Json 'digests' @()) | Select-Object -First 1
    $digest = if (-not $d) { 'none' } elseif (-not (Get-VAProp $d 'enabled' $true)) { "'$($d.name)' off" } else {
        $when = if ("$(Get-VAProp $d 'schedule.every' 'day')" -eq 'week') { "$(Get-VAProp $d 'schedule.day' 'Monday')s" } else { 'daily' }
        $to = @(Get-VAProp $d 'targets' @('*'))
        "'$($d.name)' $when at $(Get-VAProp $d 'schedule.at' '08:00')$(if ($to -notcontains '*' -and $targets.Count -gt 1) { " to $($to -join ', ')" })"
    }
    $agent = Get-VASetupAgentMode $Json
    $r = Get-VASetupValue $Json 'watch.repositories'
    $storage = if (-not (Get-VAProp $r 'enabled' $true)) { 'off' } else { "warn at $(Get-VAProp $r 'warnPercentFree' 15)% free, critical at $(Get-VAProp $r 'criticalPercentFree' 5)%" }
    [ordered]@{
        targets = @{ Label = 'Targets'; Value = $(if ($targets) { ($targets | ForEach-Object Name) -join ', ' } else { 'none' }) }
        health  = @{ Label = 'Health alerts'; Value = $health }
        storage = @{ Label = 'Repository space'; Value = $storage }
        digest  = @{ Label = 'Digest'; Value = $digest }
        agents  = @{ Label = 'Agent jobs'; Value = $(if ($agent -and $script:VAAgentModes.Contains($agent)) { $script:VAAgentModes[$agent].Short } elseif ($agent) { 'custom routing rule' } else { 'every run right away' }) }
        watch   = @{ Label = 'Watcher'; Value = "every $(Format-VAMinutes ([int](Get-VASetupValue $Json 'watch.intervalMinutes' 5)))" }
        source  = @{ Label = 'Data source'; Value = "$(Get-VASetupValue $Json 'vbr.dataSource' 'auto')" }
        updates = @{ Label = 'Updates'; Value = "$(Get-VASetupValue $Json 'update.channel' 'stable') channel$(if (-not (Get-VASetupValue $Json 'update.notify' $true)) { ', no digest note' })" }
        hooks   = @{ Label = 'Post-job hook'; Value = 'review, attach or remove' }
    }
}

# Installer console style. One palette everywhere, so the eye learns it once:
#   heading   white title on a dark-cyan rule      hint      dark grey (what a setting does)
#   key       cyan (what you type: 1, 2, a, r)     value     green (what is set now, the default)
#   done      green                                warning   yellow
function Get-VAConsoleWidth {
    $w = try { [int]$Host.UI.RawUI.WindowSize.Width } catch { 0 }
    if ($w -lt 40) { 100 } else { $w }
}
function Write-VAHeading([string]$Text) {
    $w = [Math]::Min(80, (Get-VAConsoleWidth) - 1)
    $rule = [string][char]0x2500   # box-drawing line; built here so the file's encoding cannot garble it
    Write-Host ''
    Write-Host ($rule * 2 + ' ') -NoNewline -ForegroundColor DarkCyan
    Write-Host $Text -NoNewline -ForegroundColor White
    Write-Host (' ' + ($rule * [Math]::Max(3, $w - $Text.Length - 4))) -ForegroundColor DarkCyan
}
function Write-VAHint([string]$Text) { foreach ($l in (Split-VAConsoleText $Text 2)) { Write-Host $l -ForegroundColor DarkGray } }
function Write-VADone([string]$Text) { Write-Host "  $Text" -ForegroundColor Green }
function Write-VAWarn([string]$Text) { Write-Host "  $Text" -ForegroundColor Yellow }
function Split-VAConsoleText([string]$Text, [int]$Indent = 2) {
    # Word-wraps to the console, every line indented, so text never runs back to the left edge.
    $room = [Math]::Max(20, (Get-VAConsoleWidth) - $Indent - 1)
    $lines = [System.Collections.Generic.List[string]]::new(); $line = ''
    foreach ($word in ($Text -split ' ')) {
        if ($line -and ($line.Length + 1 + $word.Length) -gt $room) { $lines.Add($line); $line = $word }
        else { $line = if ($line) { "$line $word" } else { $word } }
    }
    $lines.Add($line)
    $lines | ForEach-Object { (' ' * $Indent) + $_ }
}
function Write-VAOption([string]$Key, [string]$Text, [string]$Note, [switch]$Current, [int]$Width = 0) {
    <#
    One choice in a list: key in cyan, text (padded to -Width so notes line up), optional dim note. The choice
    that is set now is green and ends in "(current)".
    #>
    Write-Host ('  {0,3}  ' -f $Key) -NoNewline -ForegroundColor Cyan
    $fg = if ($Current) { 'Green' } else { 'Gray' }
    Write-Host $(if ($Note) { $Text.PadRight($Width) } else { $Text }) -NoNewline -ForegroundColor $fg
    if ($Note) { Write-Host "  $Note" -NoNewline -ForegroundColor DarkGray }
    if ($Current) { Write-Host '  (current)' -NoNewline -ForegroundColor Green }
    Write-Host ''
}
function Read-VAInput([string]$Prompt, [string]$Default, [string]$Note, [scriptblock]$Wait) {
    <#
    "  Prompt (note) [default]: " with the default in green; returns the trimmed answer ('' = Enter). -Wait runs
    once the prompt is on screen; when it returns $false nobody is answering, and the result is $null.
    #>
    Write-Host "  $Prompt" -NoNewline
    if ($Note) { Write-Host " ($Note)" -NoNewline -ForegroundColor DarkGray }
    if ("$Default" -ne '') { Write-Host ' [' -NoNewline; Write-Host $Default -NoNewline -ForegroundColor Green; Write-Host ']' -NoNewline }
    Write-Host ': ' -NoNewline
    if ($Wait -and -not (& $Wait)) { Write-Host ''; return $null }
    "$(Read-Host)".Trim()
}

function Write-VASetupMenu {
    <#
    Prints the installer menu: number in cyan, label, value in green. A value too long for the console wraps
    under the value column instead of back to the left edge.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Summary)
    $width = Get-VAConsoleWidth
    $labelWidth = [Math]::Max(12, (@($Summary.Values | ForEach-Object { "$($_.Label)".Length }) | Measure-Object -Maximum).Maximum)
    $indent = 7 + $labelWidth + 2
    $room = [Math]::Max(20, $width - $indent - 1)
    $i = 0
    foreach ($k in $Summary.Keys) {
        $i++
        $lines = [System.Collections.Generic.List[string]]::new(); $line = ''
        foreach ($word in ("$($Summary[$k].Value)" -split ' ')) {
            if ($line -and ($line.Length + 1 + $word.Length) -gt $room) { $lines.Add($line); $line = $word }
            else { $line = if ($line) { "$line $word" } else { $word } }
        }
        $lines.Add($line)
        Write-Host ('  {0,3}  ' -f $i) -NoNewline -ForegroundColor Cyan
        Write-Host ("{0,-$labelWidth}  " -f $Summary[$k].Label) -NoNewline
        Write-Host $lines[0] -ForegroundColor Green
        foreach ($l in @($lines | Select-Object -Skip 1)) { Write-Host ((' ' * $indent) + $l) -ForegroundColor Green }
    }
}
