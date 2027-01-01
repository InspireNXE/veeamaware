# A small mail server for the tests, on a free local port (::1, which 'localhost' tries first) in its own runspace. It speaks just enough SMTP, with
# real TLS and a throw-away self-signed certificate, and records what it was told.

function New-TestCertificate {
    param([string]$Name = 'localhost')
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Name", $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $san = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new(); $san.AddDnsName($Name)
    $req.CertificateExtensions.Add($san.Build())
    $c = $req.CreateSelfSigned([datetimeoffset]::UtcNow.AddDays(-1), [datetimeoffset]::UtcNow.AddDays(2))
    # Windows' TLS needs the key in a key container, so take the round trip through a PFX.
    [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($c.Export('Pfx', 'x'), 'x')
}

function Start-FakeSmtp {
    <#
    -Mode starttls | tls | plain. -Auth: what EHLO offers after TLS ('' = nothing). -Replies overrides an answer by
    command, e.g. @{ 'DATA' = '451 later' }; a list is used up one connection at a time. A key can also be a whole
    line, and {line} in an answer quotes the command back. -Hang never answers; -SlowAccept waits before taking a mail.
    #>
    param([string]$Mode = 'starttls', $Certificate, [string]$Auth = 'PLAIN LOGIN', [string]$User = 'u', [string]$Password = 'p', [hashtable]$Replies = @{}, [switch]$Hang, [string]$Inject, [double]$SlowAccept = 0)
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::IPv6Loopback, 0); $listener.Start()
    $log = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $mail = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
            param($listener, $log, $mail, $mode, $cert, $auth, $user, $password, $replies, $hang, $inject, $slow)
            $n = 0
            while ($true) {
                try { $tcp = $listener.AcceptTcpClient() } catch { return }
                $n++
                try {
                    $tcp.ReceiveTimeout = 15000
                    $stream = $tcp.GetStream(); $secure = $false
                    if ($hang) { $log.Enqueue('CONNECT'); Start-Sleep -Seconds 5; continue }
                    $startTls = { $ssl = [System.Net.Security.SslStream]::new($stream, $false); $ssl.AuthenticateAsServer($cert); $ssl }
                    if ($mode -eq 'tls') { $stream = & $startTls; $secure = $true }
                    $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII)
                    $say = { param($t) $b = [System.Text.Encoding]::ASCII.GetBytes("$t`r`n"); $stream.Write($b, 0, $b.Length); $stream.Flush() }
                    $log.Enqueue('CONNECT'); & $say '220 fake ESMTP'
                    while ($null -ne ($line = $reader.ReadLine())) {
                        $log.Enqueue("$(if ($secure) { 'S' } else { 'C' }) $line")
                        $verb = ($line -split '[ :]')[0].ToUpperInvariant()
                        $own = $replies[$verb]
                        if ($own -is [array]) { $own = if ($n -le $own.Count) { $own[$n - 1] } else { $null } }
                        if ($replies[$line]) { $own = $replies[$line] }
                        if ($own) { & $say $own.Replace('{line}', $line); continue }
                        switch ($verb) {
                            'EHLO' {
                                $caps = @('fake') + @(if ($mode -eq 'starttls' -and -not $secure) { 'STARTTLS' }) + @(if ($auth -and ($secure -or $mode -eq 'plain')) { "AUTH $auth" }) + 'SIZE 1000000'
                                for ($i = 0; $i -lt $caps.Count; $i++) { & $say "250$(if ($i -lt $caps.Count - 1) { '-' } else { ' ' })$($caps[$i])" }
                            }
                            'STARTTLS' { & $say "220 go$(if ($inject) { "`r`n$inject" })"; $stream = & $startTls; $secure = $true; $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII) }
                            'AUTH' {
                                $dec = { param($x) [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($x)) }
                                if ($line -like 'AUTH PLAIN *') { $got = (& $dec $line.Substring(11)).Split([char]0)[1, 2] }
                                else { & $say '334 VXNlcm5hbWU6'; $a = & $dec $reader.ReadLine(); & $say '334 UGFzc3dvcmQ6'; $raw = $reader.ReadLine(); $got = @($a, (& $dec $raw)); if ($replies['PASS']) { & $say $replies['PASS'].Replace('{line}', $raw); continue } }
                                if ($got[0] -ceq $user -and $got[1] -ceq $password) { & $say '235 ok' } else { & $say '535 5.7.8 bad credentials' }
                            }
                            'DATA' {
                                & $say '354 go'; $sb = [System.Text.StringBuilder]::new()
                                while (($l = $reader.ReadLine()) -ne '.') { if ($null -eq $l) { break }; if ($l.StartsWith('..')) { $l = $l.Substring(1) }; $null = $sb.Append($l).Append("`n") }
                                if ($replies['DROP']) { $tcp.Close(); break }
                                if ($slow) { Start-Sleep -Milliseconds (1000 * $slow) }
                                $mail.Enqueue($sb.ToString()); & $say $(if ($replies['END']) { $replies['END'] } else { '250 queued' })
                            }
                            'QUIT' { & $say '221 bye' }
                            default { & $say '250 ok' }
                        }
                    }
                }
                catch { $log.Enqueue("ERR $($_.Exception.GetBaseException().Message)") }
                finally { $tcp.Dispose() }
            }
        }).AddArgument($listener).AddArgument($log).AddArgument($mail).AddArgument($Mode).AddArgument($Certificate).AddArgument($Auth).AddArgument($User).AddArgument($Password).AddArgument($Replies).AddArgument([bool]$Hang).AddArgument($Inject).AddArgument($SlowAccept)
    $null = $ps.BeginInvoke()
    [pscustomobject]@{ Port = $listener.LocalEndpoint.Port; Log = $log; Mail = $mail; Listener = $listener; Shell = $ps }
}

function Stop-FakeSmtp { param($Server) $Server.Listener.Stop(); $null = $Server.Shell.BeginStop($null, $null) }

function Read-TestMail {
    <# A received message as { Headers, Text, Html }, decoded the way a mail client would. #>
    param([string]$Raw)
    $head, $rest = $Raw -split "`n`n", 2
    $h = [ordered]@{}
    foreach ($l in ($head -replace "`n[ \t]+", ' ') -split "`n") { $k, $v = $l -split ': ', 2; $h[$k] = $v }
    $h['Subject'] = [regex]::Replace(($h['Subject'] -replace '\?=\s+=\?', '?==?'), '=\?utf-8\?B\?([^?]*)\?=', { [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($args[0].Groups[1].Value)) })
    $b = [regex]::Match($h['Content-Type'], 'boundary="([^"]+)"').Groups[1].Value
    $bodies = @($rest -split "(?m)^--$([regex]::Escape($b))(?:--)?\n?" | Where-Object { $_.Trim() } | ForEach-Object {
            [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((($_ -split "`n`n", 2)[1] -replace '\s', ''))) })
    [pscustomobject]@{ Headers = $h; Text = $bodies[0]; Html = $bodies[1] }
}

function Start-FakeM365 {
    <#
    Stands in for Microsoft's sign-in service and Graph on a free local port. Records each request as
    { Path, Type, Auth, Body } and answers sign-ins and sendMail from $Login and $Mail, lists of
    @{ Code; Body; Retry } used up one request at a time (the last one stays).
    #>
    param([object[]]$Login = @(@{ Code = 200; Body = '{"token_type":"Bearer","expires_in":3599,"access_token":"tok-{n}"}' }), [object[]]$Mail = @(@{ Code = 202; Body = '' }))
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $http = [System.Net.HttpListener]::new(); $http.Prefixes.Add("http://localhost:$port/"); $http.Start()
    $seen = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
            param($http, $seen, $login, $mail)
            $n = @{ login = 0; mail = 0 }
            while ($http.IsListening) {
                try { $c = $http.GetContext() } catch { return }
                $r = $c.Request
                $body = [System.IO.StreamReader]::new($r.InputStream).ReadToEnd()
                $seen.Enqueue([pscustomobject]@{ Path = $r.RawUrl; Type = $r.ContentType; Auth = "$($r.Headers['Authorization'])"; Body = $body })
                $kind = if ($r.RawUrl -like '*/oauth2/v2.0/token') { 'login' } else { 'mail' }
                $list = @(if ($kind -eq 'login') { $login } else { $mail })
                $a = $list[[Math]::Min($n[$kind], $list.Count - 1)]; $n[$kind]++
                $c.Response.StatusCode = $a.Code; $c.Response.ContentType = 'application/json'
                if ($a.Retry) { $c.Response.Headers['Retry-After'] = "$($a.Retry)" }
                if ($a.Location) { $c.Response.Headers['Location'] = $a.Location }
                $b = [System.Text.Encoding]::UTF8.GetBytes("$($a.Body)".Replace('{n}', "$($n[$kind])"))
                $c.Response.OutputStream.Write($b, 0, $b.Length); $c.Response.Close()
            }
        }).AddArgument($http).AddArgument($seen).AddArgument($Login).AddArgument($Mail)
    $null = $ps.BeginInvoke()
    [pscustomobject]@{ Url = "http://localhost:$port"; Seen = $seen; Http = $http; Shell = $ps }
}

function Stop-FakeM365 { param($Server) $Server.Http.Close(); $null = $Server.Shell.BeginStop($null, $null) }
