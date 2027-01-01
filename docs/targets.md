# Targets

A target is somewhere VeeamAware sends notifications. The installer adds and removes them for you; this page covers the details and what you can set by hand in `config\config.json`.

**On this page:** [Target types](#target-types) · [Options for every target](#options-for-every-target) · [More than one channel](#more-than-one-channel) · [Discord](#discord) · [Microsoft Teams](#microsoft-teams) · [E-mail](#e-mail) · [Microsoft 365](#microsoft-365) · [Generic webhook](#generic-webhook) · [Testing](#testing)

## Target types

| Type | What it does |
|---|---|
| `discord` | Embeds with status badges, coloured tables, mentions, threads |
| `teams` | An Adaptive Card in a Teams channel. Times show in each reader's time zone. |
| `email` | HTML mail with a plain-text copy, over SMTP. Times are the backup server's (UTC in the plain-text copy). |
| `m365` | The same mail, sent from a Microsoft 365 mailbox with an app registration |
| `webhook` | POSTs the event as JSON to any URL: n8n, Home Assistant, Power Automate, your own API |
| *plugins* | Any `.ps1` in `plugins\targets\`. See [Writing a target](writing-a-target.md). |

The top-level `discord` block in the config is the target named `discord`. Every other target goes under `"targets": [...]`. The examples in `config.example.json` ship disabled.

A target with a setting that can't work (a bad URL, an unknown type, a missing secret file, a plugin that didn't load, the example's `replace-me` URL) is skipped and logged as a warning on every run; the other targets keep working. The same goes for a digest that names a target that doesn't exist. Only a config with no usable target at all stops VeeamAware. `Test-VeeamAwareTarget.ps1` and the installer show these warnings too.

## Options for every target

| Option | Default | Notes |
|---|---|---|
| `minSeverity` | `info` (`email` and `m365`: `warning`) | `info` / `warning` / `critical` |
| `kinds` | `["*"]` | Any of `session`, `malware`, `repository`, `analyzer`, `authorization`, `health`, `digest` |
| `includeResolved` | `true` | Send "problem cleared" events |
| `includeDeferred` | `false` | Also send sessions that routing sends to the digest, as they finish |
| `enabled` | `true` | Also works on the top-level `discord` block |

In the installer, **Targets → w** changes what a target gets: everything, warnings and failures, failures only, or only server health.

**Only stopped services, stuck jobs and a failing watcher:** choose *Only server health*, or set `"kinds": ["health"]` and `"minSeverity": "warning"`. Such a target gets no job reports, security or storage alerts, or digests. The digest is also what reports failing targets and a Microsoft 365 certificate about to expire, so leave at least one target that gets it.

## More than one channel

Add as many targets as you like, of any type, each with a unique `name`. For example, a second Discord channel that only gets failures and pings the on-call role:

```json
"targets": [
  { "type": "discord", "name": "oncall", "webhookUrl": "https://discord.com/api/webhooks/…",
    "minSeverity": "critical", "username": "VeeamAware",
    "mentions": { "onFailure": ["<@&123456789012345678>"] } }
]
```

To send a digest to just one channel, list its name in the digest's `targets` (see [Digests](configuration.md#digests)).

## Discord

Create the webhook in Discord: channel settings → **Integrations** → **Webhooks** → **New Webhook**, then copy its URL.

Every `discord.*` setting also works on a Discord entry in `targets`, so each channel can be set up separately: `threadId`, `username`, `avatarUrl`, `mentions`, `statusBadges`, `ansiColors`. See [Common settings](configuration.md#common-settings).

Messages post as **VeeamAware** unless you set `username`. The installer asks for it as **Posts as** when you add a Discord target. That is separate from the target's **Label** (its `name`), which only rules and digests use and which never shows in the channel.

### Mentions

Discord only notifies people loudly when they're mentioned. Each Discord target can ping on failures, warnings, successes and security alerts (malware, analyzer findings, four-eyes requests):

```json
"mentions": { "onFailure": ["<@&123456789012345678>"], "onSecurity": ["<@&123456789012345678>", "@here"] }
```

- `<@&id>` is a role, `<@id>` a user; `@here` and `@everyone` work too. To get an id, turn on Developer Mode in Discord, then right-click the role or user → **Copy ID**.
- The installer asks for failure and security mentions when you add a Discord target. Re-run it and choose **Targets → m** to change them.
- A routing rule can add more for its own jobs. See [Routing](configuration.md#routing).

## Microsoft Teams

1. In Teams, open the channel's **⋯** menu, choose **Workflows**, then **Post to a channel when a webhook request is received**. Finish the wizard and copy the URL.
2. Add it with the installer, or by hand: `{ "type": "teams", "name": "teams", "url": "https://…", "minSeverity": "warning" }`
3. Run `C:\VeeamAware\Test-VeeamAwareTarget.ps1 -Target teams`.

Workflow webhooks can't @mention people, so Teams has no `mentions` option. Long reports are shortened to fit Teams' 28 KB limit.

## E-mail

The installer asks for everything, signs in to check it, and encrypts the password. By default a mail goes out for warnings, failures, recoveries and digests, but not for every successful job.

With your own mail server:

```json
{ "type": "email", "name": "mail", "server": "mail.example.com", "security": "starttls",
  "username": "veeam@example.com", "passwordFile": "secrets\\mail-password.json",
  "from": "veeam@example.com", "to": ["backup-team@example.com"] }
```

Through a relay that trusts the backup server's IP address, such as a Microsoft 365 connector, without a password:

```json
{ "type": "email", "name": "mail", "server": "example-com.mail.protection.outlook.com",
  "security": "starttls", "port": 25,
  "from": "veeam@example.com", "to": ["backup-team@example.com"] }
```

| Option | Default | Notes |
|---|---|---|
| `server` | | Required |
| `security` | `starttls` | `starttls`, `tls` (encrypted from the start) or `none`. With `starttls` the mail isn't sent if the server doesn't offer it. |
| `port` | `587` / `465` / `25` | For `starttls` / `tls` / `none` |
| `username`, `passwordFile` | | Leave both out for a relay. Create the file with `C:\VeeamAware\Set-VeeamAwareSecret.ps1 -Path secrets\mail-password.json`. |
| `from`, `to` | | Required. `to` takes several addresses. |
| `fromName` | `VeeamAware` | The name shown as the sender |
| `certificateSha256` | | Trust exactly this server certificate, for a self-signed one. The installer offers to fill it in. |
| `allowUntrustedCertificate` | `false` | `true` accepts any certificate, so nothing needs updating on renewal. The connection is still encrypted, but nothing proves it's your server: someone on the network could pose as it and read the password. Prefer `certificateSha256`, which also wins if both are set. |
| `timeoutSeconds` | `30` | |

- **The password** is encrypted with DPAPI, readable only on this machine by SYSTEM and Administrators, and never sent without TLS. An administrator of the backup server can still recover it, so use an account that only sends these mails.
- **When a certificate trusted by `certificateSha256` is renewed**, mail stops until you approve the new one: run `C:\VeeamAware\Test-VeeamAwareTarget.ps1 -Target mail` as administrator. It shows both fingerprints, asks, saves your answer and sends a test. A certificate from a public authority, or one whose issuer is in the server's Trusted Root Certification Authorities, needs no fingerprint and survives renewals.
- **Relays** usually listen on port 25, so set `port` when you use `starttls`. For one that doesn't support encryption, use `security: none`; the mail itself then travels unencrypted.
- **After a refused sign-in** VeeamAware waits 30 minutes before it tries again, so that a wrong password doesn't lock the account. Changing the account or server settings, or saving the password again, ends the wait, and so does a successful `Test-VeeamAwareTarget.ps1`.
- If the server refuses some of the recipients, the others still get the mail, and the log and the digest name the refused ones.
- **Microsoft 365** usernames and passwords aren't supported, because Microsoft is switching that sign-in off. Use a connector as above, or the [`m365`](#microsoft-365) target.
- Subjects start with `[VeeamAware]`, for inbox rules. Alerts, reminders and recoveries about the same problem carry a shared reference, so many mail programs group them.

## Microsoft 365

Sends from a mailbox in your tenant without a connector. VeeamAware signs in as an app, not as a user, so no password or MFA is involved. If you already have a connector for this server's IP address, [`email`](#e-mail) is simpler.

```json
{ "type": "m365", "name": "m365", "tenantId": "…", "clientId": "…", "certificateThumbprint": "…",
  "from": "veeam@contoso.com", "to": ["backup-team@contoso.com"] }
```

**1. Create the app.** In the [Microsoft Entra admin center](https://entra.microsoft.com): **App registrations** → **New registration**, any name, one tenant, no redirect URI. Note the **Application (client) ID** and **Directory (tenant) ID**.

**2. Allow it to send, from one mailbox only.** Don't add the *Mail.Send* permission in Entra: that lets the app send as anybody in the company, and it overrides the limit below. Instead, connect with [Exchange Online PowerShell](https://learn.microsoft.com/powershell/exchange/connect-to-exchange-online-powershell) as an Exchange administrator and run, with your own values:

```powershell
# Both IDs are on the app's page under Enterprise applications. The Object ID there is not the one under App registrations.
New-ServicePrincipal -AppId <application id> -ObjectId <object id> -DisplayName 'VeeamAware mail'
New-ManagementScope -Name 'VeeamAware mailbox' -RecipientRestrictionFilter "PrimarySmtpAddress -eq 'veeam@contoso.com'"
New-ManagementRoleAssignment -App <application id> -Role 'Application Mail.Send' -CustomResourceScope 'VeeamAware mailbox'

Test-ServicePrincipalAuthorization -Identity <application id> -Resource veeam@contoso.com      # InScope: True
Test-ServicePrincipalAuthorization -Identity <application id> -Resource someone@contoso.com    # InScope: False
```

If Exchange asks for it, run `Enable-OrganizationCustomization` once, wait until it has taken effect, and repeat the command that failed.

Microsoft takes 30 minutes to 2 hours to apply changes, so a first test can fail with *403*. The test command above answers at once. See [Microsoft's guide](https://learn.microsoft.com/exchange/permissions-exo/application-rbac).

**3. Add the target in the installer** and choose how the app signs in:

- **Certificate (recommended).** The installer makes one whose key can't be exported from this server and shows you the file to upload under **Certificates & secrets**. It's valid for two years; the digest reminds you in the last month.
- **Client secret.** Encrypted like the other secrets. Note when it expires, because VeeamAware can't see the date.

| Option | Default | Notes |
|---|---|---|
| `tenantId`, `clientId` | | Required |
| `certificateThumbprint` or `secretFile` | | Exactly one of them. The certificate must be in the computer's Personal store (`LocalMachine\My`). |
| `from`, `to` | | Required. `from` is the mailbox; `to` takes several addresses. |
| `mailbox` | `from` | The mailbox's sign-in name (user principal name), if it differs from its address |
| `timeoutSeconds` | `60` | |

- Sent mails appear in the mailbox's *Sent Items*. Undeliverable notices for wrong addresses arrive in its inbox, not in VeeamAware's log.
- Removing a target leaves its certificate in the computer's Personal store.
- Only the worldwide Microsoft 365 cloud is supported, not the US government or China ones.

**Replacing the certificate** before it expires, in an elevated PowerShell 7 window:

```powershell
$new = New-SelfSignedCertificate -Subject 'CN=VeeamAware mail' -CertStoreLocation Cert:\LocalMachine\My -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 -KeyUsage DigitalSignature -HashAlgorithm SHA256 -NotAfter (Get-Date).AddYears(2)
[IO.File]::WriteAllBytes((Join-Path ([Environment]::GetFolderPath('Desktop')) 'veeamaware-mail.cer'), (Get-Item "Cert:\LocalMachine\My\$($new.Thumbprint)").RawData)
$new.Thumbprint
```

1. Upload the file from your desktop under **Certificates & secrets**, next to the old one.
2. Put the new thumbprint in `certificateThumbprint` in `config\config.json`, and run `C:\VeeamAware\Test-VeeamAwareTarget.ps1 -Target m365`.
3. When the test mail arrives, delete the old certificate in Entra and from the computer's Personal store.

## Generic webhook

```json
{ "type": "webhook", "name": "n8n", "url": "https://n8n.example.com/webhook/veeam",
  "minSeverity": "warning", "tokenFile": "secrets\\n8n-token.json", "signingSecretFile": "secrets\\n8n-hmac.json",
  "headers": { "X-Env": "prod" } }
```

Store the token and signing secret with `C:\VeeamAware\Set-VeeamAwareSecret.ps1 -Path secrets\n8n-token.json`. They're encrypted with DPAPI and can only be read on this machine.

### The event body

Each request's body is one event (`veeamaware.event/v1`):

- `schema` and `id`
- `kind`: `session` / `malware` / `repository` / `analyzer` / `authorization` / `health` / `digest` / `test`
- `severity`: `info` / `success` / `warning` / `critical`
- `status`, `title`, `text` (plain) and `markdown`
- `fingerprint`: a stable key for "the same problem", e.g. `vbr/<server>/job/<jobId>`
- `resolved`, `deferred`, `occurredAt` and `source`
- `details`: structured data such as per-object results, byte counts and repository space. Cards sent by the preview and sample tools have `details.sample: true` and a fingerprint starting with `sample:`, so they never open or close a real incident.
- `report`: the neutral layout that chat targets render (`veeamaware.report/v1`). It can be `null`.

### Headers

- `X-VeeamAware-Event: <kind>` and `X-VeeamAware-Delivery: <id>` on every request
- `Authorization: Bearer …` with `tokenFile`
- `X-VeeamAware-Timestamp: <unix seconds>` on every request.
- `X-VeeamAware-Signature: sha256=<hex HMAC-SHA256 of "<timestamp>.<raw body>">` with `signingSecretFile`. To verify, recompute it from the timestamp header, a dot and the raw body, compare in constant time, and refuse requests whose timestamp is more than about 5 minutes old. That stops replays.

A target with `tokenFile` or `signingSecretFile` must use `https://`. Plain `http://` is only accepted on the local network: `localhost`, private IPv4 addresses, IPv6 loopback, unique-local (`fc00::/7`) and link-local addresses, single-label names and `.local` names. For any other host (an internal name such as `hooks.corp.example`), set `"allowHttp": true` on the target to allow it anyway. Otherwise the target is skipped with a warning.

Deliveries are retried on 429 and 5xx, and one failing target never blocks the others. While a target of any type keeps failing, the digest says so, on the targets that still work.

## Testing

```powershell
C:\VeeamAware\Test-VeeamAwareTarget.ps1                   # a test message to every target
C:\VeeamAware\Test-VeeamAwareTarget.ps1 -Target oncall    # just one
C:\VeeamAware\Test-VeeamAwareTarget.ps1 -WhatIf           # print the payloads instead of sending
C:\VeeamAware\Test-VeeamAwareTarget.ps1 -ListTypes        # installed types, and any plugin that failed to load
pwsh -File C:\VeeamAware\tools\New-SampleCards.ps1 -Send  # every kind of card, with made-up data
```
