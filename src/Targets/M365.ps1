# Built-in target type "m365": the same mails as "email", sent from a Microsoft 365 mailbox through Microsoft Graph.
#
# VeeamAware signs in as an app registration (client credentials), never as a user. See docs\targets.md for the setup,
# including how to limit the app to one mailbox: without that, Mail.Send lets it send as anybody in the company.
#
# Target options:
#   tenantId               directory (tenant) ID, or a domain such as contoso.onmicrosoft.com (required)
#   clientId               application (client) ID (required)
#   certificateThumbprint  sign in with this certificate from LocalMachine\My (recommended), or:
#   secretFile             DPAPI secret file with a client secret (Set-VeeamAwareSecret.ps1)
#   from                   the mailbox to send from (required)
#   mailbox                its sign-in name (user principal name), when that differs from the address in "from"
#   to                     one address or a list (required)
#   minSeverity            default here: warning
#   timeoutSeconds         default 60
#
# Error texts are written here from Microsoft's error codes; the server's own text is never passed on.

$script:VAM365Login = 'https://login.microsoftonline.com'
$script:VAM365Graph = 'https://graph.microsoft.com'
$script:VAM365Tokens = @{}   # for this process only, never saved

function Get-VAM365Settings {
    param([Parameter(Mandatory)]$Target)
    $mail = Get-VAEmailSettings $Target   # from and to work the same way
    [pscustomobject]@{
        TenantId   = "$(Get-VATargetOption $Target 'tenantId' '')".Trim()
        ClientId   = "$(Get-VATargetOption $Target 'clientId' '')".Trim()
        Thumbprint = "$(Get-VATargetOption $Target 'certificateThumbprint' '')" -replace '[^0-9A-Fa-f]', ''   # pasted ones carry spaces and hidden characters
        SecretFile = "$(Get-VATargetOption $Target 'secretFile' '')"
        Mailbox    = "$(Get-VATargetOption $Target 'mailbox' $mail.From)".Trim()
        From       = $mail.From; FromName = $mail.FromName; To = $mail.To
        TimeoutSec = Get-VATargetOption $Target 'timeoutSeconds' 60
    }
}

function Get-VAM365Problems {
    <# What is wrong with an m365 target's settings (empty = fine). Used by Validate and by the installer. #>
    param([Parameter(Mandatory)]$Settings)
    $s = $Settings; $guid = '\A[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z'
    if ($s.TenantId -notmatch $guid -and $s.TenantId -notmatch '\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+\z') { 'tenantId must be the directory (tenant) ID or a domain of the tenant.' }
    if ($s.ClientId -notmatch $guid) { 'clientId must be the application (client) ID.' }
    if ([bool]$s.Thumbprint -eq [bool]$s.SecretFile) { 'set either certificateThumbprint or secretFile.' }
    if ($s.Thumbprint -and $s.Thumbprint -notmatch '\A[0-9A-Fa-f]{40}\z') { 'certificateThumbprint must have 40 hex digits.' }
    if ($s.SecretFile -and -not (Test-Path -LiteralPath (Resolve-VAPath $s.SecretFile))) { "secretFile '$($s.SecretFile)' does not exist (create it with Set-VeeamAwareSecret.ps1)." }
    if (-not (Test-VAEmailAddress $s.From)) { 'from must be the address of the mailbox to send from.' }
    if ($s.Mailbox -ne $s.From -and -not (Test-VAEmailAddress $s.Mailbox)) { 'mailbox must be the sign-in name of the mailbox, such as veeam@contoso.com.' }
    if (-not $s.To.Count) { 'to needs at least one e-mail address.' }
    foreach ($a in $s.To) { if (-not (Test-VAEmailAddress $a)) { "to: '$a' is not an e-mail address." } }
    $n = 0
    if (-not [int]::TryParse("$($s.TimeoutSec)", [ref]$n) -or $n -lt 1) { 'timeoutSeconds must be a whole number of seconds.' }
}

function Get-VAM365Certificate {
    param([Parameter(Mandatory)][string]$Thumbprint)
    $c = Get-Item -LiteralPath "Cert:\LocalMachine\My\$Thumbprint" -ErrorAction SilentlyContinue
    if (-not $c) { throw (New-VASmtpError "Certificate $Thumbprint is not in this computer's Personal store (LocalMachine\My)." -TargetDown) }
    if (-not $c.HasPrivateKey) { throw (New-VASmtpError "Certificate $Thumbprint has no private key on this computer." -TargetDown) }
    if ($c.NotAfter -lt [datetime]::Now) { throw (New-VASmtpError "Certificate $Thumbprint expired on $($c.NotAfter.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)). Create a new one and upload it to the app registration." -TargetDown) }
    $c
}

function New-VAM365Assertion {
    <# The signed statement that proves the app holds the certificate's key (JWT, PS256). Valid for ten minutes. #>
    param([Parameter(Mandatory)]$Certificate, [Parameter(Mandatory)]$Settings, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    $b64 = { param([byte[]]$b) [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    $utf8 = [System.Text.Encoding]::UTF8
    $head = [ordered]@{ alg = 'PS256'; typ = 'JWT'; 'x5t#S256' = (& $b64 $Certificate.GetCertHash([System.Security.Cryptography.HashAlgorithmName]::SHA256)) }
    $t = $Now.ToUnixTimeSeconds()
    $body = [ordered]@{ aud = "$script:VAM365Login/$($Settings.TenantId)/oauth2/v2.0/token"; iss = $Settings.ClientId; sub = $Settings.ClientId
        jti = [guid]::NewGuid().ToString(); nbf = $t; iat = $t; exp = $t + 600 }
    $data = "$(& $b64 $utf8.GetBytes(($head | ConvertTo-Json -Compress))).$(& $b64 $utf8.GetBytes(($body | ConvertTo-Json -Compress)))"
    $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
    if (-not $rsa) { throw (New-VASmtpError "Certificate $($Certificate.Thumbprint) has no usable RSA key." -TargetDown) }
    try { "$data.$(& $b64 $rsa.SignData($utf8.GetBytes($data), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss))" }
    catch { throw (New-VASmtpError "Cannot sign with certificate $($Certificate.Thumbprint): $($_.Exception.GetBaseException().Message)" -TargetDown) }
    finally { $rsa.Dispose() }
}

function Invoke-VAM365 {
    <#
    One POST to Microsoft: { Code, Json }. Waits and repeats only when the answer says it was not handled (429, 503). A
    lost connection is not repeated here, because the mail may already be on its way. -Repeatable is for the sign-in,
    which does no harm twice: there, lost connections and server errors are tried again too.
    #>
    param([Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)]$Body, [Parameter(Mandatory)][string]$ContentType, [hashtable]$Headers = @{}, [int]$TimeoutSec = 60, [int]$Attempts = 3, [switch]$Repeatable)
    $site = ([uri]$Uri).Host
    for ($attempt = 1; ; $attempt++) {
        # MaximumRedirection 0: a token must never follow a redirect to somewhere else.
        $params = @{ Method = 'Post'; Uri = $Uri; Body = $Body; ContentType = $ContentType; Headers = $Headers; TimeoutSec = $TimeoutSec
            SkipHttpErrorCheck = $true; MaximumRedirection = 0; UserAgent = Get-VAUserAgent; ErrorAction = 'Stop' }
        # TimeoutSec ends once the headers are in; from 7.4 a stalled answer can be limited as well.
        if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')) { $params.OperationTimeoutSeconds = $TimeoutSec }
        try { $resp = Invoke-WebRequest @params }
        catch {
            if ($Repeatable -and $attempt -lt $Attempts) { Start-Sleep -Seconds (2 * $attempt); continue }
            throw (New-VASmtpError "No answer from $site`: $($_.Exception.GetBaseException().Message)" -Outage)
        }
        $code = [int]$resp.StatusCode
        if (($code -in 429, 503 -or ($Repeatable -and $code -ge 500)) -and $attempt -lt $Attempts) {
            $wait = "$($resp.Headers['Retry-After'])"
            Start-Sleep -Seconds $(if ($wait -match '^\d{1,6}$') { [Math]::Min(60, [int]$wait) } else { 5 * $attempt })
            continue
        }
        # PowerShell returns bytes for content types it doesn't know as text.
        $text = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } else { "$($resp.Content)" }
        return [pscustomobject]@{ Code = $code; Json = $(try { $text | ConvertFrom-Json } catch { $null }) }
    }
}

function Get-VAM365Token {
    <# An access token for Graph, kept for the life of this process. #>
    param([Parameter(Mandatory)]$Settings, [switch]$Fresh)
    $s = $Settings
    $file = if ($s.SecretFile) { Get-Item -LiteralPath (Resolve-VAPath $s.SecretFile) -ErrorAction SilentlyContinue }
    $slot = "$($s.TenantId)|$($s.ClientId)|$($s.Thumbprint)|$($s.SecretFile)|$(if ($file) { $file.LastWriteTimeUtc.Ticks })"
    $old = $script:VAM365Tokens[$slot]
    if ($old -and -not $Fresh -and $old.Until -gt [datetimeoffset]::UtcNow) { return $old.Token }

    $form = @{ client_id = $s.ClientId; scope = "$script:VAM365Graph/.default"; grant_type = 'client_credentials' }
    if ($s.Thumbprint) {
        $form.client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        $form.client_assertion = New-VAM365Assertion -Certificate (Get-VAM365Certificate $s.Thumbprint) -Settings $s
    }
    else { $form.client_secret = Get-VASecret $s.SecretFile }
    $r = Invoke-VAM365 -Uri "$script:VAM365Login/$($s.TenantId)/oauth2/v2.0/token" -Body $form -ContentType 'application/x-www-form-urlencoded' -TimeoutSec $s.TimeoutSec -Repeatable
    $token = "$(Get-VAProp $r.Json 'access_token' '')"
    if ($r.Code -eq 200 -and $token -match '\A[\w.~+/=-]+\z') {   # anything else could end up quoted in an error
        $seconds = [Math]::Max(60, [int](Get-VAProp $r.Json 'expires_in' 3600) - 300)
        $script:VAM365Tokens[$slot] = @{ Token = $token; Until = [datetimeoffset]::UtcNow.AddSeconds($seconds) }
        return $token
    }
    $number = [string](@(Get-VAProp $r.Json 'error_codes' @()) | Select-Object -First 1)
    if ($number -notmatch '^\d{1,10}$') { $number = '' }
    $hint = switch ($number) {
        '7000215' { 'The client secret is wrong. Use its value, not its ID.' }
        '7000222' { 'The client secret has expired. Create a new one and store it with Set-VeeamAwareSecret.ps1.' }
        '700027' { 'The certificate is not uploaded to the app registration, or was removed.' }
        '700024' { "The certificate statement is outside its valid time. Check this server's clock." }
        '700016' { 'There is no app with this clientId in this tenant.' }
        '90002' { 'There is no tenant with this tenantId.' }
        '900023' { 'There is no tenant with this tenantId.' }
        '53003' { 'A Conditional Access policy blocks the app.' }
        default { 'Look the code up in the Microsoft Entra sign-in log (service principal sign-ins).' }
    }
    $later = $r.Code -eq 429 -or $r.Code -ge 500
    throw (New-VASmtpError "Microsoft 365 refused the sign-in ($($r.Code)$(if ($number) { ", AADSTS$number" })). $hint" -Outage:$later -TargetDown:(-not $later))
}

function Send-VAM365Message {
    param([Parameter(Mandatory)]$Settings, [Parameter(Mandatory)][string]$Message)
    $s = $Settings
    $uri = "$script:VAM365Graph/v1.0/users/$([uri]::EscapeDataString($s.Mailbox))/sendMail"
    $body = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($Message))
    foreach ($fresh in $false, $true) {
        $token = Get-VAM365Token -Settings $s -Fresh:$fresh
        $r = Invoke-VAM365 -Uri $uri -Body $body -ContentType 'text/plain' -Headers @{ Authorization = "Bearer $token" } -TimeoutSec $s.TimeoutSec
        if ($r.Code -eq 202) { return }
        if ($r.Code -ne 401) { break }   # 401: the kept token was withdrawn; once more with a new one
    }
    $why = "$(Get-VAProp $r.Json 'error.code' '')"; if ($why -notmatch '^[A-Za-z0-9_.]{1,80}$') { $why = '' }
    $hint = switch ($r.Code) {
        401 { 'The app is not allowed to use Microsoft Graph.' }
        403 { "The app may not send as $($s.From). Check its Mail.Send permission or role assignment; changes can take up to two hours." }
        404 { "No mailbox $($s.Mailbox) was found in this tenant. If its sign-in name (user principal name) differs from its address, set it as mailbox." }
        413 { 'The message is too large.' }
        default { '' }
    }
    $later = $r.Code -eq 429 -or $r.Code -ge 500
    throw (New-VASmtpError "Microsoft 365 did not take the mail ($($r.Code)$(if ($why) { ", $why" })). $hint".Trim() -Outage:$later -TargetDown:($r.Code -in 401, 403, 404))
}

function Get-VAM365ExpiryWarning {
    <# A month's notice before the sign-in certificate runs out, or ''. #>
    param([Parameter(Mandatory)]$Settings, [datetime]$Now = [datetime]::Now)
    if (-not $Settings.Thumbprint) { return '' }
    $c = try { Get-VAM365Certificate $Settings.Thumbprint } catch { return "$($_.Exception.Message)" }   # gone or already expired
    $days = [int][Math]::Floor(($c.NotAfter - $Now).TotalDays)
    if ($days -gt 30) { return '' }
    "the sign-in certificate $(if ($days -lt 1) { 'expires within a day' } else { "expires in $days day$(if ($days -ne 1) { 's' })" }). How to replace it: docs\targets.md, Microsoft 365"
}

function Send-VAM365Event {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Event, $Context)
    $s = Get-VAM365Settings $Target
    if ($Context -and $Context.WhatIf) {
        Write-Output "From: $($s.From)`nTo: $($s.To -join ', ')`nSubject: $(Get-VAEmailSubject $Event)`n`n$(ConvertTo-VAPlainText $Event.report)"
        return
    }
    Send-VAM365Message -Settings $s -Message (New-VAEmailMessage -Event $Event -Settings $s)
}

Register-VATargetType -Type m365 -Description 'E-mail from a Microsoft 365 mailbox (Microsoft Graph, app registration)' `
    -Validate { param($Target, $Context) Get-VAM365Problems (Get-VAM365Settings $Target) } `
    -Wants { param($Target, $Event) Test-VAEmailWants $Target $Event } `
    -Send { param($Target, $Event, $Context) Send-VAM365Event -Target $Target -Event $Event -Context $Context }
