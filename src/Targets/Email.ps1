# Built-in target type "email": renders reports as HTML mail (with a plain-text copy) and sends it over SMTP.
#
# Target options:
#   server             mail server name (required)
#   security           starttls (default, port 587) | tls (port 465) | none (port 25: a relay that trusts this server's IP)
#   port               default by security, see above
#   username           account to sign in with; leave out for a relay. Needs starttls or tls.
#   passwordFile       DPAPI secret file with its password (Set-VeeamAwareSecret.ps1)
#   from, fromName     sender address (required) and display name (default "VeeamAware")
#   to                 one address or a list (required)
#   certificateSha256  trust exactly this server certificate (self-signed, or issued for another name)
#   allowUntrustedCertificate  true accepts any certificate (default false). Encrypted, but not proof of who answers.
#   minSeverity        default here: warning, since a mail per successful job gets ignored
#   timeoutSeconds     default 30
#
# The SMTP client is written out here because .NET's SmtpClient has no implicit TLS (465) and no way to accept one
# particular certificate. It never sends a password without TLS and never logs what it sends.

$script:VAEmailPorts = @{ starttls = 587; tls = 465; none = 25 }

function Get-VAEmailSettings {
    <# A target's options with the defaults filled in. The password is not read here. #>
    param([Parameter(Mandatory)]$Target)
    $security = "$(Get-VATargetOption $Target 'security' 'starttls')".ToLowerInvariant()
    [pscustomobject]@{
        Server       = "$(Get-VATargetOption $Target 'server' '')".Trim()
        Security     = $security
        Port         = Get-VATargetOption $Target 'port' $script:VAEmailPorts[$security]
        Username     = "$(Get-VATargetOption $Target 'username' '')"
        PasswordFile = "$(Get-VATargetOption $Target 'passwordFile' '')"
        From         = "$(Get-VATargetOption $Target 'from' '')".Trim()
        FromName     = "$(Get-VATargetOption $Target 'fromName' 'VeeamAware')"
        To           = @(@(Get-VATargetOption $Target 'to' @()) | ForEach-Object { "$_" -split '[,;]' } | ForEach-Object Trim | Where-Object { $_ } | Select-Object -Unique)
        Sha256       = "$(Get-VATargetOption $Target 'certificateSha256' '')" -replace '[\s:-]', ''
        AllowAny     = Get-VATargetOption $Target 'allowUntrustedCertificate' $false
        TimeoutSec   = Get-VATargetOption $Target 'timeoutSeconds' 30
    }
}

function Test-VAEmailAddress {
    # Plain ASCII addresses only. This is also what keeps line breaks and brackets out of the SMTP commands.
    param([AllowNull()][string]$Address)
    "$Address" -cmatch '\A[A-Za-z0-9.!#$%&''*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\z'
}

function Get-VAEmailProblems {
    <# What is wrong with an email target's settings (empty = fine). Used by Validate and by the installer. #>
    param([Parameter(Mandatory)]$Settings)
    $s = $Settings
    if ($s.Server -notmatch '\A(?:[A-Za-z0-9_](?:[A-Za-z0-9._-]*[A-Za-z0-9])?|[0-9A-Fa-f:]+)\z') { 'server must be a mail server name or IP address.' }
    if (-not $script:VAEmailPorts.ContainsKey($s.Security)) { 'security must be starttls, tls or none.' }
    $n = 0
    if (-not [int]::TryParse("$($s.Port)", [ref]$n) -or $n -lt 1 -or $n -gt 65535) { 'port must be a number from 1 to 65535.' }
    if (-not [int]::TryParse("$($s.TimeoutSec)", [ref]$n) -or $n -lt 1) { 'timeoutSeconds must be a whole number of seconds.' }
    if (-not (Test-VAEmailAddress $s.From)) { 'from must be an e-mail address.' }
    if (-not $s.To.Count) { 'to needs at least one e-mail address.' }
    foreach ($a in $s.To) { if (-not (Test-VAEmailAddress $a)) { "to: '$a' is not an e-mail address." } }
    if ($s.Username -and $s.Security -eq 'none') { 'username needs security starttls or tls: a password is never sent unencrypted.' }
    if ($s.Username -and $s.Server -match '(^|\.)(office365\.(com|us)|outlook\.com)$') { 'Microsoft 365 no longer takes a username and password: use a target of type m365, or a connector without a username.' }
    if ($s.Username -and -not $s.PasswordFile) { 'username needs a passwordFile (create it with Set-VeeamAwareSecret.ps1).' }
    if ($s.PasswordFile -and -not $s.Username) { 'passwordFile needs a username.' }
    if ($s.PasswordFile -and -not (Test-Path -LiteralPath (Resolve-VAPath $s.PasswordFile))) { "passwordFile '$($s.PasswordFile)' does not exist (create it with Set-VeeamAwareSecret.ps1)." }
    # Only a real true/false: the text "false" would count as true.
    if ($s.AllowAny -isnot [bool]) { 'allowUntrustedCertificate must be true or false, without quotes.' }
    if ($s.Sha256 -and $s.Sha256 -notmatch '\A[0-9A-Fa-f]{64}\z') { 'certificateSha256 must be a SHA-256 fingerprint (64 hex digits).' }
}

function Test-VAEmailWants {
    <# The Wants hook of the mail targets. #>
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Event)
    if ($null -eq $Event.report) { return $false }
    # The common filter has already let "info" through when minSeverity is not set; mail defaults to warning.
    if ((Get-VATargetOption $Target 'minSeverity' $null) -or $Event.resolved -or $Event.kind -in 'digest', 'test') { return $true }
    (Get-VASeverityRank $Event.severity) -ge (Get-VASeverityRank 'warning')
}

# ---- SMTP ---------------------------------------------------------------------------------------------------

function New-VASmtpError {
    # Outage: unreachable or "try later" (4xx). TargetDown: wrong for every mail until somebody changes something
    # (password, certificate, settings), so the rest of the run skips this target. See Send-VAEvent.
    param([string]$Message, [switch]$Outage, [switch]$TargetDown, [switch]$SignIn, [string]$CertSha256, [switch]$CertValid)
    $ex = [System.Exception]::new($Message)
    if ($Outage) { $ex.Data['Outage'] = $true }
    if ($TargetDown) { $ex.Data['TargetDown'] = $true }
    if ($SignIn) { $ex.Data['SignIn'] = $true }
    if ($CertSha256) { $ex.Data['CertSha256'] = $CertSha256; $ex.Data['CertValid'] = [bool]$CertValid }   # valid: Windows trusts it by itself
    $ex
}

function Read-VASmtpReply {
    <# One reply, multi-line ones included: { Code, Lines }. #>
    param([Parameter(Mandatory)]$Smtp)
    $lines = [System.Collections.Generic.List[string]]::new()
    while ($true) {
        $line = try { $Smtp.Reader.ReadLine() } catch { throw (New-VASmtpError "Mail server $($Smtp.Name) stopped answering: $($_.Exception.GetBaseException().Message)" -Outage) }
        if ($null -eq $line) { throw (New-VASmtpError "Mail server $($Smtp.Name) closed the connection." -Outage) }
        if ($line -notmatch '^(\d{3})([ -]?)(.*)$' -or $lines.Count -ge 200) { throw (New-VASmtpError "$($Smtp.Name) did not answer like a mail server. Check the port and the security setting." -TargetDown) }
        $lines.Add($Matches[3])
        if ($Matches[2] -ne '-') { return [pscustomobject]@{ Code = [int]$Matches[1]; Lines = $lines.ToArray() } }
    }
}

function Invoke-VASmtp {
    <#
    Sends one command and checks the reply. $What names the step in errors; the command itself never appears there.
    -SignIn: nor does the server's text, because some servers quote the rejected command, password included.
    #>
    param([Parameter(Mandatory)]$Smtp, [string]$Command, [Parameter(Mandatory)][int[]]$Expect, [Parameter(Mandatory)][string]$What, [switch]$SignIn)
    if ($Command) {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("$Command`r`n")
        try { $Smtp.Stream.Write($bytes, 0, $bytes.Length); $Smtp.Stream.Flush() }
        catch { throw (New-VASmtpError "Mail server $($Smtp.Name) closed the connection ($What): $($_.Exception.GetBaseException().Message)" -Outage) }
    }
    $r = Read-VASmtpReply $Smtp
    if ($Expect -contains $r.Code) { return $r }
    $later = $r.Code -ge 400 -and $r.Code -lt 500
    if ($SignIn) {
        $status = if ($r.Lines[-1] -match '^(\d\.\d{1,3}\.\d{1,3})(?=\s|$)') { " $($Matches[1])" }
        throw (New-VASmtpError "Mail server $($Smtp.Name) refused $What ($($r.Code)$status). Check the username and password." -Outage:$later -TargetDown:(-not $later) -SignIn)
    }
    $text = Limit-VAText (($r.Lines -join ' ') -replace '[^\x20-\x7E]', '?') 300
    throw (New-VASmtpError "Mail server $($Smtp.Name) refused $What ($($r.Code)): $text" -Outage:$later)
}

function Set-VASmtpStream {
    # A new reader each time: anything the server sent in clear text before TLS started is thrown away with the old one.
    param($Smtp, $Stream)
    $Smtp.Stream = $Stream
    $Smtp.Reader = [System.IO.StreamReader]::new($Stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
}

function Start-VASmtpTls {
    <# Turns on TLS. The certificate must be valid for the server name, or be exactly the one in certificateSha256; only allowUntrustedCertificate skips that. #>
    param([Parameter(Mandatory)]$Smtp, [Parameter(Mandatory)]$Settings)
    $seen = @{ Sha = ''; Errors = '' }
    $pin = $Settings.Sha256
    $any = $Settings.AllowAny -is [bool] -and $Settings.AllowAny
    $check = [System.Net.Security.RemoteCertificateValidationCallback] {
        param($source, $cert, $chain, $errors)
        if ($null -eq $cert) { return $false }
        $seen.Sha = $cert.GetCertHashString([System.Security.Cryptography.HashAlgorithmName]::SHA256); $seen.Errors = "$errors"
        if ($pin) { return ($seen.Sha -eq $pin) }
        $any -or $errors -eq [System.Net.Security.SslPolicyErrors]::None
    }.GetNewClosure()
    $ssl = [System.Net.Security.SslStream]::new($Smtp.Stream, $false, $check)
    try { $ssl.AuthenticateAsClient($Settings.Server) }
    catch {
        $why = $_.Exception.GetBaseException().Message
        $ssl.Dispose()
        if (-not $seen.Sha) { throw (New-VASmtpError "No secure connection to $($Smtp.Name): $why. Check the port and the security setting." -Outage) }   # hung up or timed out before showing a certificate
        if ($pin -and $seen.Sha -ne $pin) { throw (New-VASmtpError "The certificate of $($Smtp.Name) is not the one in certificateSha256. If it was renewed, run Test-VeeamAwareTarget.ps1 to approve the new one ($($seen.Sha))." -TargetDown -CertSha256 $seen.Sha -CertValid:($seen.Errors -eq 'None')) }
        if (-not $pin -and -not $any -and $seen.Errors -ne 'None') { throw (New-VASmtpError "The certificate of $($Smtp.Name) is not trusted ($($seen.Errors)). If this is your server, set certificateSha256 to $($seen.Sha), or allowUntrustedCertificate to true." -TargetDown -CertSha256 $seen.Sha) }
        throw (New-VASmtpError "No secure connection to $($Smtp.Name): $why" -Outage)
    }
    if ($any -and -not $pin -and $seen.Errors -ne 'None') { Write-VALog "Mail server $($Smtp.Name): untrusted certificate accepted (allowUntrustedCertificate; $($seen.Errors))" }
    Set-VASmtpStream $Smtp $ssl
    $Smtp.Secure = $true
}

function Connect-VASmtp {
    <# Connects, says hello, turns on TLS as configured, and signs in when there is a username. Returns the connection. #>
    param([Parameter(Mandatory)]$Settings, [string]$Password)
    $s = $Settings
    $smtp = [pscustomobject]@{ Name = "$($s.Server):$($s.Port)"; Tcp = [System.Net.Sockets.TcpClient]::new(); Stream = $null; Reader = $null; Secure = $false }
    $ms = 1000 * [int]$s.TimeoutSec
    try {
        $why = 'no answer'
        $up = try { $smtp.Tcp.ConnectAsync($s.Server, [int]$s.Port).Wait($ms) } catch { $why = $_.Exception.GetBaseException().Message; $false }
        if (-not $up) { throw (New-VASmtpError "Cannot reach mail server $($smtp.Name): $why" -Outage) }
        $smtp.Tcp.ReceiveTimeout = $ms; $smtp.Tcp.SendTimeout = $ms
        Set-VASmtpStream $smtp $smtp.Tcp.GetStream()
        if ($s.Security -eq 'tls') { Start-VASmtpTls $smtp $s }
        $null = Invoke-VASmtp $smtp -Expect 220 -What 'the connection'
        # The full name when there is one: some servers refuse a greeting without a domain.
        $net = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
        $hello = "EHLO $(((@($net.HostName; $net.DomainName) | Where-Object { $_ }) -join '.') -replace '[^A-Za-z0-9.-]', '' -replace '^$', 'localhost')"
        $can = Invoke-VASmtp $smtp $hello -Expect 250 -What 'the greeting'
        if ($s.Security -eq 'starttls') {
            # Without this check somebody in between could hide STARTTLS and read the mail.
            if (@($can.Lines) -notcontains 'STARTTLS') { throw (New-VASmtpError "Mail server $($smtp.Name) does not offer STARTTLS. Use security tls (port 465), or none for a relay without a password." -TargetDown) }
            $null = Invoke-VASmtp $smtp 'STARTTLS' -Expect 220 -What 'STARTTLS'
            Start-VASmtpTls $smtp $s
            $can = Invoke-VASmtp $smtp $hello -Expect 250 -What 'the greeting'
        }
        if ($s.Username) {
            if (-not $smtp.Secure) { throw (New-VASmtpError 'Refusing to send a password without TLS.') }
            $ways = @(@($can.Lines | Where-Object { $_ -match '^AUTH[ =]' }) -join ' ' -split '[\s=]+')
            $b64 = { param($t) [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($t)) }
            if ($ways -contains 'PLAIN') {
                $null = Invoke-VASmtp $smtp "AUTH PLAIN $(& $b64 "$([char]0)$($s.Username)$([char]0)$Password")" -Expect 235 -SignIn -What "the sign-in as '$($s.Username)'"
            }
            elseif ($ways -contains 'LOGIN') {
                $null = Invoke-VASmtp $smtp 'AUTH LOGIN' -Expect 334 -SignIn -What "the sign-in as '$($s.Username)'"
                $null = Invoke-VASmtp $smtp (& $b64 $s.Username) -Expect 334 -SignIn -What "the sign-in as '$($s.Username)'"
                $null = Invoke-VASmtp $smtp (& $b64 $Password) -Expect 235 -SignIn -What "the sign-in as '$($s.Username)'"
            }
            else { throw (New-VASmtpError "Mail server $($smtp.Name) does not accept a username and password here (it offers: $(if ($ways) { $ways -join ' ' } else { 'no sign-in' }))." -TargetDown) }
        }
        return $smtp
    }
    catch { Close-VASmtp $smtp; throw }
}

function Close-VASmtp {
    param($Smtp, [switch]$Quit)
    if (-not $Smtp) { return }
    if ($Quit) { try { $null = Invoke-VASmtp $Smtp 'QUIT' -Expect 221 -What 'goodbye' } catch { } }   # the mail is already accepted
    if ($Smtp.Stream) { try { $Smtp.Stream.Dispose() } catch { } }
    $Smtp.Tcp.Dispose()
}

function Send-VASmtpMessage {
    <#
    Delivers one finished message and returns the recipients the server refused while taking others. Retries while
    the server is unreachable or says "later", but not once the message is out: it may have arrived, and a caller
    that sends it again after the error can double it. So the server gets $AcceptSeconds to answer then; many scan
    for viruses at that point (RFC 5321 suggests up to ten minutes).
    #>
    param([Parameter(Mandatory)]$Settings, [Parameter(Mandatory)][string]$Message, [string]$Password, [int]$Attempts = 3, [int]$PauseSeconds = 2, [int]$AcceptSeconds = 300)
    for ($attempt = 1; ; $attempt++) {
        $smtp = $null; $out = $false
        try {
            $smtp = Connect-VASmtp -Settings $Settings -Password $Password
            $null = Invoke-VASmtp $smtp "MAIL FROM:<$($Settings.From)>" -Expect 250 -What "the sender $($Settings.From)"
            $refused = @(); $last = $null
            foreach ($to in $Settings.To) {
                try { $null = Invoke-VASmtp $smtp "RCPT TO:<$to>" -Expect 250, 251 -What "the recipient $to" }
                catch { $refused += $to; $last = $_; Write-VALog $_.Exception.Message -Level Warning }
            }
            if ($refused.Count -eq $Settings.To.Count) { throw $last }
            $null = Invoke-VASmtp $smtp 'DATA' -Expect 354 -What 'the message'
            $out = $true
            $smtp.Tcp.ReceiveTimeout = 1000 * [Math]::Max($AcceptSeconds, [int]$Settings.TimeoutSec)
            $body = ($Message -replace '(?m)^\.', '..').TrimEnd("`r", "`n")
            $null = Invoke-VASmtp $smtp "$body`r`n." -Expect 250 -What 'the message'
            $smtp.Tcp.ReceiveTimeout = 5000   # the mail is in; no need to wait long for a goodbye
            Close-VASmtp $smtp -Quit
            return $refused
        }
        catch {
            Close-VASmtp $smtp
            if ($out -or $attempt -ge $Attempts -or -not $_.Exception.Data['Outage']) { throw }
            Start-Sleep -Seconds ($PauseSeconds * $attempt)
        }
    }
}

# ---- Message ------------------------------------------------------------------------------------------------

function ConvertTo-VAMailHeader {
    <# A header value: one line, and RFC 2047 encoded words when it is not plain ASCII. #>
    param([AllowNull()][string]$Text)
    $t = ("$Text" -replace '[\x00-\x1F\x7F]+', ' ').Trim()
    if ($t -notmatch '[^\x20-\x7E]' -and $t -notmatch '=\?') { return $t }
    $words = [System.Collections.Generic.List[string]]::new(); $buf = [System.Collections.Generic.List[byte]]::new()
    foreach ($rune in $t.EnumerateRunes()) {   # never splits a character over two words
        $b = [System.Text.Encoding]::UTF8.GetBytes($rune.ToString())
        if ($buf.Count + $b.Length -gt 42) { $words.Add("=?utf-8?B?$([Convert]::ToBase64String($buf.ToArray()))?="); $buf.Clear() }
        $buf.AddRange([byte[]]$b)
    }
    if ($buf.Count) { $words.Add("=?utf-8?B?$([Convert]::ToBase64String($buf.ToArray()))?=") }
    $words -join "`r`n "
}

function Get-VAEmailSubject {
    <# "[VeeamAware] FAILED: Nightly VMs on VBR-01": fixed tag first, so inbox rules can match it. #>
    param([Parameter(Mandatory)]$Event)
    $r = $Event.report
    $what = if ($Event.kind -eq 'digest') { "$($r.header): $($r.title)" } else { "$($r.label): $($r.title)" }
    Limit-VAText ("[VeeamAware] $what on $($r.server)" -replace '\s+', ' ') 200
}

function New-VAEmailMessage {
    <# The complete message: headers, then the plain-text and the HTML version. #>
    param([Parameter(Mandatory)]$Event, [Parameter(Mandatory)]$Settings, [datetimeoffset]$Now = [datetimeoffset]::Now)
    $r = $Event.report
    $domain = ($Settings.From -split '@')[-1]
    $part = { param($type, $text) "Content-Type: $type; charset=utf-8`r`nContent-Transfer-Encoding: base64`r`n`r`n" +
        [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($text), 'InsertLineBreaks') }
    $boundary = "va-$([guid]::NewGuid().ToString('N'))"
    $date = $Now.ToString("ddd, dd MMM yyyy HH':'mm':'ss zzz", [cultureinfo]::InvariantCulture) -replace ':(\d\d)$', '$1'
    $name = (ConvertTo-VAMailHeader $Settings.FromName) -replace '(["\\])', '\$1'
    $head = @(
        "From: $(if ($name -match '^=\?') { $name } else { [char]34 + $name + [char]34 }) <$($Settings.From)>"
        "To: $($Settings.To -join ",`r`n ")"
        "Subject: $(ConvertTo-VAMailHeader (Get-VAEmailSubject $Event))"
        "Date: $date"
        "Message-ID: <$($Event.id)@$domain>"
        # Mails about the same problem (alert, reminders, recovery) share a reference, which many clients thread by.
        # Not for jobs: every run of a job has the same fingerprint.
        if ($Event.fingerprint -and $Event.kind -ne 'session') { "References: <$((Get-VAHmacSha256 -Key 'thread' -Data $Event.fingerprint).Substring(0, 32))@$domain>" }
        'Auto-Submitted: auto-generated'          # no out-of-office replies
        'X-Auto-Response-Suppress: All'
        if ($Event.severity -eq 'critical') { 'Importance: high'; 'X-Priority: 1' }
        'MIME-Version: 1.0'
        "Content-Type: multipart/alternative; boundary=$([char]34)$boundary$([char]34)"
    )
    ($head -join "`r`n") + "`r`n`r`n--$boundary`r`n" + (& $part 'text/plain' ((ConvertTo-VAPlainText $r) -replace '\r?\n', "`r`n")) +
    "`r`n--$boundary`r`n" + (& $part 'text/html' (ConvertTo-VAEmailHtml $r)) + "`r`n--$boundary--`r`n"
}

function ConvertTo-VAEmailHtml {
    <#
    .SYNOPSIS
    Renders a report (see Report.ps1) as HTML for mail clients: tables and inline styles only, no images, scripts
    or outside links. Every text goes through HtmlEncode. Times are the backup server's, as mail can't adapt them.
    #>
    param([Parameter(Mandatory)]$Report, [int]$MaxItems = 60)
    $r = $Report
    $e = { param($t) [System.Net.WebUtility]::HtmlEncode("$t") }
    $inv = [cultureinfo]::InvariantCulture
    $time = { param($d, $s) $l = $d.ToLocalTime(); if ($s -eq 't') { $l.ToString("HH':'mm", $inv) } else { $l.ToString("yyyy-MM-dd HH':'mm", $inv) } }
    $colorOf = { param($res) switch -Regex ("$res") { '^Success' { '#1E8E4A' } '^Warning' { '#B7791F' } '^Fail' { '#C93036' } default { '#9AA0A6' } } }
    $strip = {
        param($results)
        -join @(foreach ($x in @($results)) { "<span style='color:$(& $colorOf $x)'>$(if ($x) { '&#9632;' } else { '&#183;' })</span>" })
    }
    # Parts are joined here rather than by Format-VAParts, because history strips are markup and the rest is not.
    $parts = {
        param($list)
        @(foreach ($p in @($list)) {
                if ($null -eq $p) { continue }
                if ($p -is [System.Collections.IDictionary] -and $p.Contains('history')) { "$(& $strip $p['history']) $(& $e $p['text'])".Trim() }
                else { $t = Format-VAPart $p $time; if ($t) { & $e $t } }
            }) -join ' &middot; '
    }
    $cell = { param($html, $style = '') "<td style='padding:3px 10px 3px 0;vertical-align:top;$style'>$html</td>" }
    $repo = {
        param($i)
        $name = "<b>$(& $e $i.Name)</b>$(if (-not $i.Online) { ' &middot; offline' })"
        if ($null -eq $i.PercentFree) { return "<div style='margin:6px 0'>$name &middot; free space not reported</div>" }
        $pct = [Math]::Max(0, [Math]::Min(100, [int][Math]::Round($i.PercentFree)))
        $c = @{ critical = '#C93036'; warning = '#B7791F'; ok = '#1E8E4A' }[(Get-VASpaceLevel $i.PercentFree)]
        $bar = "$(if ($pct) { "<td width='$pct%' style='background:$c;height:8px;font-size:0'>&nbsp;</td>" })$(if ($pct -lt 100) { "<td style='background:#E3E5E8;height:8px;font-size:0'>&nbsp;</td>" })"
        $trend = Format-VARepositoryTrend $i
        "<div style='margin:8px 0'>$name &middot; $pct% free ($(& $e (Format-VASpaceRatio $i)))<table role='presentation' width='100%' cellpadding='0' cellspacing='0' style='margin-top:3px'><tr>$bar</tr></table>$(if ($trend) { "<span style='color:#5F6368;font-size:12px'>$(& $e $trend)</span>" })</div>"
    }
    $grey = 'color:#5F6368'
    $sb = [System.Text.StringBuilder]::new()
    $add = { param($h) [void]$sb.Append($h).Append("`n") }
    $accent = if ("$($r.color)" -match '^#[0-9A-Fa-f]{6}$') { $r.color } else { '#5865F2' }
    & $add "<!DOCTYPE html><html><head><meta charset='utf-8'><title>$(& $e $r.title)</title></head><body style='margin:0;padding:16px;background:#F4F5F7'>"
    & $add "<table role='presentation' width='100%' cellpadding='0' cellspacing='0' style='max-width:680px;margin:0 auto;background:#FFFFFF;border:1px solid #DADCE0;border-top:5px solid $accent;font-family:Segoe UI,Arial,sans-serif;font-size:14px;line-height:1.45;color:#202124'><tr><td style='padding:18px 22px'>"
    & $add "<div style='font-size:12px;letter-spacing:.4px;$grey'>$(& $e (Get-VAAuthorLine $r.header $r.server))</div>"
    & $add "<div style='font-size:21px;font-weight:600;margin:2px 0 6px'>$(& $e $r.title)</div>"
    $sum = & $parts $r.summary
    & $add "<div>$(& $e $r.icon) <b>$(& $e $r.label)</b>$(if ($sum) { " &middot; $sum" })</div>"
    if ($r.gauge) { & $add (& $repo $r.gauge) }

    $quotes = @($r.quotes)
    if ($quotes.Count) {
        & $add "<div style='margin:12px 0;padding:8px 12px;background:#F4F5F7;border-left:4px solid $accent'>"
        foreach ($q in ($quotes | Select-Object -First $MaxItems)) {
            $p = & $parts $q['parts']
            $top = (@((& $e $q['icon']); $(if ($q['title']) { "<b>$(& $e $q['title'])</b>" }); $p) | Where-Object { $_ }) -join ' '
            if ($q['title']) { & $add "<div style='margin:4px 0'>$top$(if ($q['text']) { "<br>$(& $e $q['text'])" })</div>" }
            else { & $add "<div style='margin:4px 0'>$((@($top; (& $e $q['text'])) | Where-Object { $_ }) -join ' ')</div>" }
        }
        if ($quotes.Count -gt $MaxItems) { & $add "<div style='$grey'>&hellip;and $($quotes.Count - $MaxItems) more</div>" }
        & $add '</div>'
    }

    $facts = @($r.facts)
    for ($i = 0; $i -lt $facts.Count; $i += 3) {
        $tds = -join @($facts | Select-Object -Skip $i -First 3 | ForEach-Object { "<td width='33%' style='padding:4px 10px 4px 0;vertical-align:top'><span style='font-size:12px;$grey'>$(& $e $_['name'])</span><br><b>$(& $parts $_['value'])</b></td>" })
        & $add "<table role='presentation' width='100%' cellpadding='0' cellspacing='0'><tr>$tds</tr></table>"
    }

    foreach ($sec in @($r.sections)) {
        & $add "<div style='font-weight:600;margin:16px 0 4px'>$(& $e "$($sec['icon']) $($sec['title'])".Trim())</div>"
        $open = '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="font-size:13px">'
        $more = [int]$sec['more']
        switch ($sec['type']) {
            'objects' {
                $rows = @($sec['rows']); $more += [Math]::Max(0, $rows.Count - $MaxItems)
                if ($rows.Count) {
                    & $add $open
                    foreach ($x in ($rows | Select-Object -First $MaxItems)) {
                        $note = if ($x['message']) { "<br><span style='$grey;font-size:12px'>$(& $e $x['message'])</span>" }
                        & $add "<tr>$(& $cell '&#9632;' "width:14px;color:$(& $colorOf $x['status'])")$(& $cell "$(& $e $x['name'])$note")$(& $cell (& $e $x['size']) "$grey;text-align:right;white-space:nowrap")$(& $cell (& $e $x['duration']) "$grey;text-align:right;white-space:nowrap")</tr>"
                    }
                    & $add '</table>'
                }
                if ($sec['repository']) { & $add (& $repo $sec['repository']) }
            }
            'repositories' {
                $items = @($sec['items']); $more += [Math]::Max(0, $items.Count - $MaxItems)
                foreach ($x in ($items | Select-Object -First $MaxItems)) { & $add (& $repo $x) }
            }
            'history' {
                $rows = @($sec['rows']); $more += [Math]::Max(0, $rows.Count - $MaxItems)
                & $add $open
                foreach ($x in ($rows | Select-Object -First $MaxItems)) {
                    & $add "<tr>$(& $cell (& $strip $x['history']) 'white-space:nowrap;width:1%')$(& $cell "$(& $e $x['name'])$(if ($x['group'] -eq 'agents') { ' (agent)' })")$(& $cell "$($x['runs']) run$(if ($x['runs'] -ne 1) { 's' })" "$grey;text-align:right;white-space:nowrap")$(& $cell (& $e $x['size']) "$grey;text-align:right;white-space:nowrap")</tr>"
                }
                if ($sec['rollup']) { $u = $sec['rollup']; & $add "<tr>$(& $cell (& $strip $u['history']) 'white-space:nowrap')$(& $cell "$($u['count']) other jobs")$(& $cell 'all OK' 'color:#1E8E4A;text-align:right;white-space:nowrap')$(& $cell (& $e $u['size']) "$grey;text-align:right;white-space:nowrap")</tr>" }
                & $add '</table>'
            }
            'text' { foreach ($l in @($sec['lines'])) { & $add "<div>$(& $parts $l)</div>" } }
            default {
                $items = @($sec['items']); $more += [Math]::Max(0, $items.Count - $MaxItems)
                foreach ($x in ($items | Select-Object -First $MaxItems)) {
                    $p = & $parts $x['parts']
                    & $add "<div style='margin:4px 0'>$(& $e (Get-VAItemIcon $x)) <b>$(& $e $x['name'])</b>$(if ($p) { " &middot; $p" })</div>"
                    foreach ($c in @($x['children'] | Where-Object { $_ })) { & $add "<div style='margin-left:20px'>$(& $e (Get-VAItemIcon $c)) $(& $e $c['name'])$(if ($c['text']) { " &mdash; $(& $e $c['text'])" })</div>" }
                    if ([int]$x['more']) { & $add "<div style='margin-left:20px;$grey'>&hellip;and $($x['more']) more</div>" }
                }
            }
        }
        if ($more) { & $add "<div style='$grey'>&hellip;and $more more</div>" }
    }
    if ($r.note) { & $add "<div style='margin-top:14px;$grey;font-size:13px'>$((& $e $r.note) -replace '\r?\n', '<br>')</div>" }
    $at = ConvertTo-VADate $r.timestamp
    $zone = [datetimeoffset]::Now.ToString('zzz', $inv) -replace '\.', ':'
    & $add "<div style='margin-top:16px;padding-top:8px;border-top:1px solid #E3E5E8;font-size:12px;$grey'>$(& $e (Get-VAFooter))$(if ($at) { " &middot; $(& $time $at 'f')" }) &middot; times are the server's (UTC$zone)</div>"
    & $add '</td></tr></table></body></html>'
    $sb.ToString()
}

# A refused sign-in is not repeated for half an hour, also not by other runs, post-job workers or other targets with
# the same account and password: many servers lock the account or block the address after a few. A password saved
# again or other server settings end the wait at once. The state holds the account and the file's name and time; the
# passwords are only compared in memory.
$script:VAMailSignInPause = 30

function Get-VAMailSignInMark {
    <# What the state remembers about a target's sign-in: { account, file, saved }. #>
    param([Parameter(Mandatory)]$Settings)
    $file = Get-Item -LiteralPath (Resolve-VAPath $Settings.PasswordFile) -ErrorAction SilentlyContinue
    [ordered]@{ account = "$($Settings.Username)|$($Settings.Server):$($Settings.Port)|$($Settings.Security)"
        file = $Settings.PasswordFile; saved = $(if ($file) { "t$($file.LastWriteTimeUtc.Ticks)" } else { '' }) }
}

function Get-VAMailSignInMatches {
    <# The names of the remembered refusals that were about this account with this password. #>
    param([Parameter(Mandatory)]$SignIns, [Parameter(Mandatory)]$Settings, [string]$Password)
    $mine = Get-VAMailSignInMark $Settings
    foreach ($n in @($SignIns.Keys)) {
        $r = $SignIns[$n]
        if ($r -isnot [System.Collections.IDictionary] -or "$($r['account'])" -cne $mine.account) { continue }
        if ("$($r['file'])" -eq $mine.file) { if ("$($r['saved'])" -ceq $mine.saved) { $n }; continue }
        # Another target's file: still the one that was refused, and the same password?
        $theirs = Get-VAMailSignInMark ([pscustomobject]@{ Username = ''; Server = ''; Port = ''; Security = ''; PasswordFile = "$($r['file'])" })
        if ($theirs.saved -cne "$($r['saved'])") { continue }
        if ($(try { (Get-VASecret "$($r['file'])") -ceq $Password } catch { $false })) { $n }
    }
}

function Set-VAMailSignIn {
    <# Remembers a refused sign-in, or forgets it (-Ok). Never throws. #>
    param([Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)]$Settings, [string]$Password, [switch]$Ok)
    $mailTarget = $Target
    try {
        if ($Ok) {
            $all = (Read-VAState).mailSignIns
            if (-not $all.Count) { return }
            $done = @(@($all.Keys | Where-Object { $_ -eq $mailTarget }) + @(Get-VAMailSignInMatches $all $Settings $Password) | Select-Object -Unique)
            if ($done) { Update-VAState { param($s) foreach ($k in $done) { $s.mailSignIns.Remove($k) } } | Out-Null }
            return
        }
        $mark = Get-VAMailSignInMark $Settings; $mark.at = [datetimeoffset]::UtcNow.ToString('o')
        Update-VAState { param($s) $s.mailSignIns[$mailTarget] = $mark } | Out-Null
    }
    catch { Write-VALog "Could not record the sign-in of '$mailTarget': $($_.Exception.Message)" -Level Debug }
}

function Get-VAMailSignInWait {
    <# Minutes left before signing in with this account and password may be tried again; 0 = now. #>
    param([Parameter(Mandatory)]$Settings, [string]$Password, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    $all = try { (Read-VAState).mailSignIns } catch { return 0 }
    if (-not $all.Count) { return 0 }
    $at = @(Get-VAMailSignInMatches $all $Settings $Password | ForEach-Object { ConvertTo-VADate $all[$_]['at'] } | Where-Object { $_ -and $_ -le $Now } | Sort-Object)
    if (-not $at.Count) { return 0 }
    [Math]::Max(0, [int][Math]::Ceiling($script:VAMailSignInPause - ($Now - $at[-1]).TotalMinutes))
}

function Send-VAEmailEvent {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Event, $Context)
    $s = Get-VAEmailSettings $Target
    if ($Context -and $Context.WhatIf) {
        Write-Output "From: $($s.From)`nTo: $($s.To -join ', ')`nSubject: $(Get-VAEmailSubject $Event)`n`n$(ConvertTo-VAPlainText $Event.report)"
        return
    }
    $message = New-VAEmailMessage -Event $Event -Settings $s
    $password = ''
    if ($s.Username) {
        $password = Get-VASecret $s.PasswordFile
        # A test message always tries: somebody is waiting for the answer.
        $wait = if ($Event.kind -eq 'test') { 0 } else { Get-VAMailSignInWait -Settings $s -Password $password }
        if ($wait) { throw (New-VASmtpError "The sign-in as '$($s.Username)' was refused earlier; trying again in $wait min, or once the password is changed. Check it with Test-VeeamAwareTarget.ps1." -TargetDown) }
    }
    try { $refused = @(Send-VASmtpMessage -Settings $s -Message $message -Password $password) }
    catch {
        if ($s.Username -and $_.Exception.Data['SignIn'] -and $_.Exception.Data['TargetDown']) { Set-VAMailSignIn -Target $Target.name -Settings $s }
        throw
    }
    if ($s.Username) { Set-VAMailSignIn -Target $Target.name -Settings $s -Password $password -Ok }
    if ($refused) { [pscustomobject]@{ TargetWarning = "the mail server refused some recipients: $($refused -join ', ')" } }   # see Send-VAEvent
}

Register-VATargetType -Type email -Description 'E-mail over SMTP (your mail server, or a relay without a password)' `
    -Validate { param($Target, $Context) Get-VAEmailProblems (Get-VAEmailSettings $Target) } `
    -Wants { param($Target, $Event) Test-VAEmailWants $Target $Event } `
    -Send { param($Target, $Event, $Context) Send-VAEmailEvent -Target $Target -Event $Event -Context $Context }
