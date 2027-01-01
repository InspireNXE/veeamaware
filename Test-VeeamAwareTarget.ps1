#Requires -Version 7.2
<#
.SYNOPSIS
Checks every configured target (or the named ones) without creating real alerts.

Chat and mail targets (discord, teams, email) get a "VeeamAware is connected" message; webhooks get a kind="test" event
(schema veeamaware.event/v1). Plugin types may run their own check. -WhatIf prints the payloads instead.
-ListTypes shows the target types that are installed.

When a mail server's certificate changed (renewed), it shows the new one and asks whether to trust it; -NoPrompt
doesn't ask.

Exit code = number of targets that failed.
#>
[CmdletBinding()]
param([string]$ConfigPath, [string[]]$Target, [string]$SourceText, [switch]$WhatIf, [switch]$ListTypes, [switch]$NoPrompt)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'src\VeeamAware.psm1') -Force

if ($ListTypes) {
    Get-VATargetType | ForEach-Object { [pscustomobject]@{ Type = $_.Type; Description = $_.Description; Source = $_.Source } } | Format-Table -AutoSize
    foreach ($e in Get-VAPluginErrors) { Write-Host "[fail] plugin $e" -ForegroundColor Red }
    exit @(Get-VAPluginErrors).Count
}

$cfgArgs = @{}; if ($ConfigPath) { $cfgArgs.Path = $ConfigPath }
$config = Get-VAConfig @cfgArgs
foreach ($w in @(Get-VAConfigWarnings)) { Write-Host "[warn] $w" -ForegroundColor Yellow }
$failed = 0
$chosen = @(Get-VATargets $config | Where-Object { -not $Target -or $Target -contains $_.name })
$unknown = @($Target | Where-Object { $_ -and $_ -notin @(Get-VATargets $config | ForEach-Object { "$($_.name)" }) })
foreach ($u in $unknown) { Write-Host "  No enabled target named '$u'." -ForegroundColor Red; $failed++ }
if (-not $chosen.Count -and -not $unknown.Count) { Write-Host '  No targets to test.' -ForegroundColor Yellow }

$canAsk = -not $NoPrompt -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
function Approve-Certificate($Target, $Exception) {
    # $true when the user trusts the certificate the mail server shows now; the choice is saved.
    $new = $Exception.Data['CertSha256']
    if (-not $new -or "$($Target.type)" -ne 'email') { return $false }
    $old = Get-VATargetOption $Target 'certificateSha256' ''
    Write-Host "  The certificate of $($Target.server) $(if ($old) { 'has changed' } else { 'is not trusted' })." -ForegroundColor Yellow
    if ($old) { Write-Host "    trusted until now: $old" }
    Write-Host "    shown now:         $new"
    $valid = [bool]$Exception.Data['CertValid']
    if ($valid) { Write-Host '  Windows trusts the new one by itself, so no fingerprint is needed any more, for later renewals either.' }
    else { Write-Host '  Compare it with the certificate on the mail server first: somebody posing as that server would look the same.' }
    if (-not $canAsk) { Write-Host '  Run Test-VeeamAwareTarget.ps1 in a console to approve it.'; return $false }
    if ((Read-Host $(if ($valid) { '  Drop the old fingerprint and use the normal check? (y/n) [n]' } else { '  Trust the new certificate? (y/n) [n]' })).Trim() -notin 'y', 'yes') { return $false }
    $path = if ($ConfigPath) { $ConfigPath } else { Resolve-VAPath 'config\config.json' }
    $sha = if ($valid) { '' } else { $new }
    Set-VASetupCertificate -Path $path -Name $Target.name -Sha256 $sha
    $Target['certificateSha256'] = $sha
    if ($valid) { $Target['allowUntrustedCertificate'] = $false }
    Write-Host "  Saved to $path." -ForegroundColor Green
    $true
}

foreach ($t in $chosen) {
    try {
        try { $out = @(Test-VATarget -Config $config -Target $t -SourceText $SourceText -WhatIf:$WhatIf) }
        catch {
            if (-not (Approve-Certificate $t $_.Exception)) { throw }
            $out = @(Test-VATarget -Config $config -Target $t -SourceText $SourceText)
        }
        if ($WhatIf) { Write-Host "----- $($t.type) target '$($t.name)' would receive:"; $out | ForEach-Object { Write-Host $_ } }
        $warned = @($out | Where-Object { $_ -is [System.Management.Automation.PSCustomObject] } | ForEach-Object { Get-VAProp $_ 'TargetWarning' } | Where-Object { $_ })
        foreach ($w in $warned + @(if ("$($t.type)" -eq 'm365') { Get-VAM365ExpiryWarning (Get-VAM365Settings $t) }) | Where-Object { $_ }) { Write-Host "  Target '$($t.name)': $w" -ForegroundColor Yellow }
        if (-not $WhatIf) { Set-VATargetResult -Target $t.name -ErrorText ($warned -join '; ') }   # what the digest says about it
        if ($WhatIf) { Write-Host "  Built a test message for $($t.type) target '$($t.name)' (WhatIf: nothing sent)." -ForegroundColor Green }
        else { Write-Host "  Sent a test message to $($t.type) target '$($t.name)'." -ForegroundColor Green }
    }
    catch {
        $failed++
        Write-Host "  Could not reach $($t.type) target '$($t.name)': $($_.Exception.Message)" -ForegroundColor Red
    }
}
exit $failed
