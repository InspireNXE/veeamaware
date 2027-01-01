# Server health, checked by the watcher on every pass:
#
#   services   Veeam services (and the configuration database) that should be running but have been stopped
#              for longer than firstAlertAfterMinutes. The wait hides reboots and service restarts.
#   sessions   job sessions that appear stuck: running far longer than the job usually takes, or with no
#              progress for a long time.
#   watcher    the watcher itself failing several runs in a row (VBR unreachable, bad credentials...).
#
# All of these stay quiet while Veeam is being upgraded (a Veeam installer is running, or VBR's version
# changed a few minutes ago) and while maintenance mode is on (Set-VeeamAwareMaintenance.ps1).
#
# The checks are plain functions over snapshots (services, sessions, signals) and the "health" part of the
# state, so the tests can drive them without a server. They return the events to send; the watcher sends
# them and saves the state.

function New-VAHealthState {
    [ordered]@{
        serviceDownSince  = [ordered]@{}   # service name -> first seen not running (UTC ISO)
        servicesAlerted   = @()            # services in the current outage (alerted, not yet back up for backUpFor)
        servicesAlertedAt = $null          # when the alert or the last reminder went out
        servicesReminders = 0
        servicesUpSince   = $null          # every alerted service running again since then
        servicesOutageSince = $null        # when the first alerted service went down
        serviceStarts     = [ordered]@{}   # service name -> { tries: [ISO], error, since, why, pending } (services.autoStart)
        sessionProgress   = [ordered]@{}   # running session id -> { p: progress signature, at: when it last changed }
        stuckAlerted      = @()            # session ids an "appears stuck" alert was sent for
        stuckSent         = @()            # the same, kept after the session ends so its report can resolve the alert (last 200)
        watchFailures     = 0              # watcher runs failed in a row
        watchFailingSince = $null
        watchLastError    = $null
        watchAlerted      = $false
        watchAlertedAt    = $null
        watchReminders    = 0
        vbrVersion        = $null
        upgradeSince      = $null          # when an upgrade signal was first seen (cleared when it goes away)
        quietUntil        = $null          # alerts stay quiet until then (after an upgrade finished)
        maintenanceUntil  = $null
        maintenanceReason = $null
        staleAlertedAt    = $null          # when the post-job hook last said the watcher had stopped running
    }
}

function ConvertTo-VAHealthState {
    <# Fills in missing keys and turns the DateTime values ConvertFrom-Json produces back into ISO strings. #>
    param($Health)
    $h = New-VAHealthState
    if ($Health -is [System.Collections.IDictionary]) { foreach ($k in @($Health.Keys)) { $h[$k] = $Health[$k] } }
    foreach ($k in 'serviceDownSince', 'sessionProgress', 'serviceStarts') { if ($h[$k] -isnot [System.Collections.IDictionary]) { $h[$k] = [ordered]@{} } }
    foreach ($k in 'servicesAlerted', 'stuckAlerted', 'stuckSent') { $h[$k] = @($h[$k] | Where-Object { $_ } | ForEach-Object { "$_" }) }
    # A stored time that cannot be read (another calendar's year) counts as not set: the checks subtract these from now.
    $time = { param($v) $v = ConvertTo-VAIsoString $v; if (ConvertTo-VADate $v) { $v } else { $null } }
    foreach ($k in @($h.serviceDownSince.Keys)) {
        $v = & $time $h.serviceDownSince[$k]
        if ($v) { $h.serviceDownSince[$k] = $v } else { $h.serviceDownSince.Remove($k) }
    }
    foreach ($k in @($h.serviceStarts.Keys)) {
        $e = $h.serviceStarts[$k]
        if ($e -isnot [System.Collections.IDictionary]) { $h.serviceStarts.Remove($k); continue }
        $e['tries'] = @($e['tries'] | ForEach-Object { & $time $_ } | Where-Object { $_ })
        $e['since'] = & $time $e['since']
        foreach ($d in 'error', 'why', 'pending') { if (-not $e.Contains($d)) { $e[$d] = $null } }
    }
    foreach ($k in @($h.sessionProgress.Keys)) {
        $p = $h.sessionProgress[$k]
        if ($p -is [System.Collections.IDictionary]) { foreach ($d in 'at', 'ra', 's', 'm') { if ($p.Contains($d)) { $p[$d] = & $time $p[$d] } } } else { $h.sessionProgress.Remove($k) }
    }
    foreach ($k in 'watchFailingSince', 'watchAlertedAt', 'servicesAlertedAt', 'servicesUpSince', 'servicesOutageSince', 'upgradeSince', 'quietUntil', 'maintenanceUntil', 'staleAlertedAt') { $h[$k] = & $time $h[$k] }
    $h.watchFailures = [int]$h.watchFailures
    $h.watchReminders = [int]$h.watchReminders
    $h.servicesReminders = [int]$h.servicesReminders
    $h.watchAlerted = [bool]$h.watchAlerted
    return $h
}

function Get-VAIso { param([datetimeoffset]$Date) $Date.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }

function Save-VAHealthState {
    <#
    Saves the watcher's health state. Keys other processes own are left alone: maintenance* belong to
    Set-VeeamAwareMaintenance.ps1, staleAlertedAt to the post-job worker.
    #>
    param([Parameter(Mandatory)]$Health)
    $h = $Health
    Update-VAState {
        param($s)
        foreach ($k in @($h.Keys)) { if ($k -notlike 'maintenance*' -and $k -ne 'staleAlertedAt') { $s.health[$k] = $h[$k] } }
    } | Out-Null
}

function Get-VAWatcherStaleEvent {
    <#
    For the post-job worker: an alert when the watcher has not completed a run for max(30, 3 x interval)
    minutes (scheduled task disabled, deleted or failing to start), at most once a day. $null otherwise.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$State, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    $w = $Config.watch
    if (-not $w.enabled -or -not (Get-VAProp $w 'health.enabled' $true)) { return $null }
    $last = ConvertTo-VADate $State.lastWatchUtc
    if (-not $last) { return $null }
    $limit = [Math]::Max(30, 3 * [int]$w.intervalMinutes)
    if (($Now - $last).TotalMinutes -lt $limit) { return $null }
    $h = ConvertTo-VAHealthState $State.health
    $maint = ConvertTo-VADate $h.maintenanceUntil
    if ($maint -and $maint -gt $Now) { return $null }
    # The watcher skips its VBR checks while Veeam upgrades, so it completes no runs then; not a fault.
    $settle = ConvertTo-VADate $h.quietUntil
    # upgradeSince only counts while younger than upgrade.maxHours: a watcher that died mid-upgrade must still be reported.
    $upSince = ConvertTo-VADate $h.upgradeSince
    $upMax = [double](Get-VAProp $w 'health.upgrade.maxHours' 6)
    if (($upSince -and ($Now - $upSince).TotalHours -lt $upMax) -or ($settle -and $settle -gt $Now)) { return $null }
    $prev = ConvertTo-VADate $h.staleAlertedAt
    if ($prev -and ($Now - $prev).TotalHours -lt 24) { return $null }
    $ago = Format-VADuration ($Now - $last)
    $report = New-VAReport -Header 'Watcher' -Title 'VeeamAware Watch' -Status warning -Icon (Get-VAStatusInfo 'Warning').Emoji -Label 'NOT RUNNING' `
        -Summary @((New-VATimePart $last $(if (($Now - $last).TotalHours -ge 20) { 'f' } else { 't' }) 'last run '); "$ago ago") `
        -Facts @(New-VAFact 'Scheduled task' '\VeeamAware\VeeamAware Watch') `
        -Note 'Check the task in Task Scheduler. Until it runs, agent sessions, malware, repository, analyzer and health checks and digests wait.' `
        -Timestamp $Now
    New-VAEvent -Kind health -Severity warning -Status 'WatcherStale' -Title "VeeamAware watcher not running on $env:COMPUTERNAME" `
        -Text "The watcher last completed a run $ago ago ($($last.ToString('u')))." -Fingerprint (Get-VAFingerprint 'health' 'watcher') `
        -Report $report -Mention Warning -Details ([ordered]@{ check = 'watcherStale'; lastWatchUtc = $State.lastWatchUtc; minutes = [int]($Now - $last).TotalMinutes })
}

function Set-VAMaintenance {
    <# Turns maintenance mode on until $Until (health alerts quiet), or off with -Off. Returns the health state. #>
    param([datetimeoffset]$Until, [string]$Reason, [switch]$Off)
    $u = if ($Off) { $null } else { Get-VAIso $Until }
    $r = if ($Off) { $null } else { $Reason }
    Update-VAState { param($s) $s.health.maintenanceUntil = $u; $s.health.maintenanceReason = $r; $s.health }
}

# ---- Snapshots (the only parts that touch the machine) ----------------------------------------------------

function Get-VAServiceSnapshot {
    <#
    The services to watch: those matching services.include (name or display name), not services.exclude, and
    set to start automatically; plus services.required, which are reported as Missing when not installed.
    #>
    param($Settings)
    $include = @(Get-VAProp $Settings 'include' @('Veeam*'))
    $exclude = @(Get-VAProp $Settings 'exclude' @())
    $required = @(Get-VAProp $Settings 'required' @())
    $out = [System.Collections.Generic.List[object]]::new()
    $found = @{}
    foreach ($svc in @(Get-Service -ErrorAction SilentlyContinue)) {
        $name = "$($svc.Name)"; $display = "$($svc.DisplayName)"
        $isRequired = @($required | Where-Object { Test-VANameMatch $name $_ }).Count -gt 0
        $included = @($include | Where-Object { (Test-VANameMatch $name $_) -or (Test-VANameMatch $display $_) }).Count -gt 0
        $excluded = @($exclude | Where-Object { (Test-VANameMatch $name $_) -or (Test-VANameMatch $display $_) }).Count -gt 0
        $auto = "$($svc.StartType)" -like 'Automatic*'
        if (-not ($isRequired -or ($included -and $auto -and -not $excluded))) { continue }
        $found[$name] = $true
        $out.Add([pscustomobject]@{ Name = $name; DisplayName = $display; Status = "$($svc.Status)"; StartType = "$($svc.StartType)" })
    }
    foreach ($r in $required) {
        if ($r -notmatch '[*?]' -and -not $found.ContainsKey($r)) {
            $out.Add([pscustomobject]@{ Name = $r; DisplayName = $r; Status = 'Missing'; StartType = '' })
        }
    }
    return $out.ToArray()
}

function Get-VAVbrVersion {
    <# VBR's version, from the Veeam Backup Service executable (works while VBR itself is down). #>
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name='VeeamBackupSvc'" -ErrorAction Stop
        if (-not $svc -or -not $svc.PathName) { return $null }
        $exe = if ($svc.PathName -match '^"([^"]+)"') { $Matches[1] } else { ($svc.PathName -split '\s+(?=-|/)')[0] }
        if (-not (Test-Path -LiteralPath $exe)) { return $null }
        $v = (Get-Item -LiteralPath $exe).VersionInfo
        $ver = if ($v.ProductVersion) { "$($v.ProductVersion)" } else { "$($v.FileVersion)" }
        return ($ver -split '\s')[0]
    }
    catch { return $null }
}

function Get-VAUpgradeSignals {
    <#
    Signs that Veeam is being installed or upgraded right now:
      Installers    processes named like upgrade.processNames; msiexec/setup processes whose path or command
                    line mentions Veeam; and setup-like programs (or anything run from a CD/ISO drive) signed
                    by Veeam, which catches Setup.exe on a mounted VBR ISO whose path says nothing about Veeam
      MsiInProgress Windows Installer is in the middle of an installation (any product)
      MsiService    the Windows Installer service is running (it starts for an install and stops when idle)
      Version       VBR's current version (a change between watcher runs means an upgrade just finished)
    The permanent Veeam Updater processes never count.
    #>
    param($Settings)
    $patterns = @(Get-VAProp $Settings 'processNames' @('*Veeam*Setup*', '*Veeam*Upgrade*'))
    $installers = [System.Collections.Generic.List[string]]::new()
    $cdDrives = try { @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=5' -ErrorAction Stop | ForEach-Object { "$($_.DeviceID)" }) } catch { @() }
    try {
        foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension("$($p.Name)")
            if ($name -like 'Veeam.Updater*') { continue }
            $exe = "$($p.ExecutablePath)"
            $where = "$exe $($p.CommandLine)"
            $byName = @($patterns | Where-Object { Test-VANameMatch $name $_ }).Count -gt 0
            $byInstaller = $name -match '^(msiexec|setup)$' -and $where -match 'veeam'
            $bySigner = $false
            if (-not ($byName -or $byInstaller) -and $exe -and
                ($name -match 'setup|install|upgrade|wizard' -or @($cdDrives | Where-Object { $exe -like "$_\*" }).Count)) {
                $company = try { "$((Get-Item -LiteralPath $exe -ErrorAction Stop).VersionInfo.CompanyName)" } catch { '' }
                $bySigner = $company -like '*Veeam*'
            }
            if ($byName -or $byInstaller -or $bySigner) { $installers.Add("$($p.Name) ($($p.ProcessId))") }
        }
    }
    catch { Write-VALog "Process list unavailable for upgrade detection: $($_.Exception.Message)" -Level Debug }
    [pscustomobject]@{
        Installers    = $installers.ToArray()
        MsiInProgress = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress'
        MsiService    = "$((Get-Service msiserver -ErrorAction SilentlyContinue).Status)" -eq 'Running'
        Version       = Get-VAVbrVersion
    }
}

# ---- Quiet periods: upgrades and maintenance --------------------------------------------------------------

function Update-VAQuietState {
    <#
    Works out whether health alerts should stay quiet this run, and why. Returns
    { Quiet, Upgrading, Reason, Events } and updates $Health (upgradeSince, quietUntil, vbrVersion).
    Upgrading is true only while an installer is actually active: the watcher then leaves VBR alone (loading
    Veeam's PowerShell module would lock files the installer is replacing).

    An upgrade is "in progress" while a Veeam installer runs, or while Windows Installer is busy (an install
    in progress, or its service running) and a watched service is down. Every run that sees it pushes
    quietUntil to upgrade.quietMinutes ahead, so gaps between installer stages and the time services take to
    come back stay quiet. A signal that never goes away (a process that only looks like an installer) stops
    counting after upgrade.maxHours, and the run says so in the log.
    #>
    param($Settings, $Signals, $Health, [datetimeoffset]$Now, [bool]$ServicesDown)
    $events = [System.Collections.Generic.List[object]]::new()
    $up = Get-VAProp $Settings 'upgrade'
    $enabled = [bool](Get-VAProp $up 'enabled' $true)
    $quietMinutes = [int](Get-VAProp $up 'quietMinutes' 30)
    $maxHours = [double](Get-VAProp $up 'maxHours' 6)
    $reason = $null
    $upgrading = $false

    # Maintenance keys belong to Set-VeeamAwareMaintenance.ps1; an expired window is simply ignored here.
    $maint = ConvertTo-VADate $Health.maintenanceUntil
    if ($maint -and $maint -gt $Now) { $reason = "maintenance mode until $($maint.ToString('u'))$(if ($Health.maintenanceReason) { " ($($Health.maintenanceReason))" })" }

    if ($enabled -and $Signals) {
        $installers = @($Signals.Installers | Where-Object { $_ })
        $signal = if ($installers) { "installer running: $($installers -join ', ')" }
        elseif (($Signals.MsiInProgress -or (Get-VAProp $Signals 'MsiService' $false)) -and $ServicesDown) { 'Windows Installer busy while Veeam services are down' }
        if ($signal) {
            if (-not $Health.upgradeSince) { $Health.upgradeSince = Get-VAIso $Now; Write-VALog "Upgrade detected ($signal); health alerts paused" }
            $since = ConvertTo-VADate $Health.upgradeSince
            if (($Now - $since).TotalHours -lt $maxHours) {
                $Health.quietUntil = Get-VAIso $Now.AddMinutes($quietMinutes)
                $upgrading = $true
                if (-not $reason) { $reason = "Veeam upgrade in progress ($signal)" }
            }
            else { Write-VALog "Upgrade signal present for more than $maxHours h ($signal); health alerts are no longer paused for it" -Level Warning }
        }
        elseif ($Health.upgradeSince) { Write-VALog 'Upgrade signal gone'; $Health.upgradeSince = $null }

        $ver = "$($Signals.Version)"
        if ($ver) {
            $prev = "$($Health.vbrVersion)"
            if ($prev -and $prev -ne $ver) {
                Write-VALog "Veeam Backup & Replication version changed: $prev -> $ver"
                $Health.quietUntil = Get-VAIso $Now.AddMinutes($quietMinutes)
                if ([bool](Get-VAProp $up 'notifyVersionChange' $true)) { $events.Add((New-VAVersionChangeEvent -From $prev -To $ver)) }
            }
            $Health.vbrVersion = $ver
        }
    }
    $quiet = ConvertTo-VADate $Health.quietUntil
    if (-not $reason -and $quiet -and $quiet -gt $Now) { $reason = "settling after a Veeam upgrade until $($quiet.ToString('u'))" }
    elseif ($quiet -and $quiet -le $Now) { $Health.quietUntil = $null }
    [pscustomobject]@{ Quiet = [bool]$reason; Upgrading = $upgrading; Reason = $reason; Events = $events.ToArray() }
}

# ---- Alert timing -------------------------------------------------------------------------------------------
#
# Three timings, shared by every health check:
#   firstAlertAfterMinutes  a problem must last this long before the first alert (services; stuck sessions and
#                           the watcher have their own thresholds)
#   repeatEveryMinutes      while it lasts, a reminder this often (0 = alert once)
#   backUpForMinutes        a recovery must hold this long before "recovered" goes out; a relapse inside that
#                           window is the same outage (services)
# Each can be set once under watch.health and overridden per check (watch.health.services.repeatEveryMinutes...).

function Get-VAHealthTiming {
    param($Health, [Parameter(Mandatory)][string]$Check)
    $c = Get-VAProp $Health $Check
    [pscustomobject]@{
        FirstAlertAfter = [double](Get-VAProp $c 'firstAlertAfterMinutes' (Get-VAProp $c 'graceMinutes' (Get-VAProp $Health 'firstAlertAfterMinutes' 15)))
        RepeatEvery     = [double](Get-VAProp $c 'repeatEveryMinutes' (Get-VAProp $Health 'repeatEveryMinutes' 0))
        BackUpFor       = [double](Get-VAProp $c 'backUpForMinutes' (Get-VAProp $Health 'backUpForMinutes' 0))
    }
}

function Test-VAReminderDue {
    param($Timing, $LastSent, [datetimeoffset]$Now)
    $last = ConvertTo-VADate $LastSent
    [bool]($Timing.RepeatEvery -gt 0 -and $last -and ($Now - $last).TotalMinutes -ge $Timing.RepeatEvery)
}

# ---- Checks ------------------------------------------------------------------------------------------------

function Update-VAServiceHealth {
    <#
    Services not running are timed from the first run that saw them down; an alert goes out once one has been
    down for FirstAlertAfter. One alert lists every stopped service; a newly overdue service sends an update,
    and while any stays down a reminder goes out every RepeatEvery. "Running again" goes out once every
    alerted service has run for BackUpFor. While quiet the down timers restart (the grace period starts over
    when the upgrade or maintenance ends) and no alerts or reminders go out.
    #>
    param($Settings, [object[]]$Services, $Health, [datetimeoffset]$Now, [switch]$Quiet, $Timing, [scriptblock]$StopReason)
    if (-not $Timing) { $Timing = Get-VAHealthTiming ([ordered]@{ services = $Settings }) 'services' }
    $down = @($Services | Where-Object { $_ -and "$($_.Status)" -ne 'Running' })
    $downNames = @($down | ForEach-Object { "$($_.Name)" })
    $since = [ordered]@{}
    foreach ($s in $down) {
        $prev = if ($Health.serviceDownSince.Contains($s.Name)) { $Health.serviceDownSince[$s.Name] } else { $null }
        $since[$s.Name] = if ($prev -and -not $Quiet) { $prev } else { Get-VAIso $Now }
    }
    $Health.serviceDownSince = $since
    $overdue = @($down | Where-Object { ($Now - (ConvertTo-VADate $since[$_.Name])).TotalMinutes -ge $Timing.FirstAlertAfter })
    $alerted = @($Health.servicesAlerted)
    # An alerted service that left the snapshot (set to Manual/Disabled, uninstalled, excluded) did not recover: forget it quietly.
    $present = @($Services | Where-Object { $_ } | ForEach-Object { "$($_.Name)" })
    if (@($alerted | Where-Object { $present -notcontains $_ }).Count) {
        $alerted = @($alerted | Where-Object { $present -contains $_ })
        if (-not $alerted.Count) { $Health.servicesAlertedAt = $null; $Health.servicesReminders = 0; $Health.servicesUpSince = $null; $Health.servicesOutageSince = $null }
    }
    $show = @($down | Where-Object { $alerted -contains $_.Name -or @($overdue | ForEach-Object Name) -contains $_.Name })
    $events = [System.Collections.Generic.List[object]]::new()
    if (-not $Quiet) {
        $new = @($overdue | Where-Object { $alerted -notcontains $_.Name })
        if ($new) {
            $reasons = @{}
            if ($StopReason) { foreach ($s in $new) { $why = try { & $StopReason $s $since[$s.Name] } catch { $null }; if ($why) { $reasons[$s.Name] = $why } } }
            $events.Add((New-VAServiceAlertEvent -Down $show -New $new -Since $since -Reasons $reasons -Now $Now))
            if (-not $alerted.Count) {
                $Health.servicesReminders = 0
                $Health.servicesOutageSince = @($show | ForEach-Object { $since[$_.Name] } | Sort-Object | Select-Object -First 1)[0]
            }
            $alerted = @($alerted + @($new | ForEach-Object Name) | Select-Object -Unique)
            $Health.servicesAlertedAt = Get-VAIso $Now
        }
        # An outage alerted before reminders existed has no send time: start the reminder clock now.
        elseif ($alerted.Count -and -not $Health.servicesAlertedAt) { $Health.servicesAlertedAt = Get-VAIso $Now }
        elseif ($show.Count -and (Test-VAReminderDue $Timing $Health.servicesAlertedAt $Now)) {
            $Health.servicesReminders = [int]$Health.servicesReminders + 1
            $events.Add((New-VAServiceAlertEvent -Down $show -Since $since -Reminder $Health.servicesReminders -Now $Now))
            $Health.servicesAlertedAt = Get-VAIso $Now
        }
    }
    if ($alerted.Count -and -not @($alerted | Where-Object { $downNames -contains $_ }).Count) {
        if (-not $Health.servicesUpSince) { $Health.servicesUpSince = Get-VAIso $Now }
        if (($Now - (ConvertTo-VADate $Health.servicesUpSince)).TotalMinutes -ge $Timing.BackUpFor) {
            if ([bool](Get-VAProp $Settings 'notifyRecovery' $true)) { $events.Add((New-VAServiceAlertEvent -Recovered $alerted -Services $Services -OutageSince $Health.servicesOutageSince -Now $Now)) }
            $alerted = @(); $Health.servicesAlertedAt = $null; $Health.servicesReminders = 0; $Health.servicesUpSince = $null; $Health.servicesOutageSince = $null
        }
    }
    else { $Health.servicesUpSince = $null }
    $Health.servicesAlerted = $alerted
    [pscustomobject]@{ Down = $down; Overdue = $overdue; Events = $events.ToArray() }
}

# ---- Starting stopped services (services.autoStart) --------------------------------------------------------

function Get-VAServiceStartDecision {
    <#
    Whether to try starting one stopped service now: { Start, Note }. Note says why not, for the alert. Only
    automatic-start services, down for afterMinutes, with tries left for this outage and for 24 hours. In
    "crashed" mode the service's last exit code decides: Windows keeps 0 after an ordinary stop, whenever that
    was, so a service somebody stopped stays stopped even if it crashed and was restarted just before.
    1077 means it never ran since boot; then only a failed start in the Windows log ($FailedStart) counts.
    $StoppedDependency names a stopped automatic service this one needs: Windows would start that one too.
    #>
    param($Auto, $Service, $Since, [string[]]$Tries = @(), [datetimeoffset]$Now, [scriptblock]$ExitCode, [scriptblock]$FailedStart, [scriptblock]$StoppedDependency)
    $say = { param($start, $note) [pscustomobject]@{ Start = $start; Note = $note } }
    if ("$($Service.Status)" -ne 'Stopped') { return (& $say $false $null) }
    if ("$($Service.StartType)" -notlike 'Automatic*') { return (& $say $false "not tried: its start type is $($Service.StartType)") }
    $down = ConvertTo-VADate $Since
    # Half a minute of slack: watcher runs start a little early or late.
    if (-not $down -or ($Now - $down).TotalMinutes + 0.5 -lt [double](Get-VAProp $Auto 'afterMinutes' 5)) { return (& $say $false 'not tried yet') }
    $times = @($Tries | ForEach-Object { ConvertTo-VADate $_ } | Where-Object { $_ -and ($Now - $_).TotalHours -lt 24 })
    if (@($times | Where-Object { $_ -ge $down }).Count -ge [int](Get-VAProp $Auto 'maxAttempts' 2)) { return (& $say $false $null) }
    if ($times.Count -ge [int](Get-VAProp $Auto 'maxPerDay' 3)) { return (& $say $false "not tried: already started $($times.Count) times in 24 hours") }
    if ("$(Get-VAProp $Auto 'mode' 'off')" -ne 'any') {
        $code = if ($ExitCode) { try { & $ExitCode $Service } catch { $null } }
        if ($null -eq $code) { return (& $say $false 'not tried: Windows gave no exit code for it') }
        if ([long]$code -eq 0) { return (& $say $false 'not tried: it was stopped without an error, perhaps on purpose') }
        if ([long]$code -eq 1077 -and -not $(if ($FailedStart) { try { & $FailedStart $Service } catch { $null } })) { return (& $say $false 'not tried: Windows has not started it since the last boot') }
    }
    try { $needs = if ($StoppedDependency) { & $StoppedDependency $Service } }
    catch { return (& $say $false 'not tried: could not check the services it needs') }
    if ($needs) { return (& $say $false "not tried: it needs $needs, which is stopped") }
    & $say $true $null
}

function Invoke-VAServiceStarts {
    <#
    Tries to start the stopped services that are due, and returns { Tried (names), Notes (name -> why not) }.
    Uses the down times earlier passes recorded, so a service is never touched on the pass that first sees it
    down. The database goes first and the Veeam Backup Service next; while a watched database is not running,
    the others wait, since they would only use up their tries. Each try is recorded and saved ($Save) before
    Windows is asked, so the limits hold even if the run is cut short, and no new start begins after
    $BudgetSeconds: a start can block for a minute. $Hold (a reason) pauses everything.
    #>
    param($Settings, [object[]]$Services, $Health, [datetimeoffset]$Now, [string]$Hold, [scriptblock]$ExitCode, [scriptblock]$FailedStart, [scriptblock]$StoppedDependency,
        [scriptblock]$Reason, [scriptblock]$Start, [scriptblock]$Status, [scriptblock]$Save, [double]$BudgetSeconds = 120)
    $auto = Get-VAProp $Settings 'autoStart'
    $notes = @{}; $tried = [System.Collections.Generic.List[string]]::new()
    $result = [pscustomobject]@{ Tried = $tried; Notes = $notes }
    if ("$(Get-VAProp $auto 'mode' 'off')" -notin 'crashed', 'any') { return $result }
    $isDb = { param($s) $s.Name -match '^(postgresql|MSSQL)' }
    $waitFor = $null
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $order = { if (& $isDb $_) { 0 } elseif ($_.Name -eq 'VeeamBackupSvc') { 1 } else { 2 } }
    foreach ($s in @($Services | Where-Object { $_ -and "$($_.Status)" -ne 'Running' } | Sort-Object $order, Name)) {
        if ($Hold) { $notes[$s.Name] = "paused: $Hold"; continue }
        if ($waitFor -and -not (& $isDb $s)) { $notes[$s.Name] = "not tried: waiting for $waitFor"; continue }
        $since = if ($Health.serviceDownSince.Contains($s.Name)) { $Health.serviceDownSince[$s.Name] }
        $old = if ($Health.serviceStarts.Contains($s.Name)) { $Health.serviceStarts[$s.Name] }
        $tries = @(if ($old) { $old['tries'] })
        $d = Get-VAServiceStartDecision -Auto $auto -Service $s -Since $since -Tries $tries -Now $Now -ExitCode $ExitCode -FailedStart $FailedStart -StoppedDependency $StoppedDependency
        if ($d.Start -and $clock.Elapsed.TotalSeconds -ge $BudgetSeconds) { $d = [pscustomobject]@{ Start = $false; Note = 'not tried yet: other services took long to start' } }
        if ($d.Note) { $notes[$s.Name] = $d.Note }
        $state = "$($s.Status)"
        if ($d.Start) {
            $why = if ($Reason) { try { & $Reason $s $since } catch { $null } }
            $entry = [ordered]@{ tries = @(@($tries) + (Get-VAIso $Now) | Where-Object { $_ }); error = $null; since = $since
                why = $(if ($why) { Limit-VAText "$(Get-VAProp $why 'Text' $why)" 400 }); pending = $true }
            $Health.serviceStarts[$s.Name] = $entry
            # Not saved = not started: the limits could not be kept.
            try { if ($Save) { & $Save } }
            catch {
                if ($old) { $Health.serviceStarts[$s.Name] = $old } else { $Health.serviceStarts.Remove($s.Name) }
                $notes[$s.Name] = 'not tried: the state file could not be saved'
                Write-VALog "Service $($s.Name) not started, the state file could not be saved: $($_.Exception.Message)" -Level Warning
                if (& $isDb $s) { $waitFor = "$($s.DisplayName)" }
                continue
            }
            try { & $Start $s }
            catch { $entry.error = Limit-VAText ("$($_.Exception.GetBaseException().Message)" -replace '\s+', ' ') 300; $entry.pending = $false }
            Write-VALog "Service $($s.Name) was stopped; start $(if ($entry.error) { "failed: $($entry.error)" } else { 'requested' })" -Level Warning
            $tried.Add($s.Name)
            $state = if ($Status) { "$(& $Status $s)" } elseif ($entry.error) { 'Stopped' } else { 'Running' }
        }
        if ((& $isDb $s) -and $state -ne 'Running') { $waitFor = "$($s.DisplayName)" }
    }
    $result
}

function Update-VAServiceStarts {
    <#
    After the tries: one "started again" event for the services that now run, and a StartNote on those still
    down for the normal alert ("tried twice: ...", "not tried: ..."). A start only counts as VeeamAware's while
    the service has not been seen stopped since, so somebody else's repair is never claimed. While quiet, a
    success waits for the quiet period to end. Entries are replaced, not edited, so a snapshot can be put back.
    #>
    param([object[]]$Services, $Health, [datetimeoffset]$Now, [hashtable]$Notes = @{}, [switch]$Quiet)
    $starts = [ordered]@{}
    $started = [System.Collections.Generic.List[object]]::new()
    foreach ($name in @($Health.serviceStarts.Keys)) {
        $e = $Health.serviceStarts[$name]
        $tries = @($e['tries'] | Where-Object { $_ -and ($Now - (ConvertTo-VADate $_)).TotalHours -lt 24 })
        $s = @($Services | Where-Object { $_ -and $_.Name -eq $name }) | Select-Object -First 1
        $pending = [bool]$e['pending']; $err = $e['error']
        $state = if ($s) { "$($s.Status)" } else { 'gone' }
        if ($pending -and $state -eq 'Running') {
            if (-not $Quiet) { $started.Add([pscustomobject]@{ Service = $s; Since = $e['since']; Why = $e['why']; Tries = $tries.Count }); $pending = $false }
        }
        elseif ($pending -and $state -ne 'StartPending') { $pending = $false; $err = 'it stopped again right after starting' }
        if ($tries.Count) { $starts[$name] = [ordered]@{ tries = $tries; error = $err; since = $e['since']; why = $e['why']; pending = $pending } }
    }
    $Health.serviceStarts = $starts
    foreach ($s in @($Services | Where-Object { $_ -and "$($_.Status)" -ne 'Running' })) {
        $e = if ($starts.Contains($s.Name)) { $starts[$s.Name] }
        $since = if ($Health.serviceDownSince.Contains($s.Name)) { ConvertTo-VADate $Health.serviceDownSince[$s.Name] }
        $n = @(if ($e -and $since) { $e['tries'] | Where-Object { (ConvertTo-VADate $_) -ge $since } }).Count
        $note = @(
            if ($n) { "tried $(switch ($n) { 1 { 'once' } 2 { 'twice' } default { "$n times" } })$(if ($e['error']) { ": $($e['error'])" } else { ', still starting' })" }
            if ($Notes[$s.Name] -and -not ($n -and $Notes[$s.Name] -eq 'not tried yet')) { $Notes[$s.Name] }
        ) -join '; '
        if ($note) { $s | Add-Member -NotePropertyName StartNote -NotePropertyValue $note -Force }
    }
    if ($started.Count) { New-VAServiceStartedEvent -Started $started.ToArray() -Now $Now }
}

function New-VAServiceStartedEvent {
    <# One card for everything VeeamAware got running in this pass: { Service, Since, Why, Tries } each. #>
    param([Parameter(Mandatory)][object[]]$Started, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    $one = $Started.Count -eq 1
    $f = $Started[0]
    $names = @($Started | ForEach-Object { "$($_.Service.DisplayName)" })
    $from = @($Started | ForEach-Object { ConvertTo-VADate $_.Since } | Where-Object { $_ } | Sort-Object | Select-Object -First 1)
    $from = if ($from) { $from[0] } else { $null }
    $noReason = 'Windows logged no reason for the stop.'
    $sections = @()
    if (-not $one) {
        $sections = @([ordered]@{ type = 'objects'; title = "Started again · $($Started.Count)"; more = 0; repository = $null; rows = @($Started | ForEach-Object {
                        $d = ConvertTo-VADate $_.Since
                        [ordered]@{ status = 'Warning'; name = "$($_.Service.DisplayName)"; size = ''; duration = $(if ($d) { Format-VADuration ($Now - $d) } else { '' }); message = $_.Why }
                    }) })
    }
    # Amber, not green: it runs again, but it did stop.
    $report = New-VAReport -Header $(if ($one) { 'Veeam service' } else { 'Veeam services' }) -Title $(if ($one) { $names[0] } else { "$($Started.Count) Veeam services" }) `
        -Status warning -Icon (Get-VAStatusInfo 'Warning').Emoji -Label 'STOPPED, STARTED AGAIN' `
        -Summary @((New-VARangePart $from $Now); $(if ($from) { "down $(Format-VADuration ($Now - $from))" })) `
        -Quotes @(if ($one) { [ordered]@{ text = $(if ($f.Why) { $f.Why } else { $noReason }) } }) `
        -Facts @(if ($one) { New-VAFact 'Service' "$($f.Service.Name)"; New-VAFact 'Starts in 24 h' "$($f.Tries)" }) -Sections $sections `
        -Note "VeeamAware started $(if ($one) { 'it' } else { 'them' }) (watch.health.services.autoStart). If this keeps happening, look into the cause." -Timestamp $Now
    # Resolved, so targets that only take problems hear about it too; its own fingerprint, so it closes no other incident.
    New-VAEvent -Kind health -Severity success -Status 'ServiceStarted' -Title (Limit-VAText "$($names -join ', ') had stopped, started again on $env:COMPUTERNAME" 250) `
        -Text "Had stopped and $(if ($one) { 'was' } else { 'were' }) started again: $($names -join ', ').$(if ($one -and $f.Why) { " $($f.Why)" })" `
        -Fingerprint (Get-VAFingerprint 'health' 'service-start') -Resolved -Report $report `
        -Details ([ordered]@{ check = 'serviceStart'; services = @($Started | ForEach-Object {
                    [ordered]@{ name = "$($_.Service.Name)"; displayName = "$($_.Service.DisplayName)"; downSince = $_.Since; reason = $_.Why; startsIn24h = $_.Tries } }) })
}

function Get-VAServiceStartHold {
    <#
    Why no service may be started now, or '' when it may: a quiet period (upgrade, maintenance), an installer or a
    tool that stops Veeam's services itself (holdWhileRunning), or Windows having just booted (delayed-start
    services are still on their way).
    #>
    param($Auto, $Quiet, $Signals, [string[]]$Processes = @(), [timespan]$Uptime)
    if ($Quiet -and $Quiet.Quiet) { return "$($Quiet.Reason)" }
    $installers = @(Get-VAProp $Signals 'Installers' @() | Where-Object { $_ })
    if ($installers) { return "installer running: $($installers -join ', ')" }
    if ((Get-VAProp $Signals 'MsiInProgress' $false) -or (Get-VAProp $Signals 'MsiService' $false)) { return 'Windows Installer is busy' }
    $tool = @($Processes | Where-Object { $p = $_; @(Get-VAProp $Auto 'holdWhileRunning' @() | Where-Object { Test-VANameMatch $p $_ }).Count }) | Select-Object -First 1
    if ($tool) { return "$tool is running" }
    if ($Uptime.TotalMinutes -lt 10) { return 'Windows started less than 10 minutes ago' }
    ''
}

function Start-VAService {
    <# Asks Windows to start a service and waits briefly. Throws when Windows refuses; a slow start is not an error. #>
    param([Parameter(Mandatory)]$Service, [int]$WaitSeconds = 30)
    $sc = [System.ServiceProcess.ServiceController]::new("$($Service.Name)")
    try {
        $sc.Start()
        try { $sc.WaitForStatus('Running', [timespan]::FromSeconds($WaitSeconds)) } catch [System.ServiceProcess.TimeoutException] { }
    }
    finally { $sc.Dispose() }
}

function Get-VAUptime { [timespan]::FromMilliseconds([Environment]::TickCount64) }

function Get-VAServiceExitCode {
    <# The exit code Windows keeps from the service's last run: 0 = stopped normally, 1077 = not started since boot, else a failure. #>
    param([Parameter(Mandatory)]$Service)
    $s = Get-CimInstance Win32_Service -Filter "Name='$("$($Service.Name)" -replace "(['\\])", '\$1')'" -ErrorAction Stop
    if ($s) { $s.ExitCode }
}

function Get-VAServiceFailedStart {
    <# $true when Windows logged that this service (or one it needs) failed to start since boot. #>
    param([Parameter(Mandatory)]$Service, [object[]]$Events)
    if (-not $PSBoundParameters.ContainsKey('Events')) {
        $Events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7000, 7001
                StartTime = [datetime]::Now - (Get-VAUptime) } -MaxEvents 500 -ErrorAction SilentlyContinue)
    }
    # The first value is the service that failed; in 7001 the second is the one it was waiting for.
    [bool]@($Events | Where-Object { $_ -and "$(@($_.Properties)[0].Value)" -in "$($Service.Name)", "$($Service.DisplayName)" }).Count
}

function Get-VAStoppedDependency {
    <# The first automatic-start service this one needs (directly or not) that is stopped, or $null. #>
    param([Parameter(Mandatory)]$Service, [scriptblock]$Lookup = { param($n) Get-Service -Name $n -ErrorAction Stop })
    $seen = @{}; $todo = [System.Collections.Generic.Queue[string]]::new(); $todo.Enqueue("$($Service.Name)")
    while ($todo.Count) {
        foreach ($d in @((& $Lookup $todo.Dequeue()).ServicesDependedOn | Where-Object { $_ })) {
            if ($seen.ContainsKey($d.Name)) { continue }
            $seen[$d.Name] = $true
            if ("$($d.Status)" -eq 'Stopped' -and "$($d.StartType)" -like 'Automatic*') { return "$($d.DisplayName)" }
            $todo.Enqueue($d.Name)
        }
    }
}

function Get-VASessionProgressSignature {
    <# What "progress" means for the stall check: percent plus processed/transferred bytes. #>
    param($Session)
    # The PowerShell provider nests progress; REST sessions carry progressPercent at the top level.
    "$(Get-VAProp $Session 'progress.progressPercent' (Get-VAProp $Session 'progressPercent' ''))|$(Get-VAProp $Session 'progress.processedSize' '')|$(Get-VAProp $Session 'progress.transferredSize' '')"
}

function Get-VAStuckLimitHours {
    <#
    The run-time limit for one session, in hours:
      * a sessions.jobs rule whose job pattern matches: its hours, as given
      * the job's typical duration known: usualFactor x typical, but never under minHours
      * otherwise: sessions.hours
    #>
    param($Settings, [string]$JobName, $Typical)
    foreach ($r in @(Get-VAProp $Settings 'jobs' @())) {
        if ($r -and (Test-VANameMatch $JobName "$(Get-VAProp $r 'job' '')")) { return [double](Get-VAProp $r 'hours' (Get-VAProp $Settings 'hours' 12)) }
    }
    $factor = [double](Get-VAProp $Settings 'usualFactor' 3)
    if ($factor -gt 0 -and $Typical -is [timespan] -and $Typical.TotalSeconds -gt 0) {
        return [Math]::Max([double](Get-VAProp $Settings 'minHours' 2), $factor * $Typical.TotalHours)
    }
    [double](Get-VAProp $Settings 'hours' 12)
}

function Update-VAStuckSessions {
    <#
    A running session appears stuck when
      * it has run longer than its limit (Get-VAStuckLimitHours). The job's typical duration comes from
        $TypicalDuration, asked once per session after it has run minHours, and kept in the state; or
      * its progress (percent, processed and transferred bytes) has not moved for noProgressMinutes.
    Sessions of types in excludeTypes (backup copy jobs keep a session open all the time), in excludeStates
    (Idle = waiting for work) or of jobs matching excludeJobs are skipped. One alert per session, then a
    reminder every RepeatEvery while it keeps running.
    #>
    param($Settings, [object[]]$Sessions, $Health, [datetimeoffset]$Now, [switch]$Quiet, [scriptblock]$TypicalDuration, $Timing)
    if (-not $Timing) { $Timing = Get-VAHealthTiming ([ordered]@{ sessions = $Settings }) 'sessions' }
    $excludeTypes = @(Get-VAProp $Settings 'excludeTypes' @('BackupCopyJob', 'FileBackupCopy'))
    $excludeStates = @(Get-VAProp $Settings 'excludeStates' @('Idle'))
    $excludeJobs = @(Get-VAProp $Settings 'excludeJobs' @())
    $minHours = [double](Get-VAProp $Settings 'minHours' 2)
    $stallMinutes = [double](Get-VAProp $Settings 'noProgressMinutes' 240)
    $running = @($Sessions | Where-Object { $_ -and "$($_.state)" -ne 'Stopped' -and -not (ConvertTo-VADate (Get-VAProp $_ 'endTime')) } | Where-Object {
            # ConvertTo-VADate: REST's 0001-01-01 placeholder end time (a DateTime, so truthy) still means "running"
            $t = "$($_.sessionType)"; $st = "$($_.state)"; $n = "$($_.name)"
            -not (@($excludeTypes | Where-Object { Test-VANameMatch $t $_ }).Count) -and -not (@($excludeStates | Where-Object { Test-VANameMatch $st $_ }).Count) -and
            -not (@($excludeJobs | Where-Object { Test-VANameMatch $n $_ }).Count)
        })
    $progress = [ordered]@{}
    $alerted = @($Health.stuckAlerted)
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($s in $running) {
        $id = "$($s.id)"
        $sig = Get-VASessionProgressSignature $s
        $prev = if ($Health.sessionProgress.Contains($id)) { $Health.sessionProgress[$id] } else { $null }
        $changedAt = if ($prev -and "$($prev['p'])" -eq $sig -and $prev['at']) { $prev['at'] } else { Get-VAIso $Now }
        $entry = [ordered]@{ p = $sig; at = $changedAt }
        # t: typical seconds (-1 = not known); ra/rn: when the alert or last reminder went out, reminders sent;
        # n/j/s: job name, job id and start, for the all-clear once the session is gone; m/mc: missing from the list since, and for how many reads;
        # to/r: an all-clear that could not be delivered, the targets it was for and the job's result
        foreach ($k in 't', 'ra', 'rn', 'n', 'j', 's') { if ($prev -and $prev.Contains($k)) { $entry[$k] = $prev[$k] } }
        $progress[$id] = $entry
        if ($Quiet) { continue }

        $start = ConvertTo-VADate $s.creationTime
        if (-not $start) { continue }
        $elapsed = $Now - $start
        $stalled = $Now - (ConvertTo-VADate $changedAt)
        if ($alerted -contains $id) {
            $entry.n = "$($s.name)"; $entry.j = "$($s.jobId)"; $entry.s = Get-VAIso $start
            if (-not $entry.Contains('ra') -or -not $entry['ra']) { $entry.ra = Get-VAIso $Now; $entry.rn = 0 }
            elseif (Test-VAReminderDue $Timing $entry['ra'] $Now) {
                $entry.rn = [int]$entry['rn'] + 1; $entry.ra = Get-VAIso $Now
                $events.Add((New-VAStuckSessionEvent -Session $s -Reason 'still' -Elapsed $elapsed -Stalled $stalled -Reminder $entry.rn))
            }
            continue
        }
        $typical = $null
        if ($elapsed.TotalHours -ge $minHours) {
            if (-not $entry.Contains('t')) {
                $tv = if ($TypicalDuration) { try { & $TypicalDuration $s } catch { $null } }
                $entry.t = if ($tv -is [timespan]) { [int]$tv.TotalSeconds } else { -1 }
            }
            if ([int]$entry.t -gt 0) { $typical = [timespan]::FromSeconds([int]$entry.t) }
        }
        $limit = Get-VAStuckLimitHours $Settings "$($s.name)" $typical
        # A sessions.jobs rule's hours apply as given; minHours is the floor for the guessed limits only.
        $ruled = @(@(Get-VAProp $Settings 'jobs' @()) | Where-Object { $_ -and (Test-VANameMatch "$($s.name)" "$(Get-VAProp $_ 'job' '')") }).Count -gt 0
        $reason = $null
        if ($limit -gt 0 -and $elapsed.TotalHours -ge $(if ($ruled) { $limit } else { [Math]::Max($limit, $minHours) })) { $reason = 'long' }
        # An all-zero/empty signature means the session reports no progress at all (e.g. a job type without it), not that it stalled.
        if (-not $reason -and $stallMinutes -gt 0 -and $prev -and $sig -match '[1-9]' -and $stalled.TotalMinutes -ge $stallMinutes) { $reason = 'stalled' }
        if ($reason) {
            $events.Add((New-VAStuckSessionEvent -Session $s -Reason $reason -Elapsed $elapsed -LimitHours $limit -Typical $typical -Stalled $stalled))
            $alerted += $id; $entry.ra = Get-VAIso $Now; $entry.rn = 0
            $entry.n = "$($s.name)"; $entry.j = "$($s.jobId)"; $entry.s = Get-VAIso $start
        }
    }
    # Alerted sessions that are not among the running ones now. Only one that VBR lists as stopped has surely ended. One
    # that is idle or excluded meanwhile is kept until it ends. One that is missing may only have been missed: reading
    # the list can skip sessions without an error, so that counts as ended after half an hour and three reads.
    foreach ($id in @($alerted | Where-Object { -not $progress.Contains($_) })) {
        $s = $Sessions | Where-Object { $_ -and "$($_.id)" -eq $id } | Select-Object -First 1
        $old = [ordered]@{}
        if ($Health.sessionProgress.Contains($id)) { foreach ($k in $Health.sessionProgress[$id].Keys) { $old[$k] = $Health.sessionProgress[$id][$k] } }
        if ($s -and "$($s.state)" -ne 'Stopped') {
            $old['n'] = "$($s.name)"; $old['j'] = "$($s.jobId)"; foreach ($k in 'm', 'mc') { $old.Remove($k) }
            $progress[$id] = $old; continue
        }
        # An undelivered all-clear goes out as it was: who gets it cannot be worked out again once the session is gone.
        $to = @($old['to'] | Where-Object { $_ })
        if (-not $s -and -not $to) {
            if (-not $old['n']) { continue }   # from an earlier version: nothing to name it by
            $missing = ConvertTo-VADate $old['m']
            if (-not $missing) { $missing = $Now; $old['m'] = Get-VAIso $Now }
            $old['mc'] = [int]$old['mc'] + 1
            if (($Now - $missing).TotalMinutes -lt 30 -or $old['mc'] -lt 3) { $progress[$id] = $old; continue }
        }
        $ended = New-VAStuckEndedEvent -Id $id -Session $s -Name $old['n'] -JobId $old['j'] -Start $old['s'] -Result $old['r'] -Now $Now
        if ($to) { $ended['onlyTargets'] = $to }
        $events.Add($ended)
    }
    $Health.sessionProgress = $progress
    # Every alerted id, taken before the finished ones are pruned. A new array, so a snapshot can roll it back.
    $Health.stuckSent = @(@($Health.stuckSent) + @($alerted | Where-Object { @($Health.stuckSent) -notcontains $_ }) | Where-Object { $_ } | Select-Object -Last 200)
    $Health.stuckAlerted = @($alerted | Where-Object { $progress.Contains($_) })
    [pscustomobject]@{ Running = $running; Events = $events.ToArray() }
}

function Restore-VAStuckSession {
    <#
    Takes back what one undelivered stuck event changed, so the next run sends it again and no other session's events.
    For an all-clear, -Event and the targets it was for (-To) are kept with it.
    #>
    param([Parameter(Mandatory)]$Health, [Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)][string]$Id, $Event, [string[]]$To = @())
    foreach ($k in 'stuckAlerted', 'stuckSent') {
        $rest = @($Health[$k] | Where-Object { $_ -ne $Id })
        $Health[$k] = @(if (@($Snapshot[$k]) -contains $Id) { $rest + $Id } else { $rest })
    }
    $all = [ordered]@{}; foreach ($k in $Health.sessionProgress.Keys) { $all[$k] = $Health.sessionProgress[$k] }
    if ($Snapshot.sessionProgress.Contains($Id)) { $all[$Id] = $Snapshot.sessionProgress[$Id] }
    if ($To) {
        $keep = [ordered]@{}   # a copy: the snapshot may be used again
        if ($all.Contains($Id)) { foreach ($k in $all[$Id].Keys) { $keep[$k] = $all[$Id][$k] } }
        $keep['to'] = $To; $keep['r'] = $Event.details.result; $keep['n'] = $Event.details.jobName; $keep['j'] = $Event.details.jobId
        $all[$Id] = $keep
    }
    $Health.sessionProgress = $all
}

function Test-VAStuckAlerted {
    <# Whether an "appears stuck" alert went out for this session, so that its success resolves it. #>
    param($State, [string]$SessionId)
    @(Get-VAProp $State 'health.stuckSent' @()) -contains $SessionId -or @(Get-VAProp $State 'health.stuckAlerted' @()) -contains $SessionId
}

function Get-VATypicalDuration {
    <# Median duration of the job's recent finished runs, or $null with fewer than 3. #>
    param([Parameter(Mandatory)][string]$JobId)
    $d = @(Get-VAJobHistory -JobId $JobId -Count 10 | ForEach-Object {
            $a = ConvertTo-VADate $_.startTime; $b = ConvertTo-VADate $_.endTime
            if ($a -and $b -and $b -gt $a) { ($b - $a).TotalSeconds }
        } | Sort-Object)
    if ($d.Count -lt 3) { return $null }
    [timespan]::FromSeconds($d[[int][Math]::Floor($d.Count / 2)])
}

function Update-VAWatcherHealth {
    <#
    Counts failed watcher runs. After failureAlertAfter failures in a row an alert goes out (not while quiet,
    or while Veeam services are down: the service alert already explains it), then a reminder every
    RepeatEvery while it keeps failing; the next good run sends "recovered".
    #>
    param($Settings, $Health, [datetimeoffset]$Now, [switch]$Failed, [string]$ErrorMessage, [switch]$Quiet, $Timing, $LastGood)
    if (-not $Timing) { $Timing = Get-VAHealthTiming ([ordered]@{ watcher = $Settings }) 'watcher' }
    $after = [int](Get-VAProp $Settings 'failureAlertAfter' 3)
    $events = [System.Collections.Generic.List[object]]::new()
    if ($Failed) {
        if ($Quiet) { return [pscustomobject]@{ Events = @() } }   # expected while upgrading: not counted
        $Health.watchFailures = [int]$Health.watchFailures + 1
        if (-not $Health.watchFailingSince) { $Health.watchFailingSince = Get-VAIso $Now }
        $Health.watchLastError = Limit-VAText "$ErrorMessage" 500
        if ($after -gt 0 -and $Health.watchFailures -ge $after -and -not $Health.watchAlerted) {
            $events.Add((New-VAWatcherAlertEvent -Failures $Health.watchFailures -Since $Health.watchFailingSince -LastError $Health.watchLastError -LastGood $LastGood -Now $Now))
            $Health.watchAlerted = $true; $Health.watchAlertedAt = Get-VAIso $Now; $Health.watchReminders = 0
        }
        elseif ($Health.watchAlerted -and -not $Health.watchAlertedAt) { $Health.watchAlertedAt = Get-VAIso $Now }
        elseif ($Health.watchAlerted -and (Test-VAReminderDue $Timing $Health.watchAlertedAt $Now)) {
            $Health.watchReminders = [int]$Health.watchReminders + 1; $Health.watchAlertedAt = Get-VAIso $Now
            $events.Add((New-VAWatcherAlertEvent -Failures $Health.watchFailures -Since $Health.watchFailingSince -LastError $Health.watchLastError -Reminder $Health.watchReminders -LastGood $LastGood -Now $Now))
        }
    }
    else {
        if ($Health.watchAlerted -and [bool](Get-VAProp $Settings 'notifyRecovery' $true)) {
            $events.Add((New-VAWatcherAlertEvent -Recovered -Failures $Health.watchFailures -Since $Health.watchFailingSince -Now $Now))
        }
        $Health.watchFailures = 0; $Health.watchFailingSince = $null; $Health.watchLastError = $null; $Health.watchAlerted = $false
        $Health.watchAlertedAt = $null; $Health.watchReminders = 0
    }
    [pscustomobject]@{ Events = $events.ToArray() }
}

function Get-VAHealthNote {
    <# One line for the digest when something is wrong (or quiet), else $null. #>
    param($State, [datetimeoffset]$Now = [datetimeoffset]::UtcNow, $IntervalMinutes = 5)
    $h = ConvertTo-VAHealthState (Get-VAProp $State 'health')
    $lines = @()
    if ($h.servicesAlerted.Count) { $lines += "🛑 Veeam service$(if ($h.servicesAlerted.Count -ne 1) { 's' }) stopped: $($h.servicesAlerted -join ', ')" }
    if ($h.watchFailures -gt 0) { $lines += "🩺 Watcher failed its last $($h.watchFailures) run$(if ($h.watchFailures -ne 1) { 's' }): $(Limit-VAText "$($h.watchLastError)" 120)" }
    $last = ConvertTo-VADate (Get-VAProp $State 'lastWatchUtc')
    if ($last -and ($Now - $last).TotalMinutes -gt [Math]::Max(30, 3 * [int]$IntervalMinutes)) { $lines += "🩺 Watcher last completed $(Format-VADuration ($Now - $last)) ago" }
    $maint = ConvertTo-VADate $h.maintenanceUntil
    if ($maint -and $maint -gt $Now) { $lines += "🔧 Maintenance mode until $($maint.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)) UTC; health alerts paused" }
    if ($lines) { return ($lines -join "`n") }
    return $null
}

# ---- Events and reports ------------------------------------------------------------------------------------

function New-VAServiceAlertEvent {
    <#
    Laid out like a job report: header (what it is) / title (the service) / status line (since, down for) /
    what went wrong (the Service Control Manager's reason) / facts. Several services: a table instead.
    #>
    param([object[]]$Down, [object[]]$New, $Since, [hashtable]$Reasons = @{}, [int]$Reminder,
        [string[]]$Recovered, [object[]]$Services, $OutageSince, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    $display = { param($n) $m = @($Services | Where-Object { $_ -and "$($_.Name)" -eq $n }); if ($m) { "$($m[0].DisplayName)" } else { $n } }

    if ($Recovered) {
        $names = @($Recovered | ForEach-Object { & $display $_ })
        $one = $names.Count -eq 1
        $from = ConvertTo-VADate $OutageSince
        $ok = Get-VAStatusInfo 'Success'
        $report = New-VAReport -Header $(if ($one) { 'Veeam service' } else { 'Veeam services' }) `
            -Title $(if ($one) { $names[0] } else { "$($names.Count) Veeam services" }) -Status success -Icon $ok.Emoji -Label 'RUNNING AGAIN' `
            -Summary @((New-VARangePart $from $Now); $(if ($from) { "down $(Format-VADuration ($Now - $from))" })) `
            -Quotes @(if (-not $one) { [ordered]@{ text = $names -join ', ' } }) `
            -Facts @(if ($one) { New-VAFact 'Service' $Recovered[0] }) -Timestamp $Now
        return New-VAEvent -Kind health -Severity success -Status 'Recovered' -Title "$($names -join ', ') running again on $env:COMPUTERNAME" `
            -Text "Running again: $($names -join ', ')." -Markdown "Running again on $($env:COMPUTERNAME): $($names -join ', ')." `
            -Fingerprint (Get-VAFingerprint 'health' 'services') -Resolved -Report $report `
            -Details ([ordered]@{ check = 'services'; recovered = @($Recovered); outageSince = $OutageSince })
    }

    $Down = @($Down)
    $one = $Down.Count -eq 1
    $newNames = @($New | Where-Object { $_ } | ForEach-Object Name)
    $sinceOf = { param($svc) ConvertTo-VADate $Since[$svc.Name] }
    $first = @($Down | ForEach-Object { & $sinceOf $_ } | Where-Object { $_ } | Sort-Object | Select-Object -First 1)
    $first = if ($first) { $first[0] } else { $null }
    $fail = Get-VAStatusInfo 'Failed'
    $allStopped = -not @($Down | Where-Object { "$($_.Status)" -ne 'Stopped' }).Count
    $word = if ($one -and "$($Down[0].Status)" -eq 'Missing') { 'MISSING' } elseif ($allStopped) { 'STOPPED' } else { 'NOT RUNNING' }
    $summary = @(
        if ($Reminder) { "reminder $Reminder" }
        if ($first) { New-VATimePart $first $(if (($Now - $first).TotalHours -ge 20) { 'f' } else { 't' }) 'since ' }
        if ($first) { "down $(Format-VADuration ($Now - $first))" }
    )
    $reasonOf = { param($svc) $r = $Reasons[$svc.Name]; if ($r) { Limit-VAText ("$(Get-VAProp $r 'Text' $r)" -replace '\s+', ' ') 400 } }
    if ($one) {
        $s = $Down[0]
        $why = & $reasonOf $s
        $quotes = @(if ($why) { [ordered]@{ text = $why } })
        $facts = @(
            New-VAFact 'Service' "$($s.Name)"
            New-VAFact 'State' "$($s.Status)"
            New-VAFact 'Start type' "$(Get-VAProp $s 'StartType' '')"
            New-VAFact 'Automatic start' "$(Get-VAProp $s 'StartNote' '')"
        )
        $sections = @()
        $title = "$($s.DisplayName)"
    }
    else {
        $quotes = @(); $facts = @()
        $rows = @($Down | ForEach-Object {
                $t = & $sinceOf $_
                [ordered]@{ status = 'Failed'; name = "$($_.DisplayName)"; size = "$($_.Status)"
                    duration = if ($t) { Format-VADuration ($Now - $t) } else { '' }; message = (@((& $reasonOf $_); $(if (Get-VAProp $_ 'StartNote') { "Automatic start: $($_.StartNote)" })) | Where-Object { $_ }) -join ' · ' }
            })
        $sections = @([ordered]@{ type = 'objects'; title = "Not running · $($Down.Count)"; rows = $rows; more = 0; repository = $null })
        $title = "$($Down.Count) Veeam services"
    }
    $report = New-VAReport -Header $(if ($one) { 'Veeam service' } else { 'Veeam services' }) -Title $title -Status failed -Icon $fail.Emoji `
        -Label $(if ($Reminder) { "STILL $word" } else { $word }) -Summary $summary -Quotes $quotes -Facts $facts -Sections $sections `
        -Note $(if ($one) { 'Start it in services.msc. Jobs and restores that need it fail until it runs.' } else { 'Start them in services.msc. Jobs and restores that need them fail until they run.' }) `
        -Timestamp $Now
    $names = @($Down | ForEach-Object { "$($_.DisplayName)" }) -join ', '
    $title = if ($Reminder) { "Still not running on $env:COMPUTERNAME (reminder $Reminder): $names" } else { "Not running on $($env:COMPUTERNAME): $names" }
    New-VAEvent -Kind health -Severity critical -Status 'ServiceDown' -Title (Limit-VAText $title 250) `
        -Text "Not running: $names." `
        -Markdown ("Veeam services not running on $($env:COMPUTERNAME):`n`n" + (($Down | ForEach-Object { $t = & $sinceOf $_; $w = & $reasonOf $_
                        "- **$($_.DisplayName)** ($($_.Name)): $($_.Status)$(if ($t) { " since $($t.ToString('u'))" })$(if ($w) { " — $w" })" }) -join "`n")) `
        -Fingerprint (Get-VAFingerprint 'health' 'services') -Report $report -Mention Failure `
        -Details ([ordered]@{ check = 'services'; reminder = $Reminder; new = $newNames
            services = @($Down | ForEach-Object { [ordered]@{ name = $_.Name; displayName = $_.DisplayName; status = $_.Status; downSince = $Since[$_.Name]; reason = & $reasonOf $_; autoStart = Get-VAProp $_ 'StartNote' } }) })
}

function Get-VAServiceStopReason {
    <#
    Why a service stopped, from the Service Control Manager's events in the System log (crash, failed start,
    stopped). Newest matching event since shortly before it was seen down; $null when there is none.
    #>
    param([Parameter(Mandatory)]$Service, $Since)
    try {
        $t = ConvertTo-VADate $Since
        $from = if ($t) { $t.AddMinutes(-15).LocalDateTime } else { (Get-Date).AddDays(-1) }
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7000, 7009, 7011, 7022, 7023, 7024, 7031, 7034, 7036; StartTime = $from } -MaxEvents 300 -ErrorAction Stop)
        $mine = @($events | Where-Object { $m = "$($_.Message)"; $m.Contains("$($Service.DisplayName)", [StringComparison]::OrdinalIgnoreCase) -or $m.Contains("$($Service.Name)", [StringComparison]::OrdinalIgnoreCase) })
        # A crash or failed start explains more than "entered the stopped state".
        $e = @($mine | Where-Object Id -ne 7036 | Select-Object -First 1) + @($mine | Select-Object -First 1) | Select-Object -First 1
        if (-not $e) { return $null }
        [pscustomobject]@{ Time = $e.TimeCreated; Id = $e.Id; Text = ("$($e.Message)" -replace '\s+', ' ').Trim() }
    }
    catch { return $null }
}

function New-VAStuckSessionEvent {
    param([Parameter(Mandatory)]$Session, [string]$Reason, [timespan]$Elapsed, [double]$LimitHours, $Typical, [timespan]$Stalled, [int]$Reminder)
    $s = $Session
    $pct = Get-VAProp $s 'progress.progressPercent' (Get-VAProp $s 'progressPercent')
    $warn = Get-VAStatusInfo 'Warning'
    $start = ConvertTo-VADate $s.creationTime
    $why = if ($Reason -eq 'stalled') { "no progress for $(Format-VADuration $Stalled)" } else { "running $(Format-VADuration $Elapsed)" }
    $report = New-VAReport -Header "$(Get-VAFriendlyType "$($s.sessionType)") job" -Title "$($s.name)" -Status warning -Icon $warn.Emoji `
        -Label $(if ($Reminder) { 'STILL STUCK' } else { 'APPEARS STUCK' }) `
        -Summary @(
            if ($Reminder) { "reminder $Reminder" }
            if ($start) { New-VATimePart $start $(if ($Elapsed.TotalHours -ge 20) { 'f' } else { 't' }) 'started ' }
            $why
        ) `
        -Note 'Check the session in the VBR console; stop and retry it if it is not moving.' `
        -Facts @(
            New-VAFact 'State' "$($s.state)"
            New-VAFact 'Progress' $(if ($null -ne $pct -and "$pct" -ne '') { "$pct%" })
            New-VAFact 'Processed' $(if (Get-VAProp $s 'progress.processedSize') { Format-VASize (Get-VAProp $s 'progress.processedSize') })
            New-VAFact 'No progress for' $(if ($Stalled.TotalMinutes -ge 30) { Format-VADuration $Stalled })
            New-VAFact 'Usually takes' $(if ($Typical -is [timespan]) { Format-VADuration $Typical })
        ) -Timestamp ([datetimeoffset]::UtcNow)
    $key = if ($s.jobId -and "$($s.jobId)" -ne '00000000-0000-0000-0000-000000000000') { "$($s.jobId)" } else { "$($s.name)" }
    $title = if ($Reminder) { "$($s.name) still appears stuck (reminder $Reminder)" } else { "$($s.name) appears stuck" }
    New-VAEvent -Kind health -Severity warning -Status 'Stuck' -Title $title `
        -Text "Job '$($s.name)' appears stuck: $why (state $($s.state))." `
        -Markdown "Job **$($s.name)** on $env:COMPUTERNAME appears stuck: $why.`n`n- State: $($s.state)`n- Started: $(if ($start) { $start.ToString('u') })`n- Session ID: ``$($s.id)``" `
        -Fingerprint (Get-VAFingerprint 'job' $key) -Report $report -Mention Warning `
        -Details ([ordered]@{ check = 'stuckSession'; reason = $Reason; reminder = $Reminder; sessionId = "$($s.id)"; jobId = "$($s.jobId)"; jobName = "$($s.name)"
            state = "$($s.state)"; startedAt = ConvertTo-VAIsoTime $s.creationTime; elapsedSeconds = [int]$Elapsed.TotalSeconds
            limitHours = $LimitHours; progressPercent = $pct; noProgressSeconds = [int]$Stalled.TotalSeconds })
}

function New-VAStuckEndedEvent {
    <# The all-clear for a stuck alert: the session ended, with any result. $Session is $null when VBR no longer lists it. #>
    param([Parameter(Mandatory)][string]$Id, $Session, [string]$Name, [string]$JobId, $Start, [string]$Result, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    if ($Session) { $Name = "$($Session.name)"; $JobId = "$($Session.jobId)"; $Start = $Session.creationTime }
    if ($Session) { $Result = "$(Get-VAProp $Session 'result.result' '')" }
    $from = ConvertTo-VADate $Start
    $to = if ($Session) { ConvertTo-VADate (Get-VAProp $Session 'endTime') }
    $took = if ($from -and $to -and $to -gt $from) { Format-VADuration ($to - $from) }
    $status = Get-VAReportStatus $result
    $how = if ($result) { "finished: $($result.ToLowerInvariant())" } else { 'no longer running' }
    $report = New-VAReport -Header "$(if ($Session) { "$(Get-VAFriendlyType "$($Session.sessionType)") job" } else { 'Job' })" -Title $Name -Status $status `
        -Icon (Get-VAStatusInfo $result).Emoji -Label 'NO LONGER STUCK' `
        -Summary @($how; $(if ($to) { New-VARangePart $from $to 'f' 'f' }); $(if ($took) { "took $took" })) `
        -Quotes @(if ($status -eq 'failed' -and (Get-VAProp $Session 'result.message')) { [ordered]@{ text = Limit-VAText ("$($Session.result.message)" -replace '\s+', ' ') 400 } }) -Timestamp $Now
    $key = if ($JobId -and $JobId -ne '00000000-0000-0000-0000-000000000000') { $JobId } else { $Name }
    New-VAEvent -Kind health -Severity success -Status 'StuckEnded' -Title "$Name is no longer stuck ($how)" -Text "Job '$Name' is no longer stuck: $how$(if ($took) { " after $took" })." `
        -Fingerprint (Get-VAFingerprint 'job' $key) -Resolved -Report $report `
        -Details ([ordered]@{ check = 'stuckEnded'; sessionId = $Id; jobId = $JobId; jobName = $Name; result = $result })
}

function Get-VAStuckEndedTargets {
    <#
    Who gets the all-clear: targets that took the stuck alert, and that the job's own report won't reach. A target that
    gets job reports would otherwise hear it twice. A report is only counted on when the post-job hook has sent it
    (-Reported) or the watcher is about to (-WatcherReports: missedSessions, which skips digest routes).
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Event, $Session, [switch]$Reported, [switch]$WatcherReports)
    $alert = New-VAEvent -Kind health -Severity warning -Status 'Stuck' -Title 'stuck' -Report $Event.report -Details ([ordered]@{ check = 'stuckSession' })
    $own = $null
    if ($Session -and ($Reported -or ($WatcherReports -and (Get-VASessionRoute -Config $Config -Session $Session).Mode -in 'immediate', 'both'))) {
        $route = Get-VASessionRoute -Config $Config -Session $Session
        $severity = Get-VAResultSeverity "$(Get-VAProp $Session 'result.result' '')"
        if ($route.Mode -ne 'off') { $own = New-VAEvent -Kind session -Severity $severity -Title 'report' -Report $Event.report -Resolved:($severity -eq 'success') -Deferred:($route.Mode -eq 'digest') }
    }
    @(Get-VATargets $Config | Where-Object {
            (Test-VATargetWants -Config $Config -Target $_ -Event $alert) -and (Test-VATargetWants -Config $Config -Target $_ -Event $Event) -and
            -not ($own -and (Test-VATargetWants -Config $Config -Target $_ -Event $own))
        } | ForEach-Object { "$($_.name)" })
}

function New-VAWatcherAlertEvent {
    param([int]$Failures, $Since, [string]$LastError, [switch]$Recovered, [int]$Reminder, $LastGood, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    $from = ConvertTo-VADate $Since
    $style = if ($from -and ($Now - $from).TotalHours -ge 20) { 'f' } else { 't' }
    if ($Recovered) {
        $ok = Get-VAStatusInfo 'Success'
        $report = New-VAReport -Header 'Watcher' -Title 'VeeamAware Watch' -Status success -Icon $ok.Emoji -Label 'WORKING AGAIN' `
            -Summary @((New-VARangePart $from $Now); "$Failures failed run$(if ($Failures -ne 1) { 's' })") -Timestamp $Now
        return New-VAEvent -Kind health -Severity success -Status 'Recovered' -Title "VeeamAware watcher working again on $env:COMPUTERNAME" `
            -Text "The watcher completed a run after $Failures failed run(s)." -Fingerprint (Get-VAFingerprint 'health' 'watcher') -Resolved -Report $report `
            -Details ([ordered]@{ check = 'watcher'; failures = $Failures; failingSince = $Since })
    }
    $warn = Get-VAStatusInfo 'Warning'
    $report = New-VAReport -Header 'Watcher' -Title 'VeeamAware Watch' -Status warning -Icon $warn.Emoji `
        -Label $(if ($Reminder) { 'STILL FAILING' } else { 'FAILING' }) `
        -Summary @(
            if ($Reminder) { "reminder $Reminder" }
            if ($from) { New-VATimePart $from $style 'since ' }
            "$Failures runs in a row"
        ) `
        -Quotes @(if ($LastError) { [ordered]@{ text = Limit-VAText ($LastError -replace '\s+', ' ') 600 } }) `
        -Facts @(New-VAFact 'Last good run' (New-VATimePart $LastGood 'R')) `
        -Note 'Until it runs, agent sessions, malware, repository, analyzer and health checks and digests wait. Details: logs\watch-*.log.' `
        -Timestamp $Now
    New-VAEvent -Kind health -Severity warning -Status 'WatcherFailing' `
        -Title $(if ($Reminder) { "VeeamAware watcher still failing on $env:COMPUTERNAME (reminder $Reminder)" } else { "VeeamAware watcher failing on $env:COMPUTERNAME" }) `
        -Text "The watcher failed $Failures runs in a row. Last error: $LastError" -Fingerprint (Get-VAFingerprint 'health' 'watcher') `
        -Report $report -Mention Warning -Details ([ordered]@{ check = 'watcher'; reminder = $Reminder; failures = $Failures; failingSince = $Since; lastError = $LastError })
}

function New-VAVersionChangeEvent {
    param([string]$From, [string]$To)
    $report = New-VAReport -Header 'Veeam Backup & Replication' -Title "Updated to $To" -Status info -Icon '⬆️' -Label 'UPDATED' `
        -Summary @("from $From") -Note 'Health alerts stay quiet for a few minutes while services settle.' -Timestamp ([datetimeoffset]::UtcNow)
    New-VAEvent -Kind health -Severity info -Status 'Updated' -Title "Veeam Backup & Replication updated to $To on $env:COMPUTERNAME" `
        -Text "Veeam Backup & Replication was updated from $From to $To." -Fingerprint (Get-VAFingerprint 'health' 'version') -Report $report `
        -Details ([ordered]@{ check = 'version'; from = $From; to = $To })
}
