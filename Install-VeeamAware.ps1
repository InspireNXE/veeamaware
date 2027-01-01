#Requires -Version 7.2
#Requires -RunAsAdministrator
<#
.SYNOPSIS
Configures VeeamAware on a Windows VBR v13 server. Safe to re-run.

.DESCRIPTION
install.ps1 (the one-line bootstrap) runs this for you. Run it by hand from the VeeamAware folder to change
settings later. It:
  1. creates config\config.json from config.example.json the first time and walks you through it:
     notification targets (any number of Discord channels, Teams channels and JSON webhooks), health
     alerts (first alert after, repeat every, back up for), the digest schedule and agent job reports.
     A re-run shows a menu of every setting with its current value; each prompt defaults to what is set,
     so Enter keeps it. Watcher interval, data source, updates and the post-job hook are in the menu too.
  2. limits config\, secrets\, state\, logs\ and plugins\ to SYSTEM and Administrators,
  3. stores a VBR REST credential, only with -UseRest (licensed editions; Community Edition reads data
     through the Veeam PowerShell module and needs no credential),
  4. checks it can read VBR and sends a "connected" message to each target,
  5. registers the "VeeamAware Watch" scheduled task (runs as SYSTEM; it also runs the digests).

An existing config\config.json and secrets\ are kept.

.EXAMPLE
.\Install-VeeamAware.ps1                                  # guided: targets, check, scheduled task
.\Install-VeeamAware.ps1 -Target discord=https://discord.com/api/webhooks/..., teams:ops@warning=https://... -NoPrompt
.\Install-VeeamAware.ps1 -UseRest                         # licensed edition: store a REST API account
.\Install-VeeamAware.ps1 -Channel preview                 # receive preview releases from Update-VeeamAware.ps1
#>
[CmdletBinding()]
param(
    [string[]]$Target,        # type[:name][@severity]=url, repeatable (discord | teams | webhook)
    [string]$WebhookUrl,      # same as -Target discord=<url>
    [switch]$NoPrompt,        # never ask; use parameters and the existing config only
    [switch]$UseRest,
    [pscredential]$RestCredential,
    [ValidateSet('', 'stable', 'preview')][string]$Channel = '',
    [switch]$Update,          # re-run after an update: asks only about new features, no test message
    [switch]$SkipTest,
    [switch]$SkipTasks,
    [switch]$RegisterJobs
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
Import-Module (Join-Path $root 'src\VeeamAware.psm1') -Force
# SYSTEM + Administrators only, before anything is written: config holds webhook URLs, secrets hold tokens and
# the REST credential, and plugins run as SYSTEM, so nobody else may add code there. Doing this first means
# the wizard's files are never readable by Users, even if the installer is aborted part-way.
foreach ($dir in 'config', 'secrets', 'state', 'logs', 'plugins') {
    $path = Join-Path $root $dir
    if (-not (Test-Path $path)) { New-Item -ItemType Directory $path | Out-Null }
    & icacls.exe $path /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE) { Write-VAWarn "icacls failed on $path (exit $LASTEXITCODE)" }
}
$configPath = Join-Path $root 'config\config.json'
$version = Get-VAVersion
Write-Host ''
Write-Host "VeeamAware $version" -NoNewline -ForegroundColor White
Write-Host "  $root" -ForegroundColor DarkGray

# 1. Config -------------------------------------------------------------------------------------------------
$new = -not (Test-Path $configPath)
if ($new) {
    Copy-Item (Join-Path $root 'config\config.example.json') $configPath
    Write-VADone "Created $configPath"
}
$json = Get-Content -Raw $configPath | ConvertFrom-Json
$jsonBefore = $json | ConvertTo-Json -Depth 20
$changed = $false
$targetsChanged = $false
$removedSecrets = @()   # secret files of targets removed in the menu; deleted once the config is saved
$interactive = -not ($NoPrompt -or $Update) -and [Environment]::UserInteractive

# The example's placeholder Discord URL would otherwise count as a (broken) target.
if ((Get-VAProp $json 'discord') -and "$(Get-VAProp $json 'discord.webhookUrl')" -and (Test-VAPlaceholderUrl $json.discord.webhookUrl)) {
    $json.discord.webhookUrl = ''; $changed = $true
}

# Targets from parameters.
# Through "pwsh -File" (the bootstrap) a list arrives as one comma-joined string, so split before each "type=".
$specs = @($Target | Where-Object { $_ } | ForEach-Object { $_ -split '\s*,\s*(?=[a-z]+(?::[\w.-]+)?(?:@[a-z]+)?=)' }) + @(if ($WebhookUrl) { "discord=$WebhookUrl" })
foreach ($s in $specs) {
    $t = ConvertFrom-VATargetSpec $s
    $name = if ($t.Name) { $t.Name } else { Get-VAFreeTargetName $json $t.Type }
    $existing = @(Get-VASetupTargets $json | Where-Object { $_.Name -eq $name -or $_.Url.TrimEnd('/') -eq $t.Url.TrimEnd('/') })
    if ($existing) { Write-VAHint "Target '$($existing[0].Name)' already set up; -Target $($t.Type)=… skipped."; continue }
    $added = Add-VASetupTarget -Json $json -Type $t.Type -Name $name -Url $t.Url -MinSeverity $t.MinSeverity
    Write-VADone "Added $($t.Type) target '$added'."; $changed = $true
}

# Guided setup. A first install walks through the main settings; a re-run shows a menu of everything with the
# current values, and every prompt defaults to what is set now (Enter keeps it). Colours: src\Setup.ps1
# "Installer console style".
$sevShort = @{ info = 'everything'; warning = 'warnings and failures'; critical = 'failures only'; health = 'only server health'; custom = 'set by hand (kinds)' }
function Show-Targets {
    $list = @(Get-VASetupTargets $json)
    if (-not $list) { Write-VAHint 'No notification targets yet.'; return $list }
    for ($i = 0; $i -lt $list.Count; $i++) {
        Write-Host ('  {0,3}  ' -f ($i + 1)) -NoNewline -ForegroundColor Cyan
        Write-Host ('{0,-12} ' -f $list[$i].Name) -NoNewline
        Write-Host ('{0,-8} ' -f $list[$i].Type) -NoNewline -ForegroundColor DarkGray
        Write-Host ('{0,-28} ' -f (Limit-VAText (Format-VAMaskedUrl $list[$i].Url) 28)) -NoNewline -ForegroundColor DarkGray
        Write-Host $sevShort[$list[$i].Scope] -ForegroundColor Green
    }
    return $list
}
function Read-Choice([string]$Prompt, [string[]]$Allowed, [string]$Default, [string]$Note, [scriptblock]$Wait) {
    while ($true) {
        $a = Read-VAInput $Prompt.Trim() $Default $Note -Wait $Wait
        if ($null -eq $a) { return $null }   # only with -Wait: nobody answered
        $Wait = $null                        # somebody is there; no time limit on a second try
        if (-not $a -and $Default) { return $Default }
        if ($Allowed -contains $a.ToLowerInvariant()) { return $a.ToLowerInvariant() }
        Write-VAWarn "Please answer one of: $($Allowed -join ', ')"
    }
}
function Read-YesNo([string]$Prompt, [bool]$Current, [string]$Note) {
    (Read-Choice $Prompt @('y', 'n') $(if ($Current) { 'y' } else { 'n' }) $(if ($Note) { "$Note; y/n" } else { 'y/n' })) -eq 'y'
}
function Read-Number([string]$Prompt, [int]$Current, [int]$Min = 0, [int]$Max = 100000, [string]$Note) {
    while ($true) {
        $a = Read-VAInput $Prompt.Trim() "$Current" $Note
        if (-not $a) { return $Current }
        $n = 0
        if ([int]::TryParse($a, [ref]$n) -and $n -ge $Min -and $n -le $Max) { return $n }
        Write-VAWarn "A whole number from $Min to $Max, please."
    }
}
function Read-Text([string]$Prompt, [string]$Current, [string]$Pattern, [string]$Hint, [string]$Note) {
    while ($true) {
        $a = Read-VAInput $Prompt.Trim() $Current $Note
        if (-not $a) { return $Current }
        if ($a -match $Pattern) { return $a }
        Write-VAWarn $Hint
    }
}
function Read-EmailOptions([string]$SecretName) {
    <# Everything an e-mail target needs, checked against the mail server. $null when cancelled. The password comes back as "secret". #>
    $o = @{}
    $server = Read-Text 'Mail server' '' '^[A-Za-z0-9_](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$|^[0-9A-Fa-f:]+$|^$' 'A server name such as mail.example.com.' 'blank to cancel'
    if (-not $server) { return }
    $o.server = $server
    $is365 = $server -match '(^|\.)(office365\.(com|us)|outlook\.com)$'
    Write-VAOption 1 'STARTTLS, usually port 587' 'or 25 and no username, for a Microsoft 365 connector'
    Write-VAOption 2 'TLS, usually port 465'
    Write-VAOption 3 'No encryption or password, usually port 25' "a relay that trusts this server's IP address"
    $o.security = @('starttls', 'tls', 'none')[[int](Read-Choice 'Connection' @('1', '2', '3') '1') - 1]
    $o.port = Read-Number 'Port' ((Get-VAEmailSettings $o).Port) 1 65535
    $password = ''; $secure = $null
    if ($is365) { Write-VAHint "No username: Microsoft 365 no longer takes passwords here, so this works only with a connector for this server's IP address." }
    elseif ($o.security -ne 'none') {
        Write-VAHint 'Best is an account used only for these mails: an administrator of this server could recover its password.'
        $user = Read-VAInput 'Username' '' 'blank for none'
        if ($user) {
            $o.username = $user
            Write-Host '  Password: ' -NoNewline
            $secure = Read-Host -AsSecureString
            if (-not $secure.Length) { Write-VAWarn 'No password, so this target was not added.'; return }
            $password = [pscredential]::new('x', $secure).GetNetworkCredential().Password
        }
    }
    $suggest = if (Test-VAEmailAddress $o['username']) { $o.username } else { '' }
    while (-not $o['from']) {
        $a = Read-VAInput 'From' $suggest; if (-not $a) { $a = $suggest }
        if (Test-VAEmailAddress $a) { $o.from = $a } else { Write-VAWarn 'An e-mail address, please (without accents or umlauts).' }
    }
    $o.to = @(Read-MailTo)
    while ($true) {
        Write-VAHint 'Checking the mail server…'
        try { Close-VASmtp (Connect-VASmtp -Settings (Get-VAEmailSettings $o) -Password $password) -Quit; Write-VADone "Connected$(if ($password) { ' and signed in' })."; break }
        catch {
            Write-VAWarn $_.Exception.Message
            $sha = $_.Exception.Data['CertSha256']
            if ($sha -and -not $o['certificateSha256']) {
                Write-VAHint 'Normal for a self-signed certificate or an internal server name.'
                Write-VAOption 1 'Trust only this certificate' 'compare the fingerprint with the server first; needs updating when it is renewed'
                Write-VAOption 2 'Accept any certificate' 'survives renewals, but someone on the network could pose as the server and read the password'
                Write-VAOption 3 'Neither'
                $c = Read-Choice 'Certificate' @('1', '2', '3') '3'
                if ($c -eq '1') { $o.certificateSha256 = $sha; continue }
                if ($c -eq '2') { $o.allowUntrustedCertificate = $true; continue }
            }
            if ($_.Exception.Data['SignIn'] -and (Read-YesNo 'Type the username and password again' $true)) {
                $user = Read-VAInput 'Username' $o.username; if ($user) { $o.username = $user }
                Write-Host '  Password: ' -NoNewline
                $again = Read-Host -AsSecureString
                if ($again.Length) { $secure = $again; $password = [pscredential]::new('x', $secure).GetNetworkCredential().Password }
                continue
            }
            if (Read-YesNo 'Save it anyway' $false 'n = cancel') { break }
            return
        }
    }
    if ($secure) { $o.passwordFile = "secrets\$SecretName-password.json"; $o.secret = $secure }
    return $o
}
function Read-MailTo {
    while ($true) {
        $to = @((Read-VAInput 'To' '' 'several: separate with commas') -split '[\s,;]+' | Where-Object { $_ })
        $bad = @($to | Where-Object { -not (Test-VAEmailAddress $_) })
        if ($to -and -not $bad) { return $to }
        Write-VAWarn $(if ($bad) { "Not an e-mail address: $($bad -join ', ')" } else { 'At least one address, please.' })
    }
}
function Read-M365Options([string]$SecretName) {
    <# Everything an m365 target needs, checked by signing in. $null when cancelled. A client secret comes back as "secret". #>
    $guid = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
    $o = @{}
    $tenant = Read-Text 'Directory (tenant) ID' '' "$guid|^$" "The ID from the app registration's Overview page." 'blank to cancel'
    if (-not $tenant) { return }
    $o.tenantId = $tenant
    while (-not $o['clientId']) { $o.clientId = Read-Text 'Application (client) ID' '' "$guid|^$" "The ID from the app registration's Overview page." }
    while (-not $o['from']) { $a = Read-VAInput 'From' '' 'the mailbox to send from'; if (Test-VAEmailAddress $a) { $o.from = $a } else { Write-VAWarn 'An e-mail address, please.' } }
    $o.to = @(Read-MailTo)
    Write-VAOption 1 'Make a certificate now' 'recommended: its key cannot be copied off this server'
    Write-VAOption 2 'Use a certificate that is already in LocalMachine\My'
    Write-VAOption 3 'Use a client secret'
    $how = Read-Choice 'Sign in with' @('1', '2', '3') '1'
    $made = $null; $cer = $null; $probe = $null; $keep = $false
    try {
        if ($how -eq '1') {
            $cert = New-SelfSignedCertificate -Subject 'CN=VeeamAware mail' -CertStoreLocation 'Cert:\LocalMachine\My' -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 `
                -KeyUsage DigitalSignature -HashAlgorithm SHA256 -NotAfter (Get-Date).AddYears(2)
            $made = "$($cert.Thumbprint)"; $o.certificateThumbprint = $made
            $cer = Resolve-VAPath "config\m365-$($made.Substring(0, 8)).cer"
            [System.IO.File]::WriteAllBytes($cer, (Get-Item -LiteralPath "Cert:\LocalMachine\My\$made").RawData)
            Write-VADone "Certificate made, valid for two years. Its public part: $cer"
            Write-VAHint 'Upload that file in Microsoft Entra: App registrations → your app → Certificates & secrets → Certificates → Upload certificate.'
            $null = Read-VAInput 'Press Enter once it is uploaded' ''
        }
        elseif ($how -eq '2') {
            while (-not $o['certificateThumbprint']) {
                $t = (Read-VAInput 'Thumbprint' '' 'blank to cancel') -replace '[^0-9A-Fa-f]', ''
                if (-not $t) { return }
                try { $null = Get-VAM365Certificate $t; $o.certificateThumbprint = $t } catch { Write-VAWarn $_.Exception.Message }
            }
        }
        else {
            Write-VAHint 'The secret is encrypted on this server. Note when it expires: mail stops that day, and VeeamAware cannot see the date.'
            Write-Host '  Client secret (its value, not its ID): ' -NoNewline
            $o.secret = Read-Host -AsSecureString
            if (-not $o.secret.Length) { Write-VAWarn 'No secret, so this target was not added.'; return }
            # A copy to sign in with now; the real file is written once the target is added.
            $probe = Resolve-VAPath "secrets\$SecretName-check.json"
            Save-VASecret -Secret $o.secret -Path $probe
            $o.secretFile = $probe
        }
        while ($true) {
            Write-VAHint 'Signing in to Microsoft 365…'
            try { $null = Get-VAM365Token -Settings (Get-VAM365Settings $o) -Fresh; Write-VADone 'Signed in. Whether it may send from the mailbox shows with the test message.'; break }
            catch { Write-VAWarn $_.Exception.Message }
            $c = Read-Choice 'Try again' @('y', 'n', 's') 'y' 'a new certificate can take a minute; y/n, s = save it anyway'
            if ($c -eq 's') { break }
            if ($c -eq 'n') { return }
        }
        $keep = $true
    }
    finally {
        if ($probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
        if ($made -and -not $keep) { Remove-Item -LiteralPath "Cert:\LocalMachine\My\$made" -DeleteKey -ErrorAction SilentlyContinue   # -DeleteKey: the key stays on disk otherwise
            if ($cer) { Remove-Item -LiteralPath $cer -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath "Cert:\LocalMachine\My\$made") { Write-VAWarn "The new certificate $made could not be removed; delete it from the computer's Personal store." }
            else {            Write-VAHint 'The new certificate was removed again.' } }
    }
    if ($o['secret']) { $o.secretFile = "secrets\$SecretName-secret.json" }
    return $o
}
function Read-Scope([string]$Current, [switch]$Existing) {
    <# What a target gets: a key of Get-VASetupSeverities. -Existing marks the choice that is set now. #>
    $sevs = @((Get-VASetupSeverities).Keys)
    for ($i = 0; $i -lt $sevs.Count; $i++) { Write-VAOption ($i + 1) (Get-VASetupSeverities)[$sevs[$i]] -Current:($Existing -and $sevs[$i] -eq $Current) }
    $sevs[[int](Read-Choice 'Send' @(1..$sevs.Count | ForEach-Object { "$_" }) "$([Math]::Max(0, $sevs.IndexOf($Current)) + 1)") - 1]
}
function Read-NewTarget {
    $types = @((Get-VASetupTypes).Keys)
    Write-Host ''
    for ($i = 0; $i -lt $types.Count; $i++) { Write-VAOption ($i + 1) (Get-VASetupTypes)[$types[$i]].Label }
    $type = $types[[int](Read-Choice 'Type' @(1..$types.Count | ForEach-Object { "$_" }) '1') - 1]
    $spec = (Get-VASetupTypes)[$type]
    Write-VAHint $spec.Hint
    $options = @{}
    if ($type -eq 'email') {
        $options = Read-EmailOptions "email-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        if (-not $options) { return }
        $url = "smtp://$($options.server):$($options.port)"
    }
    elseif ($type -eq 'm365') {
        $options = Read-M365Options "m365-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        if (-not $options) { return }
        $url = "m365://$($options.from)"
    }
    else { while ($true) {
        $url = Read-VAInput 'URL' '' 'blank to cancel'
        if (-not $url) { return }
        $problem = Test-VASetupTarget -Json $json -Type $type -Name (Get-VAFreeTargetName $json $type) -Url $url
        if (-not $problem) { break }
        Write-VAWarn $problem
    } }
    $default = Get-VAFreeTargetName $json $type
    Write-VAHint "The label is how rules and digests refer to this target. It isn't shown in the channel."
    while ($true) {
        $name = Read-VAInput 'Label' $default; if (-not $name) { $name = $default }
        $problem = Test-VASetupTarget -Json $json -Type $type -Name $name -Url $url
        if (-not $problem) { break }
        Write-VAWarn $problem
    }
    if ($type -eq 'discord') {
        while ($true) {
            $as = Read-VAInput 'Posts as' 'VeeamAware' 'the name shown on messages'; if (-not $as) { $as = 'VeeamAware' }
            $problem = Test-VASetupDiscordName $as
            if (-not $problem) { break }
            Write-VAWarn $problem
        }
        $options.username = $as
    }
    Write-Host ''
    $sev = Read-Scope $(if ($type -in 'email', 'm365') { 'warning' } else { 'info' })   # a mail per good job gets ignored
    if ($type -eq 'webhook') {
        foreach ($s in @(@{ Key = 'tokenFile'; Prompt = 'Bearer token'; File = "$name-token.json" }, @{ Key = 'signingSecretFile'; Prompt = 'HMAC signing secret'; File = "$name-hmac.json" })) {
            Write-Host "  $($s.Prompt)" -NoNewline; Write-Host ' (blank for none)' -NoNewline -ForegroundColor DarkGray; Write-Host ': ' -NoNewline
            $secret = Read-Host -AsSecureString
            if ($secret.Length) {
                Save-VASecret -Secret $secret -Path (Resolve-VAPath "secrets\$($s.File)")
                $options[$s.Key] = "secrets\$($s.File)"
            }
        }
    }
    # Saved only now, so that stopping at an earlier question leaves no password file behind.
    if ($options['secret']) {
        $file = if ($type -eq 'm365') { $options.secretFile } else { $options.passwordFile }
        Save-VASecret -Secret $options.secret -Path (Resolve-VAPath $file); $options.Remove('secret')
    }
    $added = Add-VASetupTarget -Json $json -Type $type -Name $name -Url $url -MinSeverity $sev -Options $options
    Write-VADone "Added '$added'."
    if ($type -eq 'discord') { Edit-Mentions $added }
    return $added
}

function Edit-Mentions([string]$Name) {
    <# Who a Discord target pings on failures and security alerts (malware, analyzer, four-eyes). #>
    Write-VAHint 'Discord only notifies loudly when someone is mentioned. Paste a role (<@&id>), a user (<@id>), @here or @everyone; several are fine. Get an id with Developer Mode on: right-click the role or user → Copy ID. "-" clears.'
    foreach ($k in @(@{ Kind = 'Failure'; Prompt = 'Ping on failures' }, @{ Kind = 'Security'; Prompt = 'Ping on security alerts' })) {
        $cur = (Get-VASetupMentions -Json $json -Name $Name -Kind $k.Kind) -join ' '
        while ($true) {
            $a = Read-VAInput $k.Prompt $cur 'blank = keep'
            if (-not $a) { $a = $cur }
            if ($a -eq '-') { $a = '' }
            if (Test-VAMentionText $a) { break }
            Write-VAWarn 'Use <@123…> for a user, <@&123…> for a role, @here or @everyone.'
        }
        Set-VASetupMentions -Json $json -Name $Name -Kinds $k.Kind -Mentions @($a -split '[\s,]+' | Where-Object { $_ })
    }
}

function Edit-Targets {
    Write-VAHeading 'Notification targets'
    Write-VAHint 'Where alerts and digests go: Discord channels, Teams channels, e-mail, JSON webhooks.'
    while ($true) {
        Write-Host ''
        $list = @(Show-Targets)
        Write-Host ''
        if (-not $list) { $choice = Read-Choice 'Add a target now' @('y', 'n') 'y' 'n = set up later; y/n' }
        else {
            $discords = @($list | Where-Object Type -eq 'discord')
            Write-VAOption 'a' 'add another'
            Write-VAOption 'w' 'change what one gets'
            Write-VAOption 'r' 'remove one'
            if ($discords) { Write-VAOption 'm' 'who a Discord target pings' }
            Write-VAOption 'd' 'done'
            $choice = Read-Choice 'Choice' (@('a', 'w', 'r', 'd') + @(if ($discords) { 'm' })) 'd'
        }
        if ($choice -in 'n', 'd') { return }
        if ($choice -in 'y', 'a') { Read-NewTarget | Out-Null; continue }
        if ($choice -eq 'm') {
            $pick = if ($discords.Count -eq 1) { $discords[0].Name } else {
                $n = Read-Choice 'Which number' @(1..$list.Count | Where-Object { $list[$_ - 1].Type -eq 'discord' } | ForEach-Object { "$_" }) ''
                $list[[int]$n - 1].Name
            }
            Edit-Mentions $pick; continue
        }
        if ($choice -eq 'w') {
            $i = if ($list.Count -eq 1) { 0 } else { [int](Read-Choice 'Which number' @(1..$list.Count | ForEach-Object { "$_" }) '') - 1 }
            if ($list[$i].Scope -eq 'custom') {
                Write-VAHint "'$($list[$i].Name)' has its own list of kinds in config.json; a choice here replaces it."
                if (-not (Read-YesNo 'Replace it' $false)) { continue }
            }
            $scope = Read-Scope $(if ($list[$i].Scope -eq 'custom') { $list[$i].MinSeverity } else { $list[$i].Scope }) -Existing:($list[$i].Scope -ne 'custom')
            if ($scope -ne $list[$i].Scope) { Set-VASetupScope -Json $json -Name $list[$i].Name -Scope $scope; Write-VADone "'$($list[$i].Name)' now gets: $($sevShort[$scope])." }
            continue
        }
        $n = Read-Choice 'Remove which number' @(1..$list.Count | ForEach-Object { "$_" }) ''
        $script:removedSecrets += @(Get-VASetupSecretFiles $json -Name $list[[int]$n - 1].Name)
        Remove-VASetupTarget -Json $json -Name $list[[int]$n - 1].Name
        Write-VADone "Removed '$($list[[int]$n - 1].Name)'."
    }
}

function Wait-FirstKey([int]$Seconds) {
    # $false when nobody starts typing in time. The key stays in the buffer for the prompt that follows.
    # Keys pressed earlier, while the update was running, must not answer it unseen.
    while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while (-not [Console]::KeyAvailable) { if ([datetime]::UtcNow -ge $until) { return $false }; Start-Sleep -Milliseconds 200 }
    $true
}
function Read-Feature($Feature, [int]$WaitSeconds = 0) {
    # One question from src\Setup.ps1, "VASetupFeatures". The answer is always written, so it is asked once.
    # With -WaitSeconds it gives up when nobody answers, and returns $false.
    Write-VAHint $Feature.Hint
    $keys = @($Feature.Options.Keys)
    $current = "$(Get-VASetupValue $json $Feature.Path)"
    $width = ($keys | ForEach-Object { $Feature.Options[$_].Length } | Measure-Object -Maximum).Maximum
    for ($i = 0; $i -lt $keys.Count; $i++) { Write-VAOption ($i + 1) $Feature.Options[$keys[$i]] -Width $width -Current:($keys[$i] -eq $current) }
    $wait = $null
    if ($WaitSeconds) {
        Write-VAHint "With no answer in $([Math]::Round($WaitSeconds / 60)) minutes, the update finishes without one."
        $wait = { Wait-FirstKey $WaitSeconds }
    }
    $pick = Read-Choice -Wait $wait $Feature.Prompt @(1..$keys.Count | ForEach-Object { "$_" }) "$([Math]::Max(0, $keys.IndexOf($current)) + 1)" 'number'
    if ($null -eq $pick) { return $false }
    Set-VASetupValue $json $Feature.Path $keys[[int]$pick - 1]
    if ($WaitSeconds) { $true }
}
function Edit-NewFeatures([object[]]$Features) {
    Write-VAHeading "New in VeeamAware"
    foreach ($f in $Features) { Write-Host ''; Write-Host "  $($f.Title)" -ForegroundColor White; Read-Feature $f }
}

function Edit-Health {
    Write-VAHeading 'Health alerts'
    Write-VAHint 'Veeam services stopped, jobs that appear stuck, the watcher failing. They pause while Veeam upgrades and during maintenance mode (Set-VeeamAwareMaintenance.ps1).'
    Write-Host ''
    $h = Get-VASetupValue $json 'watch.health'
    $on = Read-YesNo 'Send health alerts' ([bool](Get-VAProp $h 'enabled' $true))
    Set-VASetupValue $json 'watch.health.enabled' $on
    if (-not $on) { return }
    $tm = Get-VAHealthTiming $h 'services'
    $first = Read-Number 'First alert after a service stops' ([int]$tm.FirstAlertAfter) 1 1440 'minutes; hides restarts'
    $repeat = Read-Number 'Repeat while still down, every' ([int]$tm.RepeatEvery) 0 10080 'minutes; 0 = once'
    $back = Read-Number 'Say "running again" once up for' ([int]$tm.BackUpFor) 0 1440 'minutes; 0 = right away'
    Set-VASetupValue $json 'watch.health.firstAlertAfterMinutes' $first
    Set-VASetupValue $json 'watch.health.repeatEveryMinutes' $repeat
    Set-VASetupValue $json 'watch.health.backUpForMinutes' $back
    # Per-check values would quietly override the answers above; the menu sets them for every check.
    foreach ($check in 'services', 'sessions', 'watcher') {
        $o = Get-VAProp $json "watch.health.$check"
        if ($o) { foreach ($k in 'graceMinutes', 'firstAlertAfterMinutes', 'repeatEveryMinutes', 'backUpForMinutes') { if ($o.PSObject.Properties[$k]) { $o.PSObject.Properties.Remove($k) } } }
    }
    Write-Host ''
    Read-Feature (Get-VASetupFeature 'watch.health.services.autoStart.mode')
    Write-Host ''
    $stuck = Read-YesNo 'Alert on jobs that appear stuck' ([bool](Get-VAProp $h 'sessions.enabled' $true)) '3x usual run time, or no progress for 4 h'
    Set-VASetupValue $json 'watch.health.sessions.enabled' $stuck
    $after = Read-Number 'Alert when the watcher fails' ([int](Get-VAProp $h 'watcher.failureAlertAfter' 3)) 0 100 'runs in a row; 0 = never'
    Set-VASetupValue $json 'watch.health.watcher.failureAlertAfter' $after
}

function Edit-Storage {
    Write-VAHeading 'Repository space'
    Write-VAHint 'Alerts when a backup repository runs low on free space, goes offline, or recovers. The levels are a percentage of each repository''s capacity and apply to every repository.'
    Write-Host ''
    $r = Get-VASetupValue $json 'watch.repositories'
    $on = Read-YesNo 'Send repository alerts' ([bool](Get-VAProp $r 'enabled' $true))
    Set-VASetupValue $json 'watch.repositories.enabled' $on
    if (-not $on) { return }
    $warn = Read-Number 'Warn when free space is at or below' ([int](Get-VAProp $r 'warnPercentFree' 15)) 1 99 '% free'
    $crit = Read-Number 'Critical at or below' ([int][Math]::Min([double](Get-VAProp $r 'criticalPercentFree' 5), $warn)) 0 $warn "% free; at most $warn"
    Set-VASetupValue $json 'watch.repositories.warnPercentFree' $warn
    Set-VASetupValue $json 'watch.repositories.criticalPercentFree' $crit
}

function Edit-Digest {
    $d = Get-VASetupDigest $json
    Write-VAHeading "Digest '$($d.name)'"
    Write-VAHint "Every job's recent runs, what needs attention, storage and security in one message."
    Write-Host ''
    $on = Read-YesNo "Send the '$($d.name)' digest" ([bool](Get-VAProp $d 'enabled' $true))
    $d | Add-Member enabled $on -Force
    if (-not $on) { return }
    if (-not (Get-VAProp $d 'schedule')) { $d | Add-Member schedule ([pscustomobject]@{}) -Force }
    $every = Read-Choice 'How often' @('d', 'w') $(if ("$(Get-VAProp $d 'schedule.every' 'day')" -eq 'week') { 'w' } else { 'd' }) 'd = daily, w = weekly'
    $d.schedule | Add-Member every $(if ($every -eq 'w') { 'week' } else { 'day' }) -Force
    if ($every -eq 'w') {
        $days = @([System.Enum]::GetNames([System.DayOfWeek]))
        $day = Read-Text 'On which day' "$(Get-VAProp $d 'schedule.day' 'Monday')" "^(?i)($($days -join '|'))$" "One of: $($days -join ', ')"
        $d.schedule | Add-Member day ((Get-Culture).TextInfo.ToTitleCase($day.ToLowerInvariant())) -Force
    }
    $at = Read-Text 'At' "$(Get-VAProp $d 'schedule.at' '08:00')" '^([01]\d|2[0-3]):[0-5]\d$' 'Use 24-hour HH:mm, e.g. 08:00' 'HH:mm, server time'
    $d.schedule | Add-Member at $at -Force

    # Which targets get it (only worth asking with more than one). Targets for server health only take no digests.
    $list = @(Get-VASetupTargets $json | Where-Object Scope -ne 'health')
    if (-not $list -and @(Get-VASetupTargets $json)) { Write-VAWarn 'Every target gets only server health, so nobody receives this digest. Change that under Targets (w).' }
    if ($list.Count -gt 1) {
        $names = @($list | ForEach-Object Name)
        $cur = @(Get-VAProp $d 'targets' @('*'))
        Write-Host ''
        for ($i = 0; $i -lt $list.Count; $i++) {
            Write-VAOption ($i + 1) "$($list[$i].Name) ($($list[$i].Type))" -Current:($cur -contains '*' -or $cur -contains $list[$i].Name)
        }
        $default = if ($cur -contains '*') { 'all' } else { (@(for ($i = 0; $i -lt $list.Count; $i++) { if ($cur -contains $names[$i]) { $i + 1 } })) -join ',' }
        if (-not $default) { $default = 'all' }   # it only named targets that no longer exist
        while ($true) {
            $a = Read-VAInput 'Send it to' $default 'numbers like 1,3, or all'
            if (-not $a) { $a = $default }
            if ($a -eq 'all') { Set-VASetupDigestTargets -Digest $d; break }
            $nums = @($a -split '[\s,]+' | Where-Object { $_ })
            if ($nums.Count -and -not @($nums | Where-Object { $_ -notmatch '^\d+$' -or [int]$_ -lt 1 -or [int]$_ -gt $list.Count }).Count) {
                Set-VASetupDigestTargets -Digest $d -Names @($nums | ForEach-Object { $names[[int]$_ - 1] }) -All $names; break
            }
            Write-VAWarn "Numbers from 1 to $($list.Count), separated by commas, or all."
        }
    }
}

function Edit-Agents {
    Write-VAHeading 'Agent job reports'
    Write-VAHint 'Veeam Agent jobs back up workstations and servers, often many times a day. How should their results arrive?'
    Write-Host ''
    $modes = @((Get-VAAgentModes).Keys)
    $cur = Get-VASetupAgentMode $json
    for ($i = 0; $i -lt $modes.Count; $i++) { Write-VAOption ($i + 1) (Get-VAAgentModes)[$modes[$i]].Label -Current:($modes[$i] -eq $cur) }
    $default = if ($cur -and $modes -contains $cur) { "$($modes.IndexOf($cur) + 1)" } elseif ($cur) { '' } else { '1' }
    if ($cur -eq 'custom') { Write-VAHint 'Your routing rule for agents is custom; Enter keeps it.' }
    $a = Read-VAInput 'Choice' $default
    if (-not $a) { $a = $default }
    if ($a -match '^\d+$' -and [int]$a -ge 1 -and [int]$a -le $modes.Count) { Set-VASetupAgentMode $json $modes[[int]$a - 1] }
}

function Edit-Watch {
    Write-VAHeading 'Watcher'
    Write-VAHint 'The scheduled task that finds agent sessions, malware, repository and health problems and sends the digests.'
    Write-Host ''
    $n = Read-Number 'Run every' ([int](Get-VASetupValue $json 'watch.intervalMinutes' 5)) 1 60 'minutes'
    Set-VASetupValue $json 'watch.intervalMinutes' $n
}

function Edit-Source {
    Write-VAHeading 'Data source'
    Write-Host ''
    $keys = 'auto', 'powershell', 'rest'
    $cur = "$(Get-VASetupValue $json 'vbr.dataSource' 'auto')"
    Write-VAOption 1 'auto' 'REST when an account is stored, else PowerShell' -Current:($cur -eq 'auto') -Width 10
    Write-VAOption 2 'powershell' 'the Veeam PowerShell module (Community Edition)' -Current:($cur -eq 'powershell') -Width 10
    Write-VAOption 3 'rest' 'the REST API with a stored VBR account (licensed)' -Current:($cur -eq 'rest') -Width 10
    $c = Read-Choice 'Choice' @('1', '2', '3') "$([Math]::Max(0, $keys.IndexOf($cur)) + 1)"
    $src = $keys[[int]$c - 1]
    Set-VASetupValue $json 'vbr.dataSource' $src
    if ($src -ne 'powershell' -and -not (Test-Path (Resolve-VAPath "$(Get-VASetupValue $json 'vbr.credentialFile' 'secrets\vbr-credential.json')"))) {
        if ($src -eq 'rest' -or (Read-YesNo 'Store a VBR account for the REST API now' $false)) { $script:UseRest = $true }
    }
}

function Edit-Updates {
    Write-VAHeading 'Updates'
    Write-VAHint 'Update-VeeamAware.ps1 installs new releases; the digest can mention them.'
    Write-Host ''
    $ch = Read-Choice 'Channel' @('stable', 'preview') "$(Get-VASetupValue $json 'update.channel' 'stable')" 'stable = full releases, preview = pre-releases too'
    Set-VASetupValue $json 'update.channel' $ch
    Set-VASetupValue $json 'update.notify' (Read-YesNo 'Mention new releases in the digest' ([bool](Get-VASetupValue $json 'update.notify' $true)))
}

function Edit-Hooks {
    Write-VAHeading 'Post-job hook'
    Write-VAHint 'Sends a job''s report the moment it ends. Without it the watcher reports finished jobs within a few minutes.'
    $reg = Join-Path $root 'Register-VeeamAwareJob.ps1'
    Write-VAHint 'Reading your jobs from VBR…'
    try {
        & $reg
        Write-Host ''
        Write-VAOption 'a' 'attach the hook to the pending jobs'
        Write-VAOption 'o' 'attach it everywhere, replacing other post-job scripts (they are saved, and removing the hook restores them)'
        Write-VAOption 'r' 'remove it from every job'
        Write-VAOption 'n' 'leave as is'
        $c = Read-Choice 'Choice' @('a', 'o', 'r', 'n') 'n'
        if ($c -eq 'a') { & $reg -Apply }
        elseif ($c -eq 'o') { & $reg -Apply -Overwrite }
        elseif ($c -eq 'r') { & $reg -Remove -Apply }
    }
    catch { Write-VAWarn "Post-job hook: $($_.Exception.Message)" }
}

if ($interactive) {
    $targetsBefore = (@(Get-VASetupTargets $json) | ForEach-Object { "$($_.Name)=$($_.Url)" }) -join ';'
    if ($new) {
        Edit-Targets; Edit-Health; Edit-Storage; Edit-Digest; Edit-Agents
        Write-Host ''
        Write-VAHint 'Watcher interval, data source and updates use their defaults. Run .\Install-VeeamAware.ps1 again to change any setting.'
    }
    else {
        $features = @(Get-VANewFeatures $json)
        if ($features) { Edit-NewFeatures $features }
        $edit = [ordered]@{ targets = { Edit-Targets }; health = { Edit-Health }; storage = { Edit-Storage }; digest = { Edit-Digest }; agents = { Edit-Agents }
            watch = { Edit-Watch }; source = { Edit-Source }; updates = { Edit-Updates }; hooks = { Edit-Hooks } }
        while ($true) {
            $summary = Get-VASetupSummary $json
            $keys = @($summary.Keys)
            Write-VAHeading 'Settings'
            Write-Host ''
            Write-VASetupMenu $summary
            Write-Host ''
            $a = Read-VAInput 'Change which' '' 'number, or Enter to save and finish'
            if (-not $a) { break }
            if ($a -match '^\d+$' -and [int]$a -ge 1 -and [int]$a -le $keys.Count) { & $edit[$keys[[int]$a - 1]] }
            else { Write-VAWarn "A number from 1 to $($keys.Count), or Enter." }
        }
    }
    $targetsChanged = $targetsBefore -ne ((@(Get-VASetupTargets $json) | ForEach-Object { "$($_.Name)=$($_.Url)" }) -join ';')
}
if ($Channel) {
    if (-not $json.PSObject.Properties['update']) { $json | Add-Member update ([pscustomobject]@{}) }
    if ("$(Get-VAProp $json 'update.channel' 'stable')" -ne $Channel -or $new) {
        $json.update | Add-Member channel $Channel -Force
        $changed = $true
    }
}
if ($UseRest -and "$(Get-VAProp $json 'vbr.dataSource' 'auto')" -eq 'powershell') {
    $json.vbr.dataSource = 'auto'; $changed = $true
}
Write-VAHeading 'Finishing'
$jsonAfter = $json | ConvertTo-Json -Depth 20
if ($changed -or $jsonAfter -ne $jsonBefore) {
    $jsonAfter | Set-Content $configPath -Encoding utf8NoBOM
    Write-VADone "Saved $configPath"
}
else { Write-VAHint 'Settings unchanged.' }
# Also when nothing changed in the end: a target added and removed again leaves its secret behind.
foreach ($f in @(Remove-VASetupOrphanSecrets -Json $json -Candidates $removedSecrets)) {
    Write-VADone "Deleted $([IO.Path]::GetRelativePath($root, $f)); no target uses it any more."
}
$config = Get-VAConfig -Path $configPath -AllowNoTargets
foreach ($m in @(Get-VAConfigMigrations)) { Write-VAHint "Config: $m" }
foreach ($w in @(Get-VAConfigWarnings)) { Write-VAWarn "Config: $w" }

# 2. Folders and permissions --------------------------------------------------------------------------------
# The whole folder: the watcher runs this code as SYSTEM, and a folder under C:\ is writable by any user by
# default. SYSTEM and Administrators full, Users read; Administrators own it. Then reset what's under it (except
# the folders below, which get their own) so everything inherits that. Ownership goes to Administrators all the
# way down: whoever owns a file can change its permissions back, so a file someone planted on an install from
# before 0.1.2 would keep its owner's access. A git checkout's .git folder is left alone.
& icacls.exe $root /setowner '*S-1-5-32-544' /C /Q | Out-Null
foreach ($item in @(Get-ChildItem -LiteralPath $root -Force | Where-Object { $_.Name -ne '.git' })) {
    & icacls.exe $item.FullName /setowner '*S-1-5-32-544' /T /C /Q | Out-Null
}
& icacls.exe $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /C /Q | Out-Null
if ($LASTEXITCODE) { Write-VAWarn "icacls failed on $root (exit $LASTEXITCODE). Any user may be able to change VeeamAware's code." }
foreach ($item in @(Get-ChildItem -LiteralPath $root -Force | Where-Object { $_.Name -notin 'config', 'secrets', 'state', 'logs', 'plugins', '.git' })) {
    & icacls.exe $item.FullName /reset /T /C /Q | Out-Null
}

# 3. REST credential (licensed editions only) ---------------------------------------------------------------
$credPath = Resolve-VAPath $config.vbr.credentialFile
if ($UseRest -or $RestCredential) {
    if (-not $RestCredential) {
        Write-VAHint 'VBR account for the REST API. A dedicated account with the "Veeam Backup Viewer" role covers job reports; malware and analyzer events may need more (see docs\configuration.md, "Data sources").'
        $RestCredential = Get-Credential -Message 'VBR REST API account (DOMAIN\user or .\user)'
    }
    Save-VACredential -Credential $RestCredential -Path $credPath
    Write-VADone "Saved the encrypted REST credential to $credPath"
}

# 4. Check ------------------------------------------------------------------------------------------------
if ($interactive -and -not $new -and -not $SkipTest) {
    $SkipTest = -not (Read-YesNo 'Check VBR access and send a test message' $targetsChanged 'to each target')
}
if (-not $SkipTest -and -not $Update) {
    $connArgs = @{ Config = $config }; if ($RestCredential) { $connArgs.Credential = $RestCredential }
    Write-VAHint 'Checking that VeeamAware can read VBR. Loading Veeam''s PowerShell module can take a minute or two…'
    Connect-VASource @connArgs
    try {
        $sourceText = Get-VASourceDescription
        $recent = @(Test-VARestOptional -What 'recent sessions' { Get-VASessions -EndedAfter ([datetimeoffset]::UtcNow.AddDays(-1)) }) | Where-Object { $_ }
    }
    finally { Disconnect-VASource }
    Write-VADone "Reading VBR through $sourceText. $($recent.Count) session(s) in the last 24 hours."
    if (@(Get-VATargets $config).Count) { & (Join-Path $root 'Test-VeeamAwareTarget.ps1') -ConfigPath $configPath -SourceText $sourceText -NoPrompt:(-not $interactive) }
    else { Write-VAWarn 'No targets configured yet: run .\Install-VeeamAware.ps1 again and add one, then .\Test-VeeamAwareTarget.ps1.' }
}

# 5. Scheduled task -----------------------------------------------------------------------------------------
if (-not $SkipTasks) {
    Write-VAHint 'Setting up the scheduled task…'
    $pwsh = Join-Path $PSHOME 'pwsh.exe'
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    # A UPS can present itself as a battery; the watcher must still start and keep running on it.
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -StartWhenAvailable `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $action = New-ScheduledTaskAction -Execute $pwsh -WorkingDirectory $root `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $root 'Invoke-VeeamAwareWatch.ps1')`""
    $minutes = [Math]::Max(1, [int](Get-VAProp $config 'watch.intervalMinutes' 5))
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes $minutes)
    # An update keeps a task that was switched off on purpose switched off. install.ps1 pauses it while it copies
    # and says so in VEEAMAWARE_WATCH_PAUSED; that pause is undone here.
    $existing = Get-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Watch' -ErrorAction SilentlyContinue
    $keepOff = $Update -and $existing -and "$($existing.State)" -eq 'Disabled' -and -not $env:VEEAMAWARE_WATCH_PAUSED
    Register-ScheduledTask -TaskName 'VeeamAware Watch' -TaskPath '\VeeamAware\' -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
    if ($keepOff) {
        Disable-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Watch' | Out-Null
        Write-VAWarn 'The "VeeamAware Watch" task was switched off before this update and stays off. Enable it in Task Scheduler to turn monitoring back on.'
    }
    else { Enable-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Watch' | Out-Null }
    Write-VADone "Scheduled task \VeeamAware\VeeamAware Watch: every $minutes min (also sends the digests)."

    # Pre-release builds had a separate digest task; the watcher runs digests now, so the old task would send them twice.
    if (Get-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Digest' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Digest' -Confirm:$false
        Write-VADone 'Removed the old "VeeamAware Digest" task (the watcher sends digests now).'
    }
    # First pass records existing malware events and analyzer results as a baseline instead of posting them.
    if (-not $keepOff) { Start-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Watch' -ErrorAction SilentlyContinue }
}
elseif ($env:VEEAMAWARE_WATCH_PAUSED -eq '1') {
    # install.ps1 paused the watcher for the copy; with -SkipTasks nothing above turns it back on.
    if (Get-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Watch' -ErrorAction SilentlyContinue) {
        Enable-ScheduledTask -TaskPath '\VeeamAware\' -TaskName 'VeeamAware Watch' | Out-Null
    }
}

# 6. Jobs ---------------------------------------------------------------------------------------------------
if ($RegisterJobs) { & (Join-Path $root 'Register-VeeamAwareJob.ps1') }
elseif ($interactive -and $new) {
    Write-Host ''
    if (Read-YesNo 'Attach the post-job hook to your jobs now' $true 'reports arrive the moment a job ends; shows the list first') { Edit-Hooks }
    else { Write-VAHint 'Later: .\Install-VeeamAware.ps1 → "Post-job hook", or .\Register-VeeamAwareJob.ps1. The watcher still reports finished jobs within a few minutes.' }
}
elseif (-not $Update -and -not $interactive) {
    Write-VAHeading 'Next'
    Write-VAHint 'Attach the post-job hook so reports arrive the moment a job ends (without it the watcher reports them within a few minutes):'
    Write-Host "    cd $root" -ForegroundColor Cyan
    Write-Host '    .\Register-VeeamAwareJob.ps1          ' -NoNewline -ForegroundColor Cyan; Write-Host '# review' -ForegroundColor DarkGray
    Write-Host '    .\Register-VeeamAwareJob.ps1 -Apply   ' -NoNewline -ForegroundColor Cyan; Write-Host '# attach' -ForegroundColor DarkGray
}

# 7. New features ---------------------------------------------------------------------------------------------
# After an update, ask once about settings that are new since this config was written. Last, with everything else
# done and the watcher running again. An update must never hang or fail here: with nobody to ask (-NoPrompt, no
# console, output going to a file) or no answer in time it only says so, and the next interactive run asks.
if ($Update) {
    $features = @(Get-VANewFeatures $json); $open = @($features)
    if ($features -and -not $NoPrompt -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
        try {
            Write-VAHeading 'New in VeeamAware'
            foreach ($f in $features) {
                Write-Host ''; Write-Host "  $($f.Title)" -ForegroundColor White
                if (-not (Read-Feature $f -WaitSeconds 120)) { break }
                # Only the answer goes into the file as it is now: it may have been edited while the question waited.
                $fresh = Get-Content -Raw $configPath | ConvertFrom-Json
                Set-VASetupValue $fresh $f.Path (Get-VAProp $json $f.Path)
                $fresh | ConvertTo-Json -Depth 20 | Set-Content $configPath -Encoding utf8NoBOM
                Write-VADone 'Saved.'
                $open = @($open | Where-Object { $_.Path -ne $f.Path })
            }
        }
        catch { Write-VAWarn "Could not ask about new settings: $($_.Exception.Message)" }
    }
    if ($open) { Write-VAHint "New settings to look at: $(($open | ForEach-Object { $_.Title }) -join ', '). Run $root\Install-VeeamAware.ps1 to choose; until then they stay at their defaults." }
}

# 8. Done ---------------------------------------------------------------------------------------------------
if ($interactive) {
    Write-VAHeading 'Done'
    Write-VADone 'VeeamAware is set up. The watcher runs every few minutes and sends the digests on schedule.'
    Write-VAHint "Change settings any time: $root\Install-VeeamAware.ps1"
    Write-VAHint "Logs: $root\logs"
}
