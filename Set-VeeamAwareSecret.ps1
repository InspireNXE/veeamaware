#Requires -Version 7.2
#Requires -RunAsAdministrator
<#
.SYNOPSIS
Stores a target secret encrypted with DPAPI (machine scope) under secrets\.

.EXAMPLE
.\Set-VeeamAwareSecret.ps1 -Path secrets\n8n-token.json      # bearer token  -> webhook target "tokenFile"
.\Set-VeeamAwareSecret.ps1 -Path secrets\n8n-hmac.json       # HMAC secret   -> webhook target "signingSecretFile"
.\Set-VeeamAwareSecret.ps1 -Path secrets\mail-password.json  # mail password -> email target "passwordFile"
.\Set-VeeamAwareSecret.ps1 -Path secrets\m365-secret.json    # client secret -> m365 target "secretFile"
#>
param(
    [Parameter(Mandatory)][string]$Path,
    [switch]$Credential
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'src\VeeamAware.psm1') -Force
$full = Resolve-VAPath $Path
if ($Credential) {
    Save-VACredential -Credential (Get-Credential -Message 'Account VeeamAware signs in with') -Path $full
}
else {
    Save-VASecret -Secret (Read-Host -AsSecureString 'Secret value') -Path $full
}
Write-Host "Saved $full. Reference it from the target as tokenFile / signingSecretFile (webhook), passwordFile (email) or secretFile (m365): `"$($Path -replace '\\', '\\')`""
