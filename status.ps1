<#
.SYNOPSIS
    Shows whether ElytraGuard is healthy, in plain words: a verdict, whether
    Elytra is running right now, what the guard did recently, and the
    scheduled task. Exits 1 when something is wrong. Works without admin
    rights, but the task details need an elevated prompt.
#>
[CmdletBinding()]
param(
    [string]$LogPath = (Join-Path $env:ProgramData 'ElytraGuard\elytraguard.log'),
    [string]$ServiceName = 'Elytra.Service',
    [string]$TaskName = 'ElytraGuard'
)

# The guard as the README runs it by hand. Single-quoted on purpose: the user's
# own PowerShell expands $env:ProgramFiles when they paste it.
$guardCmd = 'powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramFiles\ElytraGuard\elytraguard.ps1"'

# A failing run prints nothing on screen, and without admin rights it cannot write
# the log. A dry run stops nothing and logs its result (an error line too), but it
# waits while WARDOGS is open. So: an admin prompt, WARDOGS closed, then look again.
$dryRunNext = "Next: from an admin prompt, with WARDOGS closed, run: $guardCmd -DryRun (it stops nothing and writes its result to the log, not to the screen), then run status.ps1 again."

# What a logged result means, for one run or a stretch of identical runs.
function Get-Description($entry) {
    $text = switch ($entry.result) {
        'game_running' { 'WARDOGS open, Elytra left running' }
        'stopped'      {
            $text = 'WARDOGS closed, Elytra stopped by ElytraGuard'
            # Logged since 1.2.3 when the guard saw the game close.
            if ($entry.PSObject.Properties['after_game_s']) { $text += " $($entry.after_game_s) s later" }
            $text
        }
        'idle'         {
            # The guard logs idle for every state but Running (Stop Pending, Paused, ...).
            $s = $entry.PSObject.Properties['service_state']
            if ($s -and $s.Value -and $s.Value -ne 'Stopped') { "Nothing to do, Elytra was not running ($($s.Value))" }
            else { 'Nothing to do, Elytra already stopped' }
        }
        'grace'        {
            # No uptime_min: the guard could not read when the service started, and
            # it then stays in grace on every run (it never stops Elytra).
            if ($entry.PSObject.Properties['uptime_min']) { 'Elytra started recently, waiting' }
            else { 'Elytra is running, the guard could not read when it started; left alone' }
        }
        'would_stop'   { 'Dry run: would have stopped Elytra' }
        'no_service'   { 'Elytra is not installed' }
        'accepted'     {
            # Without a service name the run found no Elytra. It then logs footprint
            # 'accepted' only when it removed the old record (baseline file or seal).
            $svc = $entry.PSObject.Properties['service']
            if ($svc -and $svc.Value) { "An admin accepted Elytra's current setup" }
            elseif ($entry.footprint -eq 'accepted') { "An admin accepted that Elytra is gone; its old record of Elytra's setup was removed" }
            else { 'An admin ran accept while Elytra was not installed; nothing was recorded' }
        }
        'error'        { "Error: $($entry.message)" }
        default        { "Result '$($entry.result)'" }
    }
    if ($entry.level -eq 'warn' -and $entry.message) { $text += " (warning: $($entry.message))" }
    elseif ($entry.footprint -eq 'recorded') { $text += " (recorded Elytra's setup)" }
    elseif ($entry.footprint -eq 'updated') { $text += " ($($entry.message))" }
    $text
}

function Format-When([datetime]$t) {
    if ($t.Date -eq (Get-Date).Date) { $t.ToString('HH:mm') } else { $t.ToString('MM-dd HH:mm') }
}

function Format-Count([int]$n, [string]$word) {
    if ($n -eq 1) { "1 $word" } else { "$n ${word}s" }
}

# The last $Tail lines of a log file that parse as guard entries, oldest first.
# The guard writes the log as UTF-8 without a BOM; 5.1 would read it as ANSI.
# A file that cannot be read adds to $script:unreadable (a read error is not an
# empty log); the lines it did hold, parsed or not, are counted per file in
# $script:rawFiles (the main log and <log>.1 are two files, not one).
function Read-LogLines([string]$Path, [int]$Tail) {
    try { $raw = @(Get-Content -LiteralPath $Path -Tail $Tail -Encoding UTF8 -ErrorAction Stop) }
    catch {
        $script:unreadable += "The log at $Path could not be read: $($_.Exception.Message) Next: close the program that holds it open, or run this from an admin prompt."
        return @()
    }
    # A full tail means the file may hold more: the count is then not its size.
    $capped = $raw.Count -ge $Tail
    $script:rawFiles += [pscustomobject]@{ Path = $Path; Count = @($raw | Where-Object { "$_".Trim() }).Count; Capped = $capped }
    if ($capped) { $script:rawCapped = $true }
    @($raw | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } |
        Where-Object { $_ -and $_.time } |
        ForEach-Object { $_ | Add-Member -NotePropertyName when -NotePropertyValue ([datetime]$_.time).ToLocalTime() -PassThru })
}

$problems = @()
$lines = @()

$ran = $false
$running = $false
$taskState = $null
$lastRun = $null
try {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    $info = $task | Get-ScheduledTaskInfo
    $taskState = [string]$task.State
    $taskNote = "Scheduled task: $taskState"
    if ($info.NextRunTime) { $taskNote += ", next run $(Format-When $info.NextRunTime)" }
    # The result is unsigned on Windows, but some hosts hand it over signed
    # (-2147216609 is 2147750687): compare it as a positive number.
    $result = [long]$info.LastTaskResult
    if ($result -lt 0) { $result += 4294967296 }
    # Windows reports a task that never ran as 1999-11-30.
    $ran = $info.LastRunTime -is [datetime] -and $info.LastRunTime.Year -ge 2000
    if ($ran) { $lastRun = $info.LastRunTime }
    # While it runs, LastRunTime is when the current run started.
    $running = $result -eq 267009
    if ($ran) { $taskNote += $(if ($result -eq 267009) { ", started $(Format-When $info.LastRunTime)" } else { ", last run $(Format-When $info.LastRunTime)" }) }
    # 0, 267009 (running now) and 267011 (has not run yet) are not failures.
    $taskNote += switch ($result) {
        0 { '' }
        267009 { ', running now' }
        267011 { if (-not $ran) { ', has not run yet' } }
        267014 { ', stopped by the time limit or by a user' }
        2147750687 { ', a run was skipped because the previous run was still going' }
        default { if ($ran) { ", exited with code $result" } else { ", last run exited with code $result" } }
    }
    if ($task.State -eq 'Disabled') { $problems += "The $TaskName task is disabled. Next: enable it from an admin prompt with: Enable-ScheduledTask -TaskName $TaskName" }
}
catch {
    # Tell "no such task" from "not allowed to read it" by the error's category
    # and id, not its text, which is translated on non-English Windows. Neither
    # changes the verdict: a prompt without admin rights may not see the task.
    $err = $_
    $denied = ($err.Exception -is [UnauthorizedAccessException]) -or $err.Exception.HResult -eq -2147024891 -or
        "$($err.FullyQualifiedErrorId) $($err.Exception.Message)" -match 'AccessDenied|UnauthorizedAccess|0x80070005|denied'
    # The id is matched by its exact prefix, not '*NotFound*': NamedParameterNotFound
    # (a code fault) ends the same way and is not "no such task".
    $missing = $err.CategoryInfo.Category -eq 'ObjectNotFound' -or $err.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*'
    # A missing cmdlet is also "not found", but says nothing about the task.
    if ($missing -and $err.Exception -isnot [Management.Automation.CommandNotFoundException]) {
        $taskNote = "Scheduled task '$TaskName' was not found. Is ElytraGuard installed? An admin prompt shows it if it is."
    }
    elseif ($denied) {
        $taskNote = 'Scheduled task details need an admin prompt; that is normal.'
    }
    else {
        $taskNote = "Scheduled task details could not be read: $($err.Exception.Message)"
    }
}

if (-not (Test-Path -LiteralPath $LogPath)) {
    # A task that has run, or runs now, did not fail to be installed: say so.
    $problems += if ($running) { "No log at $LogPath yet: the task is running now and has not written one. Check again shortly. Next: run status.ps1 again in a minute." }
        elseif ($ran) { "The task has run, but there is no log at $LogPath. See Event Viewer > Application, source ElytraGuard. $dryRunNext" }
        else { "No log at $LogPath. Is ElytraGuard installed? Next: install it from an admin prompt: powershell -ExecutionPolicy Bypass -File .\install.ps1 (in the folder you extracted the zip to)." }
}
else {
    $unreadable = @()
    $rawFiles = @()
    $rawCapped = $false
    $lines = @(Read-LogLines $LogPath 200)
    # Right after a rotation the guard's log holds only a few lines; what came
    # just before them is in <log>.1. Put it in front, so $lines[-1] stays the newest.
    # (Not when the log itself could not be read, nor when the read hit the cap:
    # the start of the log was not read, and .1 would only show stale lines.)
    if ($lines.Count -lt 200 -and -not $unreadable -and -not $rawCapped -and (Test-Path -LiteralPath "$LogPath.1")) {
        $lines = @(Read-LogLines "$LogPath.1" (200 - $lines.Count)) + $lines
    }
    # An unreadable log is a problem, never an empty one.
    $problems += $unreadable
    $older = if ($rawFiles.Count -gt 1 -and $rawFiles[1].Count) { $rawFiles[1] }
    $lookAt = " Next: open it with notepad `"$LogPath`" to see why; if it is not the guard's log, rename it from an admin prompt and the guard starts a new one."
    if (-not $lines -and -not $unreadable -and $rawFiles -and ($rawFiles[0].Count -or $older)) {
        # Each file gets its own count: the lines of <log>.1 are not the log's.
        # Only the tail was read: say so, rather than give its size as the file's.
        $main = $rawFiles[0]
        $problems += if ($older) {
                $head = "The log at $LogPath has $(Format-Count $main.Count 'line')"
                if ($older.Capped) { "$head and none of the last $(Format-Count $older.Count 'line') of $($older.Path) are readable as guard entries.$lookAt" }
                else { "$head and $($older.Path) has $(Format-Count $older.Count 'line'), none readable as guard entries.$lookAt" }
            }
            elseif ($main.Capped) { "None of the last $(Format-Count $main.Count 'line') of the log at $LogPath are readable as guard entries.$lookAt" }
            else { "The log at $LogPath has $(Format-Count $main.Count 'line'), none readable as guard entries.$lookAt" }
    }
    elseif (-not $lines -and -not $unreadable) {
        $problems += if ($running) { 'The log is empty; the task is running now and has not written to it yet. Next: run status.ps1 again in a minute.' }
            elseif ($ran) { "The log is empty, although the task has run. Did the guard fail before it wrote a line? $dryRunNext" }
            else { "The log is empty; the guard has not run yet. Next: from an admin prompt run Start-ScheduledTask -TaskName $TaskName (install.ps1 if there is no such task)." }
    }
}

$last = if ($lines) { $lines[-1] } else { $null }
$age = if ($last) { ((Get-Date) - $last.when).TotalMinutes } else { $null }

# How often the task starts the guard, as the guard logged it. Lines from
# older guards lack the field (StrictMode throws on a missing property), and a
# value that isn't a positive number is ignored: both fall back to 5.
# A manual -AcceptElytraChanges run says nothing about the task's interval:
# newer guards leave the field out of its lines (an 'accepted' or a failed
# 'error' one), older guards logged their default (5) on 'accepted' lines.
# So the value comes from the last line that is not 'accepted' and has a
# usable interval_min, not simply from the last line.
# (The age above still comes from the very last line.)
$interval = 5
$candidates = @($lines | Where-Object { $_.result -ne 'accepted' })
[array]::Reverse($candidates)
foreach ($candidate in $candidates) {
    $field = $candidate.PSObject.Properties['interval_min']
    $n = 0.0
    if ($field -and [double]::TryParse("$($field.Value)", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -ge 1 -and $n -le 60) {
        $interval = [math]::Round($n)
        break
    }
}
$silentLimit = [math]::Max(15, 3 * $interval)

if ($last) {
    if ($age -gt $silentLimit) {
        # "Disabled or missing" is wrong when the task is running (a hung run: IgnoreNew
        # skips new starts; or one that only just started) or has run since the last
        # line without writing one.
        $silent = "The guard has not logged for $([math]::Round($age)) minutes."
        $problems += if ($ran -and $running -and ((Get-Date) - $lastRun).TotalMinutes -gt $silentLimit) {
                # A line newer than the start came from this run: it logged, then went quiet.
                $unstick = "Next: stop the stuck run from an admin prompt with: Stop-ScheduledTask -TaskName $TaskName; the next check starts a new one."
                if ($last.when -gt $lastRun) { "$silent The task has been running since $(Format-When $lastRun), last logged $(Format-When $last.when), and may be hung. $unstick" }
                else { "$silent The task has been running since $(Format-When $lastRun) without logging and may be hung. $unstick" }
            }
            elseif ($ran -and -not $running -and $lastRun -gt $last.when) {
                "$silent The task ran at $(Format-When $lastRun) but wrote no log line. See Event Viewer > Application, source ElytraGuard. $dryRunNext"
            }
            elseif ($ran -and $running) {
                # Started within the silent limit: the earlier runs were the silent ones.
                "$silent The task started $(Format-When $lastRun) and is running now. Next: run status.ps1 again in a few minutes."
            }
            elseif ($ran -and $taskState -and $taskState -ne 'Disabled') {
                # The task was read and is enabled: the task line says so, so do not ask.
                "The guard has not run for $([math]::Round($age)) minutes. The task is $taskState but has not started since $(Format-When $lastRun). Next: start it from an admin prompt with: Start-ScheduledTask -TaskName $TaskName"
            }
            else { "The guard has not run for $([math]::Round($age)) minutes. Is the ElytraGuard task disabled or missing? Next: check with Get-ScheduledTask -TaskName $TaskName from an admin prompt; Enable-ScheduledTask -TaskName $TaskName if it shows Disabled, install.ps1 again if it does not exist." }
    }

    # Look back at least an hour, and at least as far as the silent limit: a
    # warning from before the last gap between runs must not drop out while
    # the guard is not reported as silent.
    $window = [math]::Max(60, $silentLimit)
    $windowText = if ($window -eq 60) { 'hour' } else { "$window minutes" }
    $since = (Get-Date).AddMinutes(-$window)
    $recent = @($lines | Where-Object { $_.when -gt $since })
    $warns = @($recent | Where-Object { $_.level -eq 'warn' })
    $errors = @($recent | Where-Object { $_.level -eq 'error' })
    if ($warns -or $errors) {
        $counts = @()
        if ($errors) { $counts += Format-Count $errors.Count 'error' }
        if ($warns) { $counts += Format-Count $warns.Count 'warning' }
        $latest = @($recent | Where-Object { $_.level -in 'warn', 'error' })[-1]
        # 'Elytra changed' and an unverified record are cleared by accepting them;
        # the guard repeats them on every run until then. Any other warning or
        # error is explained in the log line.
        $acceptable = @($recent | Where-Object { $_.level -in 'warn', 'error' -and $_.PSObject.Properties['footprint'] -and $_.footprint -in 'changed', 'unverified' })
        # An accept that recorded the setup (the guard logs result 'accepted' with
        # footprint 'accepted', or 'recorded' when no record was left) ends it, but
        # only when it is newer than the newest warning or error of any kind: a
        # later one, even an unrelated one, is not covered by the accept.
        $acceptedAfter = @($recent | Where-Object { $_.result -eq 'accepted' -and $_.PSObject.Properties['footprint'] -and $_.footprint -in 'accepted', 'recorded' -and $_.when -gt $latest.when })
        $latestAcceptable = [bool]($latest.PSObject.Properties['footprint'] -and $latest.footprint -in 'changed', 'unverified')
        $leaves = if ($window -eq 60) { 'an hour' } else { "$window minutes" }
        $next = if ($acceptable -and $acceptedAfter) { "Next: an admin accepted Elytra's setup at $(Format-When $acceptedAfter[-1].when), after the last of these warnings; they leave this list once they are more than $leaves old. See the details with: Get-Content -LiteralPath `"$LogPath`" -Tail 5" }
            elseif ($latestAcceptable) { "Next: check what changed in Elytra, then accept it from an admin prompt: $guardCmd -AcceptElytraChanges" }
            else { "Next: see the details with: Get-Content -LiteralPath `"$LogPath`" -Tail 5" }
        $problems += "$($counts -join ' and ') in the last $windowText. Latest: $($latest.message) $next"
    }

    # A failed rotation is logged at level info (a warning every run would fill
    # the event log), so the counts above never see it, and a log held open by a
    # shipper grows unseen. The guard drops the field on the next run that does
    # not fail, so only the last line counts.
    $rotate = $last.PSObject.Properties['log_rotate']
    if ($rotate -and "$($rotate.Value)".StartsWith('failed', [StringComparison]::Ordinal)) {
        $reason = ("$($rotate.Value)" -replace '^failed:?\s*', '' -replace '\s+', ' ').Trim()
        if ($reason.Length -gt 120) { $reason = $reason.Substring(0, 117) + '...' }
        if (-not $reason) { $reason = 'no reason given' }
        $problems += "The log could not be rotated ($reason); it will keep growing until the file is released. Next: close the program that holds $LogPath or $LogPath.1 open (a log shipper, backup tool or viewer); the guard tries again at the next check."
    }

    # A grace line with uptime_min is the planned wait (uptime under GraceMinutes;
    # the guard stops Elytra when it is over), so a short interval or a long grace
    # period makes several in a row. Without uptime_min the guard never stops it.
    $lingering = @($lines | Select-Object -Last 4 | Where-Object {
            $_.service_state -eq 'Running' -and $_.game_running -eq $false -and
            -not ($_.result -eq 'grace' -and $_.PSObject.Properties['uptime_min'])
        })
    if ($lingering.Count -ge 4) {
        $problems += "Elytra has kept running without WARDOGS for the last 4 checks. Next: see why the guard left it with: Get-Content -LiteralPath `"$LogPath`" -Tail 8 (a grace line without uptime_min is the guard's planned leave-alone case when it cannot read when Elytra started: README, How it works, step 3)"
    }
}

# Elytra's state right now; fall back to the last run if the service can't be queried.
# The guard logs the service name it actually saw (it can find Elytra by its
# program path too), so ask for that name first, then the default one.
$names = @()
$logged = if ($last) { $last.PSObject.Properties['service'] } else { $null }
if ($logged -and $logged.Value -is [string] -and $logged.Value.Trim()) { $names += $logged.Value }
$names += $ServiceName
$state = $null
foreach ($name in $names) {
    try { $state = [string](Get-Service -Name $name -ErrorAction Stop).Status; break } catch { }
}
if (-not $state -and $last) {
    $state = if ($last.result -eq 'no_service') { 'NotInstalled' } else { $last.service_state }
}

if ($problems) {
    Write-Host 'ElytraGuard: NOT OK' -ForegroundColor Red
    $problems | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
}
else {
    Write-Host 'ElytraGuard: OK' -ForegroundColor Green
}

switch ($state) {
    'Running' {
        Write-Host '  Elytra anti-cheat is running right now.'
        if ($last.result -eq 'game_running') { Write-Host '  WARDOGS was open at the last check, so it is left alone.' }
        elseif ($last.result -eq 'grace' -and $last.PSObject.Properties['uptime_min']) { Write-Host '  It started recently; the guard stops it if WARDOGS stays closed.' }
        elseif ($last.result -eq 'grace') { Write-Host '  The guard could not read when it started, so it leaves it alone.' }
        break
    }
    'Stopped' { Write-Host '  Elytra anti-cheat is stopped right now.'; break }
    'NotInstalled' { Write-Host '  Elytra anti-cheat is not installed.'; break }
    { $_ } { Write-Host "  Elytra anti-cheat is '$state' right now." }
}

if ($last) {
    $ago = if ($age -lt 1) { 'just now' }
    elseif ($age -lt 120) { "$([math]::Round($age)) min ago" }
    else { "$([math]::Round($age / 60)) h ago" }
    Write-Host "  Last check $ago (checks run every $interval min)."

    # Collapse runs that logged the same thing into one line.
    $groups = @()
    foreach ($l in $lines) {
        # A routine "same" check counts as nothing new; recording or updating the baseline does.
        $fp = if ($l.footprint -ne 'same') { $l.footprint }
        $idleState = if ($l.result -eq 'idle') { $l.service_state }
        $key = "$($l.result)|$($l.level)|$($l.message)|$fp|$([bool]$l.PSObject.Properties['uptime_min'])|$idleState"
        if ($groups -and $groups[-1].key -eq $key) {
            $groups[-1].end = $l.when
            $groups[-1].count++
        }
        else {
            $groups += [pscustomobject]@{ key = $key; start = $l.when; end = $l.when; count = 1; entry = $l }
        }
    }
    $shown = @($groups | Select-Object -Last 5 | ForEach-Object {
        $label = Format-When $_.start
        if ($_.count -gt 1 -and $_.end -ne $_.start) {
            $label = if ($_.end.Date -eq $_.start.Date) { "$label-$($_.end.ToString('HH:mm'))" } else { "$label - $($_.end.ToString('MM-dd HH:mm'))" }
        }
        $text = Get-Description $_.entry
        if ($_.count -gt 1) { $text += " ($($_.count) checks)" }
        $color = switch ($_.entry.level) { 'warn' { 'Yellow' } 'error' { 'Red' } default { $null } }
        [pscustomobject]@{ label = $label; text = $text; color = $color }
    })
    $width = ($shown | ForEach-Object { $_.label.Length } | Measure-Object -Maximum).Maximum

    Write-Host ''
    Write-Host 'What happened:'
    foreach ($s in $shown) {
        $row = "  $($s.label.PadRight($width))  $($s.text)"
        if ($s.color) { Write-Host $row -ForegroundColor $s.color } else { Write-Host $row }
    }
}

Write-Host ''
Write-Host $taskNote -ForegroundColor DarkGray
# The guard never goes online, so it can't say when an update is out.
if ($last -and $last.version) {
    Write-Host "Version $($last.version). New versions: https://github.com/superhelten/elytraguard/releases" -ForegroundColor DarkGray
}
if ($problems) { exit 1 }
