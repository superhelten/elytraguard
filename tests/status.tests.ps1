<#
.SYNOPSIS
    Runs status.ps1 against generated logs and checks its output and exit
    code, under both Windows PowerShell 5.1 and PowerShell 7 when present.
    Logs live in a temp folder. The cases that need a scheduled task register
    a short-lived one under a name of its own (and remove it in a finally),
    which takes admin rights: without them those cases are skipped with a
    note, or fail when the CI variable is set (the runner is admin there).
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$status = Join-Path $PSScriptRoot '..\status.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-tests-$PID"
New-Item -ItemType Directory -Force $work | Out-Null

# Any name that can't exist, so status.ps1 falls back to the log for Elytra's state.
$noService = 'ElytraGuardTestNoSuchService'
# Likewise for the scheduled task: status.ps1 must not read a real ElytraGuard
# task on the machine running the tests. Cases that need a task register their
# own under a unique name (see 'task' below) and remove it afterwards.
$noTask = 'ElytraGuardTestNoSuchTask'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# Timestamps are relative to the moment Line runs, and status.ps1 measures age
# against the moment it runs. Every case therefore holds its log (and any
# expectation that reads the clock) in a scriptblock that the loop below calls
# right before launching status.ps1; building them up front made later cases
# older by the time all earlier cases (two hosts, ~1 s each) had run.
function Line([double]$minutesAgo, [string]$result, [hashtable]$extra = @{}) {
    $entry = @{
        time    = (Get-Date).ToUniversalTime().AddMinutes(-$minutesAgo).ToString('o')
        version = 'test'
        level   = 'info'
        service = 'Elytra.Service'
        result  = $result
    }
    foreach ($k in $extra.Keys) { $entry[$k] = $extra[$k] }
    $entry | ConvertTo-Json -Compress
}
# Written as the guard writes it: UTF-8 without a BOM, CRLF after each line.
# (Set-Content -Encoding UTF8 adds a BOM in 5.1, which hides the bug.)
function Write-TestLog([string]$path, $lines) {
    $text = (@($lines) | ForEach-Object { "$_`r`n" }) -join ''
    [IO.File]::WriteAllBytes($path, [Text.UTF8Encoding]::new($false).GetBytes($text))
}
$playing = @{ service_state = 'Running'; game_running = $true; game_dir_found = $true }
$waiting = @{ service_state = 'Running'; game_running = $false; game_dir_found = $true; uptime_min = 3 }
$stopped = @{ service_state = 'Stopped'; game_running = $false; game_dir_found = $true; uptime_min = 59.5 }
$idle = @{ service_state = 'Stopped' }
# Built from code points: this file is read as ANSI by Windows PowerShell 5.1 (no BOM).
$eAcute = [string][char]0xE9
$aTilde = [string][char]0xC3
# The commands the guard's README documents, as status.ps1 must print them (the
# variable is left for the user's PowerShell to expand, so the quotes are single).
$guardCmd = 'powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramFiles\ElytraGuard\elytraguard.ps1"'
$acceptCmd = "$guardCmd -AcceptElytraChanges"
$dryRunCmd = "$guardCmd -DryRun"
# What a failing run needs: a normal run prints nothing and a non-admin cannot write
# the log; a dry run logs its result but waits while WARDOGS is open.
$dryRunNext = "Next: from an admin prompt, with WARDOGS closed, run: $dryRunCmd (it stops nothing and writes its result to the log, not to the screen), then run status.ps1 again."

$cases = @(
    @{
        name = 'normal session'
        log  = { @((Line 20 game_running $playing), (Line 15 game_running $playing), (Line 10 game_running $playing),
                 (Line 5 stopped $stopped), (Line 0.5 idle $idle)) }
        exit = 0
        want = @('ElytraGuard: OK', 'Elytra anti-cheat is stopped right now', 'Last check just now',
                 'WARDOGS open, Elytra left running (3 checks)', 'WARDOGS closed, Elytra stopped by ElytraGuard',
                 'Nothing to do, Elytra already stopped', 'Scheduled task',
                 'Version test. New versions: https://github.com/superhelten/elytraguard/releases')
        not  = @('service=', 'game_running', 'NOT OK', "'Stopped'")
    }
    @{
        # The guard logs how long after the game closed it stopped Elytra.
        name = 'stopped after the game closed'
        log  = { @((Line 10 game_running $playing), (Line 5 stopped ($stopped + @{ after_game_s = 47 })), (Line 0.5 idle $idle)) }
        exit = 0
        want = @('WARDOGS closed, Elytra stopped by ElytraGuard 47 s later')
    }
    @{
        # grace with uptime_min is the planned wait (uptime under GraceMinutes); the
        # guard stops Elytra when it is over. A short interval or a long grace period
        # makes four of them in a row, which is not Elytra lingering.
        name = 'four grace waits with uptime_min are not lingering'
        log  = { @((Line 16 grace $waiting), (Line 11 grace $waiting), (Line 6 grace $waiting), (Line 1 grace $waiting)) }
        exit = 0
        want = @('ElytraGuard: OK', 'Elytra anti-cheat is running right now', 'Elytra started recently, waiting (4 checks)')
        not  = @('NOT OK', 'kept running', "'Running'")
    }
    @{
        # No uptime_min: the guard could not read when the service started and never
        # stops Elytra, so four of these are Elytra lingering.
        name = 'Elytra lingers'
        log  = { @((Line 16 grace @{ service_state = 'Running'; game_running = $false }), (Line 11 grace @{ service_state = 'Running'; game_running = $false }),
                   (Line 6 grace @{ service_state = 'Running'; game_running = $false }), (Line 1 grace @{ service_state = 'Running'; game_running = $false })) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'Elytra has kept running without WARDOGS for the last 4 checks',
                 'Elytra anti-cheat is running right now', 'the guard could not read when it started; left alone (4 checks)')
        not  = @("'Running'")
    }
    @{
        # An error line with Elytra running and no game is not a planned wait: it counts.
        name = 'error lines with Elytra running and no game count as lingering'
        log  = { @((Line 16 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false }),
                   (Line 11 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false }),
                   (Line 6 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false }),
                   (Line 1 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false })) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'Elytra has kept running without WARDOGS for the last 4 checks')
    }
    @{
        # Planned waits do not count, but they do not hide a line that does.
        name = 'a planned wait among lingering lines does not complete the four'
        log  = { @((Line 16 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false }),
                   (Line 11 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false }),
                   (Line 6 error @{ level = 'error'; message = 'boom'; service_state = 'Running'; game_running = $false }),
                   (Line 1 grace $waiting)) }
        exit = 1
        want = @('ElytraGuard: NOT OK', '3 errors in the last hour')
        not  = @('kept running')
    }
    @{
        # No uptime_min: the guard could not read when the service started and
        # returns grace on every run, so it never stops Elytra. No promise to stop.
        name = 'grace without uptime_min does not say the guard stops Elytra'
        log  = { @((Line 1 grace @{ service_state = 'Running'; game_running = $false; game_dir_found = $true })) }
        service = 'EventLog'
        exit = 0
        want = @('Elytra anti-cheat is running right now', 'could not read when it started')
        not  = @('the guard stops it', 'started recently')
    }
    @{
        # With uptime_min the guard stops Elytra once the grace period is over.
        name = 'grace with uptime_min says the guard stops Elytra'
        log  = { @((Line 1 grace $waiting)) }
        service = 'EventLog'
        exit = 0
        want = @('It started recently; the guard stops it if WARDOGS stays closed.', 'Elytra started recently, waiting')
        not  = @('could not read')
    }
    @{
        name = 'grace lines with and without uptime_min are not merged'
        log  = { @((Line 6 grace @{ service_state = 'Running'; game_running = $false }), (Line 1 grace $waiting)) }
        exit = 0
        want = @('Elytra started recently, waiting', 'could not read when it started')
        not  = @('(2 checks)')
    }
    # Each verdict and each line of text status.ps1 can say, tied to the state
    # that must produce it (the log line and Elytra's state), so a text that
    # says something else than what happened fails here.
    @{
        name = 'dry run says nothing was stopped'
        log  = { @((Line 1 would_stop $waiting)) }
        exit = 0
        want = @('Dry run: would have stopped Elytra')
        not  = @('WARDOGS closed', 'Nothing to do')
    }
    @{
        name = 'an unknown result is shown as it was logged'
        log  = { @((Line 1 frobnicated @{ service_state = 'Stopped' })) }
        exit = 0
        want = @("Result 'frobnicated'")
    }
    @{
        # idle is logged for any state but Running; "already stopped" is only true for Stopped.
        name = 'idle while Elytra is stopping is not called stopped'
        log  = { @((Line 3 idle $idle), (Line 2 idle $idle), (Line 1 idle @{ service_state = 'Stop Pending' })) }
        exit = 0
        want = @('Nothing to do, Elytra already stopped (2 checks)', 'Nothing to do, Elytra was not running (Stop Pending)',
                 "Elytra anti-cheat is 'Stop Pending' right now")
        not  = @('already stopped (3 checks)')
    }
    @{
        name = 'game open at the last check says it is left alone'
        log  = { @((Line 1 game_running $playing)) }
        exit = 0
        want = @('Elytra anti-cheat is running right now', 'WARDOGS was open at the last check, so it is left alone')
        not  = @('started recently', 'could not read when it started')
    }
    @{
        name = 'grace with uptime_min says the guard stops it if WARDOGS stays closed'
        log  = { @((Line 1 grace $waiting)) }
        exit = 0
        want = @('Elytra anti-cheat is running right now', 'It started recently; the guard stops it if WARDOGS stays closed')
        not  = @('WARDOGS was open', 'could not read when it started')
    }
    @{
        name = 'grace without uptime_min says the guard leaves it alone'
        log  = { @((Line 1 grace @{ service_state = 'Running'; game_running = $false })) }
        exit = 0
        want = @('Elytra is running, the guard could not read when it started; left alone',
                 'The guard could not read when it started, so it leaves it alone')
        not  = @('started recently')
    }
    @{
        name = 'errors and warnings are counted apart'
        log  = { @((Line 3 game_running ($playing + @{ level = 'warn'; message = 'one' })), (Line 2 game_running ($playing + @{ level = 'warn'; message = 'two' })),
                   (Line 1 error @{ level = 'error'; message = 'boom'; service_state = 'Running' })) }
        exit = 1
        want = @('1 error and 2 warnings in the last hour. Latest: boom', 'Error: boom')
    }
    @{
        name = 'a check more than two hours ago is told in hours'
        log  = { @((Line 180 idle $idle)) }
        exit = 1
        want = @('The guard has not run for 180 minutes', 'Last check 3 h ago')
        not  = @('min ago')
    }
    @{
        name = 'guard stopped running'
        log  = { @((Line 35 idle $idle), (Line 30 idle $idle)) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The guard has not run for 30 minutes', 'Last check 30 min ago',
                 'Nothing to do, Elytra already stopped (2 checks)')
    }
    @{
        # install.ps1 allows -IntervalMinutes up to 60; the guard logs it as interval_min.
        name = 'a 30 min interval is not silent after 40 min'
        log  = { @((Line 45 idle ($idle + @{ interval_min = 30 })), (Line 40 idle ($idle + @{ interval_min = 30 }))) }
        exit = 0
        want = @('ElytraGuard: OK', 'Last check 40 min ago (checks run every 30 min)')
        not  = @('has not run')
    }
    @{
        name = 'a 30 min interval is silent after 100 min'
        log  = { @((Line 100 idle ($idle + @{ interval_min = 30 }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The guard has not run for 100 minutes', 'checks run every 30 min')
    }
    @{
        # A manual -AcceptElytraChanges run logs the default interval_min = 5, whatever
        # the task was installed with; the task's own interval is on the line before.
        name = 'an accepted line does not change a 30 min interval'
        log  = { @((Line 25 idle ($idle + @{ interval_min = 30 })), (Line 20 accepted ($idle + @{ interval_min = 5 }))) }
        exit = 0
        want = @('ElytraGuard: OK', 'Last check 20 min ago (checks run every 30 min)', "An admin accepted Elytra's current setup")
        not  = @('has not run', 'NOT OK')
    }
    @{
        # A failed manual -AcceptElytraChanges run ends as an 'error' line; the guard
        # leaves interval_min out of it, so the interval comes from the idle line before.
        name = 'a manual error line without interval_min keeps a 30 min interval'
        log  = { @((Line 25 idle ($idle + @{ interval_min = 30 })), (Line 20 error @{ level = 'error'; message = 'Elytra setup was not recorded'; service_state = 'Running' })) }
        exit = 1
        want = @('1 error in the last 90 minutes', 'Last check 20 min ago (checks run every 30 min)', 'Elytra setup was not recorded')
        not  = @('has not run')
    }
    @{
        # Old guards logged interval_min = 5 on an 'accepted' line, and a line with a
        # bad value is skipped too: the last good value (30) wins.
        name = 'lines without a usable interval_min are skipped'
        log  = { @((Line 30 idle ($idle + @{ interval_min = 30 })), (Line 25 idle ($idle + @{ interval_min = 'soon' })), (Line 20 accepted ($idle + @{ interval_min = 5 }))) }
        exit = 0
        want = @('ElytraGuard: OK', 'Last check 20 min ago (checks run every 30 min)')
        not  = @('has not run', 'NOT OK')
    }
    @{
        name = 'a 5 min interval is silent after 20 min'
        log  = { @((Line 25 idle ($idle + @{ interval_min = 5 })), (Line 20 idle ($idle + @{ interval_min = 5 }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The guard has not run for 20 minutes', 'checks run every 5 min')
    }
    @{
        name = 'warning line'
        log  = { @((Line 1 game_running ($playing + @{ level = 'warn'; message = 'WARDOGS install folder not found' }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', '1 warning in the last hour', 'WARDOGS install folder not found',
                 'WARDOGS open, Elytra left running')
    }
    @{
        name = 'error line'
        log  = { @((Line 1 error @{ level = 'error'; message = 'Access is denied'; service_state = 'Running' })) }
        exit = 1
        want = @('ElytraGuard: NOT OK', '1 error in the last hour', 'Error: Access is denied')
    }
    @{
        # The guard writes UTF-8 without a BOM; Windows PowerShell 5.1 reads a
        # file without -Encoding as ANSI, which turns the e-acute into two other characters.
        name = 'a non-ASCII error message is shown unchanged'
        log  = { @((Line 1 error @{ level = 'error'; message = "Caf${eAcute} not found"; service_state = 'Running' })) }
        exit = 1
        want = @('1 error in the last hour', "Error: Caf${eAcute} not found")
        not  = @("Caf${aTilde}")
    }
    @{
        name = 'a non-ASCII warning is shown unchanged in the problem list'
        log  = { @((Line 1 game_running ($playing + @{ level = 'warn'; message = "Caf${eAcute} not found" }))) }
        exit = 1
        want = @("1 warning in the last hour. Latest: Caf${eAcute} not found")
    }
    @{
        # The warning window follows the silent limit (3 x 30 = 90 min), so a
        # warning from 70 min ago is still shown while the guard is not silent.
        name = 'a warning older than an hour is shown with a 30 min interval'
        log  = { @((Line 70 game_running ($playing + @{ level = 'warn'; message = 'WARDOGS install folder not found'; interval_min = 30 })),
                 (Line 0.5 idle ($idle + @{ interval_min = 30 }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', '1 warning in the last 90 minutes. Latest: WARDOGS install folder not found')
        not  = @('in the last hour', 'has not run')
    }
    @{
        # With the default interval the window stays at one hour.
        name = 'a warning older than an hour is not shown with a 5 min interval'
        log  = { @((Line 70 game_running ($playing + @{ level = 'warn'; message = 'WARDOGS install folder not found'; interval_min = 5 })),
                 (Line 0.5 idle ($idle + @{ interval_min = 5 }))) }
        exit = 0
        want = @('ElytraGuard: OK')
        not  = @('NOT OK', 'in the last')
    }
    @{
        # The guard moves the log to <log>.1 at 1 MB, so right after a rotation the
        # warning of ten minutes ago is only there (the new log holds one line).
        name = 'a recent warning in the rotated log is shown'
        log1 = { @((Line 10 game_running ($playing + @{ level = 'warn'; message = 'WARDOGS install folder not found' }))) }
        log  = { @((Line 0.5 idle $idle)) }
        exit = 1
        want = @('ElytraGuard: NOT OK', '1 warning in the last hour. Latest: WARDOGS install folder not found',
                 'Last check just now', 'WARDOGS open, Elytra left running (warning: WARDOGS install folder not found)')
    }
    @{
        # A warning from before the window stays out, also when it sits in the rotated log.
        name = 'an old warning in the rotated log is not shown'
        log1 = { @((Line 300 game_running ($playing + @{ level = 'warn'; message = 'WARDOGS install folder not found' }))) }
        log  = { @((Line 0.5 idle $idle)) }
        exit = 0
        want = @('ElytraGuard: OK', 'Last check just now')
        not  = @('NOT OK', 'in the last')
    }
    @{
        # The last 4 checks may straddle the rotation; the last check is the newest line of the new log.
        name = 'Elytra lingers across a rotation'
        # Grace lines without uptime_min: with uptime_min they are a planned wait and do not count.
        log1 = { @((Line 16 grace @{ service_state = 'Running'; game_running = $false }), (Line 11 grace @{ service_state = 'Running'; game_running = $false })) }
        log  = { @((Line 6 grace @{ service_state = 'Running'; game_running = $false }), (Line 1 grace @{ service_state = 'Running'; game_running = $false })) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'Elytra has kept running without WARDOGS for the last 4 checks',
                 'Last check 1 min ago', 'the guard could not read when it started; left alone (4 checks)')
    }
    @{
        name = 'Elytra not installed'
        log  = { @((Line 1 no_service @{ service = $null })) }
        exit = 0
        want = @('ElytraGuard: OK', 'Elytra anti-cheat is not installed', 'Elytra is not installed')
        not  = @("'NotInstalled'")
    }
    @{
        name = 'older runs show their date'
        log  = { @((Line 1500 idle $idle), (Line 1495 idle $idle), (Line 2 game_running $playing)) }
        exit = 0
        want = { @((Get-Date).AddMinutes(-1500).ToString('MM-dd'), 'Nothing to do, Elytra already stopped (2 checks)') }
    }
    @{
        name = 'a stretch across midnight dates both ends'
        log  = { @((Line 1500 idle $idle), (Line 1 idle $idle)) }
        exit = 0
        want = { @(" - $((Get-Date).ToString('MM-dd')) ", 'Nothing to do, Elytra already stopped (2 checks)') }
    }
    # A rotation that fails (a log shipper holds the file) is logged at level info,
    # on that run's line only, so nothing else in status.ps1 would see a log that
    # grows past 1 MB. Only the last line counts: the guard drops the field on
    # the next run that rotates (or does not need to).
    @{
        name = 'a failed log rotation on the last line is reported'
        log  = { @((Line 6 idle $idle), (Line 1 idle ($idle + @{ log_rotate = 'failed: The process cannot access the file because it is being used by another process.' }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The log could not be rotated (The process cannot access the file because it is being used by another process.)',
                 'it will keep growing until the file is released')
        not  = @('in the last hour', 'ElytraGuard: OK')
    }
    @{
        name = 'a failed log rotation is the only thing reported when the line is info'
        log  = { @((Line 1 idle ($idle + @{ log_rotate = 'failed: locked' }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The log could not be rotated (locked)')
        not  = @('warning', 'error', 'has not run')
    }
    @{
        # A long (or multi-line) reason is shortened to one line.
        name = 'a long log rotation failure is shortened'
        log  = { @((Line 1 idle ($idle + @{ log_rotate = ('failed: ' + ('x' * 300) + "`r`nsecond line") }))) }
        exit = 1
        want = @(('The log could not be rotated (' + ('x' * 100)), '...); it will keep growing')
        not  = @(('x' * 130), 'second line')
    }
    @{
        # A reason on two lines, well under 120 characters: the line break and the
        # indent become one space (the 300-character case above cuts the reason
        # before the second line, so it does not pin the merge).
        name = 'a multi-line log rotation failure is joined into one line'
        log  = { @((Line 1 idle ($idle + @{ log_rotate = "failed: locked`r`n  by Docker" }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The log could not be rotated (locked by Docker)')
        not  = @('...', "`n  by")
    }
    @{
        # Only the newest line counts, also when the older one sits in <log>.1: an
        # error and a failed rotation there, from before the window, are history.
        name = 'an old error and failed rotation in the rotated log are not reported'
        log1 = { @((Line 120 idle ($idle + @{ level = 'error'; message = 'boom'; log_rotate = 'failed: locked' }))) }
        log  = { @((Line 1 idle $idle)) }
        exit = 0
        want = @('ElytraGuard: OK')
        not  = @('rotated', 'keep growing', 'NOT OK', 'boom')
    }
    @{
        name = 'a last line without log_rotate says nothing about rotation'
        log  = { @((Line 6 idle $idle), (Line 1 idle $idle)) }
        exit = 0
        want = @('ElytraGuard: OK')
        not  = @('rotated', 'keep growing')
    }
    @{
        # The failure is on an older line; the last run left no note, so the file was released.
        name = 'a failed log rotation on an older line is not reported'
        log  = { @((Line 11 idle ($idle + @{ log_rotate = 'failed: locked' })), (Line 6 idle $idle), (Line 1 idle $idle)) }
        exit = 0
        want = @('ElytraGuard: OK')
        not  = @('rotated', 'keep growing', 'NOT OK')
    }
    @{
        # Only a field that says 'failed' counts; an empty one does not.
        name = 'an empty log_rotate on the last line is not reported'
        log  = { @((Line 1 idle ($idle + @{ log_rotate = '' }))) }
        exit = 0
        want = @('ElytraGuard: OK')
        not  = @('rotated', 'keep growing')
    }
    @{
        # The rotation failure is also found when the older lines sit in the rotated log.
        name = 'a failed log rotation on the last line is reported with a rotated log present'
        log1 = { @((Line 10 idle $idle)) }
        log  = { @((Line 1 idle ($idle + @{ log_rotate = 'failed: locked' }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The log could not be rotated (locked)')
    }
    @{
        name = 'Elytra updated'
        log  = { @((Line 11 idle ($idle + @{ footprint = 'recorded' })), (Line 6 idle ($idle + @{ footprint = 'same' })),
                 (Line 1 idle ($idle + @{ footprint = 'updated'; message = 'Elytra updated: service.exe changed (ABCD1234)' }))) }
        exit = 0
        want = @('ElytraGuard: OK', "Nothing to do, Elytra already stopped (recorded Elytra's setup)",
                 'Nothing to do, Elytra already stopped' + [Environment]::NewLine,
                 'Nothing to do, Elytra already stopped (Elytra updated: service.exe changed (ABCD1234))')
    }
    @{
        name = 'Elytra changed'
        log  = { @((Line 1 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = "Elytra changed: start type 'Manual' -> 'Auto'" }))) }
        exit = 1
        want = @('ElytraGuard: NOT OK', "1 warning in the last hour. Latest: Elytra changed: start type 'Manual' -> 'Auto'")
    }
    @{
        name = 'changes accepted'
        log  = { @((Line 1 accepted ($idle + @{ footprint = 'accepted' }))) }
        exit = 0
        want = @('ElytraGuard: OK', "An admin accepted Elytra's current setup")
    }
    @{
        # -AcceptElytraChanges without Elytra logs no service name; footprint 'accepted'
        # means it removed the old record (baseline file and/or seal).
        name = 'changes accepted without Elytra installed'
        log  = { @((Line 1 accepted ($idle + @{ footprint = 'accepted'; service = $null }))) }
        exit = 0
        want = @('ElytraGuard: OK', "An admin accepted that Elytra is gone; its old record of Elytra's setup was removed")
        not  = @('accepted Elytra', 'nothing was recorded')
    }
    @{
        # No service and no footprint: there was no record or seal to remove.
        name = 'accept without Elytra and without a record to remove'
        log  = { @((Line 1 accepted ($idle + @{ service = $null }))) }
        exit = 0
        want = @('ElytraGuard: OK', 'An admin ran accept while Elytra was not installed; nothing was recorded')
        not  = @('accepted Elytra', 'was removed')
    }
    @{
        name = 'empty log'
        log  = { @() }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'The log is empty')
        not  = @('Exception', 'null')
    }
    @{
        # A read failure used to look like an empty log. 'hold' keeps a file open
        # without sharing while status.ps1 runs ('log' or 'log1', the rotated one).
        name = 'a log that cannot be read is not called empty'
        log  = { @((Line 1 idle $idle)) }
        hold = 'log'
        exit = 1
        want = @('ElytraGuard: NOT OK', 'could not be read')
        not  = @('is empty', 'Exception')
    }
    @{
        name = 'a rotated log that cannot be read is reported'
        log  = { @((Line 1 idle $idle)) }
        log1 = { @((Line 30 idle $idle)) }
        hold = 'log1'
        exit = 1
        want = @('ElytraGuard: NOT OK', 'elytraguard.log.1 could not be read')
        not  = @('is empty', 'Exception')
    }
    @{
        name = 'a log with no line that parses is not called empty'
        log  = { @('not json at all', '{"truncated": ') }
        exit = 1
        want = @('ElytraGuard: NOT OK', '2 lines, none readable as guard entries')
        not  = @('is empty', 'Exception')
    }
    @{
        # status.ps1 reads only the last 200 lines; that count is not the size of the log.
        name = 'a long log with no line that parses does not give its tail as its size'
        log  = { 1..250 | ForEach-Object { "not json, line $_" } }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'None of the last 200 lines of the log at', 'readable as guard entries')
        not  = @('250 lines', 'has 200 lines', '200 lines, none', 'is empty', 'Exception')
    }
    @{
        # 3 lines here, then (none of them parsed) the newest 200 of the 250 in the rotated log: 203 read, more exist.
        name = 'a short log and a long rotated log with no line that parses'
        log  = { 1..3 | ForEach-Object { "not json, line $_" } }
        log1 = { 1..250 | ForEach-Object { "not json, old line $_" } }
        exit = 1
        # Each file is named with its own count: 200 of the 203 lines are in the rotated log, not in this one.
        want = @('ElytraGuard: NOT OK', 'has 3 lines and none of the last 200 lines of', 'elytraguard.log.1 are readable as guard entries')
        not  = @('has 203 lines', '203 lines', '253 lines', 'None of the last 203', 'is empty', 'Exception')
    }
    @{
        # The lines of the rotated log are not the log's: 3 here and 5 there, not 8 in one file.
        name = 'a short log and a short rotated log with no line that parses are counted per file'
        log  = { 1..3 | ForEach-Object { "not json, line $_" } }
        log1 = { 1..5 | ForEach-Object { "not json, old line $_" } }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'has 3 lines and', 'elytraguard.log.1 has 5 lines, none readable as guard entries')
        not  = @('has 8 lines', '8 lines', 'is empty', 'Exception')
    }
    @{
        # 250 lines here, none parsed: the cap was hit and the start of the log was never read.
        # The rotated log would be stale lines before it; it must not be read or counted.
        name = 'a long log with no line that parses does not pull in the rotated log'
        log  = { 1..250 | ForEach-Object { "not json, line $_" } }
        log1 = { 1..250 | ForEach-Object { "not json, old line $_" } }
        exit = 1
        want = @('ElytraGuard: NOT OK', 'None of the last 200 lines of the log at', 'readable as guard entries')
        not  = @('400 lines', 'last 400', '450 lines', 'elytraguard.log.1', 'has 200 lines', 'is empty', 'Exception')
    }
    @{
        name = 'missing log'
        log  = $null
        exit = 1
        want = @('ElytraGuard: NOT OK', 'No log at')
    }
    @{
        name = 'live service state wins over the log'
        log  = { @((Line 1 idle $idle)) }
        service = 'EventLog'
        exit = 0
        want = @('Elytra anti-cheat is running right now')
    }
    @{
        # The guard logs the service name it actually saw (it also finds Elytra by
        # its program path). status.ps1 asks Windows for that name first; the
        # default name given here does not exist, and the logged state is stale.
        name = 'the service name in the log is the one asked about'
        log  = { @((Line 1 idle @{ service = 'EventLog'; service_state = 'Stopped' })) }
        exit = 0
        want = @('Elytra anti-cheat is running right now')
        not  = @('is stopped right now')
    }
    @{
        # No such service by the logged name either: fall back to the log's state.
        name = 'a logged service name that does not exist falls back to the log'
        log  = { @((Line 1 idle @{ service = 'ElytraGuardTestNoSuchLoggedService'; service_state = 'Stopped' })) }
        exit = 0
        want = @('Elytra anti-cheat is stopped right now')
        not  = @('running right now')
    }
    @{
        # Not "need an admin prompt": that is for a task that can't be read.
        name = 'missing task is reported as not found'
        log  = { @((Line 1 idle $idle)) }
        exit = 0
        want = @('ElytraGuard: OK', "Scheduled task 'ElytraGuardTestNoSuchTask' was not found")
        not  = @('need an admin prompt', 'could not be read')
    }
    @{
        # A registered task needs an elevated prompt (the CI runner is admin).
        name = 'enabled task is shown with its state'
        log  = { @((Line 1 idle $idle)) }
        task = 'Ready'
        exit = 0
        want = @('ElytraGuard: OK', 'Scheduled task: Ready')
        not  = @('is disabled', 'was not found', 'need an admin prompt')
    }
    @{
        name = 'disabled task is a problem'
        log  = { @((Line 1 idle $idle)) }
        task = 'Disabled'
        exit = 1
        want = { @('ElytraGuard: NOT OK', "The $taskName task is disabled.", 'Scheduled task: Disabled') }
        not  = @('was not found', 'need an admin prompt', 'The guard has not run')
    }
    # M5: every line that says what is wrong also says what to do now. Each case
    # below lists the command or action its problem line must carry after 'Next: '.
    # Wording that is not a command is matched too, so the line cannot drop it.
    @{
        name = 'next step: Elytra changed says to check, then gives the accept command'
        log  = { @((Line 1 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = "Elytra changed: start type 'Manual' -> 'Auto'" }))) }
        exit = 1
        want = @('Next: check what changed in Elytra, then accept it from an admin prompt: ' + $acceptCmd)
        not  = @('Get-Content')
    }
    @{
        name = 'next step: an unverified record of Elytra gives the accept command'
        log  = { @((Line 1 idle ($idle + @{ footprint = 'unverified'; level = 'warn'; message = "The record of Elytra's setup has no seal from ElytraGuard; check Elytra, then run -AcceptElytraChanges" }))) }
        exit = 1
        want = @('Next: check what changed in Elytra, then accept it from an admin prompt: ' + $acceptCmd)
    }
    @{
        name = 'next step: another warning points to the log'
        log  = { @((Line 1 idle ($idle + @{ level = 'warn'; message = 'WARDOGS install folder not found; using known process names only' }))) }
        exit = 1
        want = @('Next: see the details with: Get-Content -LiteralPath "', '" -Tail 5')
        not  = @('-AcceptElytraChanges')
    }
    @{
        name = 'next step: a failed log rotation says which file to release'
        log  = { @((Line 1 idle ($idle + @{ log_rotate = 'failed: locked' }))) }
        exit = 1
        want = @('Next: close the program that holds ', 'elytraguard.log.1 open (a log shipper, backup tool or viewer)')
    }
    @{
        # No Stop-Service advice: a grace line without uptime_min is the guard's
        # deliberate leave-alone case, and a plain Stop-Service can hang (the guard
        # uses -NoWait).
        name = 'next step: lingering says where to look and does not advise Stop-Service'
        log  = { @((Line 16 grace @{ service_state = 'Running'; game_running = $false }), (Line 11 grace @{ service_state = 'Running'; game_running = $false }),
                   (Line 6 grace @{ service_state = 'Running'; game_running = $false }), (Line 1 grace @{ service_state = 'Running'; game_running = $false })) }
        exit = 1
        want = @('last 4 checks. Next: see why the guard left it with: Get-Content -LiteralPath "', '" -Tail 8 (a grace line without uptime_min is the guard''s planned leave-alone case', 'README, How it works, step 3)')
        not  = @('Stop-Service', 'from an admin prompt')
    }
    @{
        # The guard logs result 'accepted' with footprint 'accepted' when -AcceptElytraChanges
        # recorded the setup. Warnings before it stay in the window, but accepting again does nothing.
        name = 'next step: no accept advice once an accept is newer than the last changed warning'
        log  = { @((Line 30 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = "Elytra changed: start type 'Manual' -> 'Auto'" })),
                   (Line 20 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = "Elytra changed: start type 'Manual' -> 'Auto'" })),
                   (Line 10 accepted ($idle + @{ footprint = 'accepted' })), (Line 1 idle ($idle + @{ footprint = 'same' }))) }
        exit = 1
        want = @('2 warnings in the last hour.', 'Next: an admin accepted Elytra''s setup at ', ', after the last of these warnings; they leave this list once they are more than an hour old. See the details with: Get-Content -LiteralPath "')
        not  = @('-AcceptElytraChanges', 'then accept it')
    }
    @{
        name = 'next step: an accept newer than an unverified warning ends the accept advice too'
        log  = { @((Line 20 idle ($idle + @{ footprint = 'unverified'; level = 'warn'; message = "The record of Elytra's setup has no seal from ElytraGuard; check Elytra, then run -AcceptElytraChanges" })),
                   (Line 10 accepted ($idle + @{ footprint = 'recorded' })), (Line 1 idle ($idle + @{ footprint = 'same' }))) }
        exit = 1
        want = @('Next: an admin accepted Elytra''s setup at ')
        not  = @('then accept it', 'admin prompt: ')
    }
    @{
        # A new changed warning after the accept is a new change: accept advice again.
        name = 'next step: a changed warning newer than the accept brings the accept advice back'
        log  = { @((Line 30 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: first' })),
                   (Line 20 accepted ($idle + @{ footprint = 'accepted' })),
                   (Line 5 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: second' }))) }
        exit = 1
        want = @('Latest: Elytra changed: second Next: check what changed in Elytra, then accept it from an admin prompt: ' + $acceptCmd)
        not  = @('an admin accepted')
    }
    @{
        # An accept that recorded nothing (Elytra not installed, no footprint on the line) clears nothing.
        name = 'next step: an accept that recorded nothing does not end the accept advice'
        log  = { @((Line 20 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: gone' })),
                   (Line 10 accepted @{ service = ''; service_state = 'Stopped' }), (Line 5 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: gone' }))) }
        exit = 1
        want = @('Next: check what changed in Elytra, then accept it from an admin prompt: ' + $acceptCmd)
        not  = @('an admin accepted')
    }
    @{
        # The accept text says "after the last of these warnings": untrue when any
        # warning or error, of any kind, was logged after the accept.
        name = 'next step: a different warning after the accept gets the generic step'
        log  = { @((Line 30 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: first' })),
                   (Line 20 accepted ($idle + @{ footprint = 'accepted' })),
                   (Line 5 idle ($idle + @{ level = 'warn'; message = 'WARDOGS install folder not found; using known process names only' }))) }
        exit = 1
        want = @('2 warnings in the last hour.', 'Latest: WARDOGS install folder not found; using known process names only Next: see the details with: Get-Content -LiteralPath "', '" -Tail 5')
        not  = @('an admin accepted', '-AcceptElytraChanges', 'then accept it')
    }
    @{
        name = 'next step: an error after the accept gets the generic step'
        log  = { @((Line 30 idle ($idle + @{ footprint = 'unverified'; level = 'warn'; message = 'No seal' })),
                   (Line 20 accepted ($idle + @{ footprint = 'recorded' })),
                   (Line 5 idle ($idle + @{ level = 'error'; message = 'Could not stop Elytra' }))) }
        exit = 1
        want = @('1 error and 1 warning in the last hour.', 'Latest: Could not stop Elytra Next: see the details with: Get-Content -LiteralPath "')
        not  = @('an admin accepted', '-AcceptElytraChanges', 'then accept it')
    }
    @{
        # Accepting would clear the changed warning, but not the warning logged after it.
        name = 'next step: a changed warning followed by a different warning gets no accept advice'
        log  = { @((Line 20 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: first' })),
                   (Line 5 idle ($idle + @{ level = 'warn'; message = 'WARDOGS install folder not found; using known process names only' }))) }
        exit = 1
        want = @('Latest: WARDOGS install folder not found; using known process names only Next: see the details with: Get-Content -LiteralPath "')
        not  = @('-AcceptElytraChanges', 'then accept it')
    }
    @{
        name = 'next step: a changed warning as the latest one after a different warning gives the accept command'
        log  = { @((Line 20 idle ($idle + @{ level = 'warn'; message = 'WARDOGS install folder not found; using known process names only' })),
                   (Line 5 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: second' }))) }
        exit = 1
        want = @('Latest: Elytra changed: second Next: check what changed in Elytra, then accept it from an admin prompt: ' + $acceptCmd)
    }
    @{
        name = 'next step: an accept newer than a changed and a different warning says it was accepted'
        log  = { @((Line 30 idle ($idle + @{ footprint = 'changed'; level = 'warn'; message = 'Elytra changed: first' })),
                   (Line 20 idle ($idle + @{ level = 'warn'; message = 'WARDOGS install folder not found; using known process names only' })),
                   (Line 10 accepted ($idle + @{ footprint = 'accepted' }))) }
        exit = 1
        want = @('Next: an admin accepted Elytra''s setup at ', ', after the last of these warnings;')
        not  = @('-AcceptElytraChanges', 'then accept it')
    }
    @{
        name = 'next step: a silent guard says how to check the task'
        log  = { @((Line 180 idle $idle)) }
        exit = 1
        want = { @("Next: check with Get-ScheduledTask -TaskName $taskName from an admin prompt; Enable-ScheduledTask -TaskName $taskName if it shows Disabled, install.ps1 again if it does not exist.") }
    }
    @{
        name = 'next step: a missing log says how to install'
        log  = $null
        exit = 1
        want = @('Is ElytraGuard installed? Next: install it from an admin prompt: powershell -ExecutionPolicy Bypass -File .\install.ps1')
    }
    @{
        name = 'next step: an empty log that never ran says how to start the task'
        log  = { @() }
        exit = 1
        want = { @("The log is empty; the guard has not run yet. Next: from an admin prompt run Start-ScheduledTask -TaskName $taskName") }
    }
    @{
        name = 'next step: a log that cannot be read says to release it'
        log  = { @((Line 1 idle $idle)) }
        hold = 'log'
        exit = 1
        want = @('could not be read:', 'Next: close the program that holds it open, or run this from an admin prompt.')
    }
    @{
        name = 'next step: a log with nothing readable says how to look and what to rename'
        log  = { @('not json at all', '{"truncated": ') }
        exit = 1
        want = @('Next: open it with notepad "', 'if it is not the guard''s log, rename it from an admin prompt and the guard starts a new one.')
    }
)

$hosts = @('powershell.exe', 'pwsh.exe') | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue }
$failed = 0
foreach ($exe in $hosts) {
    foreach ($case in $cases) {
        $log = Join-Path $work 'elytraguard.log'
        Remove-Item $log -ErrorAction SilentlyContinue
        # The log is built here, right before status.ps1 starts, so its ages
        # hold however long the earlier cases took.
        # (Assigned with plain statements: an if-expression would turn the
        # empty log @() into $null, and the 'empty log' case needs the file.)
        $lines = $case.log
        if ($lines -is [scriptblock]) { $lines = @(& $lines) }
        if ($null -ne $lines) { Write-TestLog $log $lines }
        # The rotated log, when a case has one ('log1'); none left from an earlier case.
        Remove-Item -LiteralPath "$log.1" -ErrorAction SilentlyContinue
        if ($case.log1) { Write-TestLog "$log.1" @(& $case.log1) }
        $svc = if ($case.service) { $case.service } else { $noService }

        # A case with 'task' gets a real scheduled task in that state, under a
        # name of its own, registered after the log so the log's ages hold.
        $taskName = $noTask
        $registered = $false
        if ($case.task -and -not $isAdmin) {
            # The CI runner is admin, so there a missing right is a fault, not a reason to skip.
            if ($env:CI) {
                $failed++
                Write-Host "FAIL [$exe] $($case.name): registering a scheduled task needs admin rights, and this CI run has none" -ForegroundColor Red
            }
            else {
                Write-Host "SKIP [$exe] $($case.name): registering a scheduled task needs an admin prompt" -ForegroundColor Yellow
            }
            continue
        }

        $holder = $null
        try {
            # A file opened without sharing: status.ps1 cannot read it.
            if ($case.hold) {
                $held = if ($case.hold -eq 'log1') { "$log.1" } else { $log }
                $holder = [IO.File]::Open($held, 'Open', 'Read', 'None')
            }
            if ($case.task) {
                $taskName = "ElytraGuardTest-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
                # Set before registering, so a task made before a later step fails is still removed.
                $registered = $true
                $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit 0'
                Register-ScheduledTask -TaskName $taskName -Action $action -Description 'ElytraGuard status test; safe to delete' | Out-Null
                if ($case.task -eq 'Disabled') { Disable-ScheduledTask -TaskName $taskName | Out-Null }
            }
            # (After the registration, so a name made above can be in 'want'.)
            $want = $case.want
            if ($want -is [scriptblock]) { $want = @(& $want) }

            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $status -LogPath $log -ServiceName $svc -TaskName $taskName 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally {
            if ($holder) { $holder.Dispose() }
            if ($registered) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
        }

        $why = @()
        if ($code -ne $case.exit) { $why += "exit $code, expected $($case.exit)" }
        foreach ($w in $want) { if (-not $out.Contains($w)) { $why += "missing '$w'" } }
        foreach ($n in @($case.not)) { if ($n -and $out.Contains($n)) { $why += "unexpected '$n'" } }

        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            Write-Host ($out -replace '(?m)^', '     | ')
        }
        else {
            Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green
        }
    }
}

# What status.ps1 says about the task's last run. A real task cannot be made to
# end with a given result, so these run status.ps1 in tests\script-harness.ps1,
# where Get-ScheduledTask and Get-ScheduledTaskInfo are faked ('taskResult' is
# the last result, 'lastRun' when it ran; without 'lastRun' it never ran).
# No admin rights needed. The verdict and exit code do not depend on the result.
$never = '1999-11-30T00:00:00'
# status.ps1's Format-When: the time today, the date and time on other days.
function When([datetime]$t) { if ($t.Date -eq (Get-Date).Date) { $t.ToString('HH:mm') } else { $t.ToString('MM-dd HH:mm') } }
$twoDaysAgo = (Get-Date).Date.AddDays(-2).AddHours(3).AddMinutes(7)
$taskCases = @(
    @{
        name = 'the last run time of the task is shown'
        result = 0; lastRun = $twoDaysAgo.ToString('s')
        want = @('ElytraGuard: OK', 'Scheduled task: Ready', "last run $($twoDaysAgo.ToString('MM-dd HH:mm'))")
        not  = @('exited with code', 'has not run yet', 'NOT OK')
    }
    @{
        name = 'a task that is running now is not flagged'
        result = 267009; lastRun = $twoDaysAgo.ToString('s')
        want = @('ElytraGuard: OK', "started $($twoDaysAgo.ToString('MM-dd HH:mm'))", 'running now')
        not  = @('exited with code', 'NOT OK')
    }
    @{
        name = 'a task that has not run yet says so and shows no date'
        result = 267011; lastRun = $never
        want = @('ElytraGuard: OK', 'Scheduled task: Ready, has not run yet')
        not  = @('exited with code', '1999', 'last run', 'NOT OK')
    }
    @{
        name = 'a skipped run is explained (signed code)'
        result = -2147216609; lastRun = $twoDaysAgo.ToString('s')
        want = @('ElytraGuard: OK', 'a run was skipped because the previous run was still going')
        not  = @('exited with code')
    }
    @{
        name = 'a skipped run is explained (unsigned code)'
        result = 2147750687; lastRun = $twoDaysAgo.ToString('s')
        want = @('ElytraGuard: OK', 'a run was skipped because the previous run was still going')
        not  = @('exited with code')
    }
    @{
        name = 'a run stopped by the time limit is explained'
        result = 267014; lastRun = $twoDaysAgo.ToString('s')
        want = @('ElytraGuard: OK', 'stopped by the time limit or by a user')
        not  = @('exited with code')
    }
    @{
        # The task ran but the log is not there: "Is ElytraGuard installed?" would be false.
        name = 'a task that ran with no log is not called uninstalled'
        result = 0; lastRun = $twoDaysAgo.ToString('s'); noLog = $true
        want = @('ElytraGuard: NOT OK', 'The task has run, but there is no log at')
        not  = @('Is ElytraGuard installed?', 'has not run yet')
    }
    @{
        name = 'a task that ran with an empty log is not called "not run"'
        result = 0; lastRun = $twoDaysAgo.ToString('s'); emptyLog = $true
        want = @('ElytraGuard: NOT OK', 'The log is empty, although the task has run')
        not  = @('the guard has not run yet')
    }
    @{
        name = 'a task that runs now with an empty log says it is running'
        result = 267009; lastRun = $twoDaysAgo.ToString('s'); emptyLog = $true
        want = @('The log is empty; the task is running now')
        not  = @('the guard has not run yet')
    }
    @{
        # First run after a fresh install, still running: no log yet is expected, not a wrong log path.
        name = 'a task that runs now with no log yet says it is running'
        result = 267009; lastRun = $twoDaysAgo.ToString('s'); noLog = $true
        want = @('ElytraGuard: NOT OK', 'running now and has not written one')
        not  = @('has run', 'log path different', 'Is ElytraGuard installed?')
    }
    @{
        name = 'a task that never ran with no log is still reported as not installed'
        result = 267011; lastRun = $never; noLog = $true
        want = @('ElytraGuard: NOT OK', 'No log at', 'Is ElytraGuard installed?')
    }
    @{
        name = 'an unknown result code is still shown as a code'
        result = 1; lastRun = $twoDaysAgo.ToString('s')
        want = @('ElytraGuard: OK', "last run $($twoDaysAgo.ToString('MM-dd HH:mm')), exited with code 1")
    }
    @{
        # LastRunTime 1999 means the task never ran, yet it has a result code: say that
        # without a date, and not "has not run yet", which would hide the failure.
        name = 'a task that never ran but has an error code shows the code'
        result = 1; lastRun = $never
        want = @('ElytraGuard: OK', 'Scheduled task: Ready, last run exited with code 1')
        not  = @('has not run yet', '1999', 'NOT OK')
    }
    @{
        # A code fault (NamedParameterNotFound, InvalidArgument) has an id that ends in
        # NotFound, but it says nothing about the task: it is not "was not found".
        name = 'a task lookup that fails with NamedParameterNotFound is not "was not found"'
        result = 0; lastRun = $twoDaysAgo.ToString('s'); taskError = 'badparam'
        want = @('Scheduled task details could not be read', "A parameter cannot be found that matches parameter name 'Bogus'.")
        not  = @('was not found', 'need an admin prompt')
    }
    # A log whose last line is older than the silent limit (15 min at the default
    # interval) used to be blamed on a disabled or missing task, whatever the task
    # said. logAge is the age of that line, lastRunAgo when the task last started.
    @{
        # IgnoreNew skips every new start while a hung run holds the task.
        name = 'a task running for long with a silent log may be hung'
        result = 267009; lastRunAgo = 100; logAge = 120
        want = { param($t) @('ElytraGuard: NOT OK', 'The guard has not logged for 120 minutes', "The task has been running since $(When $t) without logging and may be hung") }
        not  = @('disabled or missing', 'Event Viewer')
    }
    @{
        # The run logged after it started (40 min ago, the run began 100 min ago) and then went quiet.
        name = 'a task running for long that logged since it started says when it last logged'
        result = 267009; lastRunAgo = 100; logAge = 40
        want = { param($t) @('ElytraGuard: NOT OK', 'The guard has not logged for 40 minutes', "The task has been running since $(When $t), last logged ", ', and may be hung.') }
        not  = @('without logging', 'disabled or missing', 'Event Viewer')
    }
    @{
        # A run that failed before it wrote a line (a log that cannot be written exits 1).
        name = 'a task that ran after the last log line but wrote none points to the event log'
        result = 1; lastRunAgo = 10; logAge = 40
        want = { param($t) @('ElytraGuard: NOT OK', 'The guard has not logged for 40 minutes', "The task ran at $(When $t) but wrote no log line", 'Event Viewer > Application, source ElytraGuard') }
        not  = @('disabled or missing', 'may be hung')
    }
    @{
        # The log is newer than the last run: the task has not run since. The task line says
        # Ready, so "disabled or missing" would contradict it.
        name = 'a Ready task whose last run is older than the last log line has not started since then'
        result = 0; lastRunAgo = 60; logAge = 40
        want = { param($t) @('ElytraGuard: NOT OK', "The guard has not run for 40 minutes. The task is Ready but has not started since $(When $t).", 'Scheduled task: Ready') }
        not  = @('disabled or missing', 'Event Viewer', 'may be hung')
    }
    @{
        # A disabled task keeps asking: it is one of the reasons the guard is silent.
        name = 'a disabled task whose last run is older than the last log line is still disabled or missing'
        result = 0; lastRunAgo = 60; logAge = 40; taskState = 'disabled'
        want = @('ElytraGuard: NOT OK', 'The ElytraGuard task is disabled.', 'The guard has not run for 40 minutes. Is the ElytraGuard task disabled or missing?')
        not  = @('has not started since', 'Event Viewer', 'may be hung')
    }
    @{
        # Started a moment ago: it is running, so it is not disabled or missing. The log
        # stays silent until it writes, so the verdict stays NOT OK.
        name = 'a task that started just now with a silent log is running, not missing'
        result = 267009; lastRunAgo = 3; logAge = 40
        want = { param($t) @('ElytraGuard: NOT OK', 'The guard has not logged for 40 minutes', "The task started $(When $t) and is running now.") }
        not  = @('disabled or missing', 'has not run for', 'may be hung', 'Event Viewer')
    }
    @{
        name = 'a task that never ran with a silent log keeps the old text'
        result = 267011; lastRun = $never; logAge = 40
        want = @('The guard has not run for 40 minutes. Is the ElytraGuard task disabled or missing?')
        not  = @('may be hung', 'Event Viewer')
    }
    # M5: the next step each task-related problem line carries (the task is
    # named ElytraGuard here: the harness runs status.ps1 with its default).
    @{
        name = 'next step: a disabled task says how to enable it'
        result = 0; lastRun = $twoDaysAgo.ToString('s'); taskState = 'disabled'
        want = @('The ElytraGuard task is disabled. Next: enable it from an admin prompt with: Enable-ScheduledTask -TaskName ElytraGuard')
    }
    @{
        name = 'next step: a task that ran with no log says to run a dry run from an admin prompt'
        result = 0; lastRun = $twoDaysAgo.ToString('s'); noLog = $true
        want = @('See Event Viewer > Application, source ElytraGuard. ' + $dryRunNext)
        not  = @('to see the error')
    }
    @{
        name = 'next step: a task that ran with an empty log says to run a dry run from an admin prompt'
        result = 0; lastRun = $twoDaysAgo.ToString('s'); emptyLog = $true
        want = @('Did the guard fail before it wrote a line? ' + $dryRunNext)
        not  = @('to see the error')
    }
    @{
        name = 'next step: a hung task says how to stop the run'
        result = 267009; lastRunAgo = 100; logAge = 120
        want = @('Next: stop the stuck run from an admin prompt with: Stop-ScheduledTask -TaskName ElytraGuard; the next check starts a new one.')
    }
    @{
        name = 'next step: a run that wrote no log line says to run a dry run from an admin prompt'
        result = 1; lastRunAgo = 10; logAge = 40
        want = @('source ElytraGuard. ' + $dryRunNext)
        not  = @('to see the error')
    }
    @{
        name = 'next step: a Ready task that has not started says how to start it'
        result = 0; lastRunAgo = 60; logAge = 40
        want = @('Next: start it from an admin prompt with: Start-ScheduledTask -TaskName ElytraGuard')
    }
    @{
        name = 'next step: a task that is running now says when to look again'
        result = 267009; lastRunAgo = 3; logAge = 40
        want = @('is running now. Next: run status.ps1 again in a few minutes.')
    }
)
foreach ($exe in $hosts) {
    foreach ($case in $taskCases) {
        $dir = Join-Path $work "task-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Force "$dir\pf", "$dir\pd" | Out-Null
        $log = Join-Path $dir 'elytraguard.log'
        # logAge (minutes, default 0.5) is the age of the log's only line; lastRunAgo
        # sets the task's last run that many minutes back (a case may match it as $t).
        $logAge = if ($null -ne $case.logAge) { $case.logAge } else { 0.5 }
        if ($case.emptyLog) { Set-Content -LiteralPath $log -Value '' }
        elseif (-not $case.noLog) { Write-TestLog $log @(Line $logAge idle $idle) }
        $runAt = if ($null -ne $case.lastRunAgo) { (Get-Date).AddMinutes(-$case.lastRunAgo) }
        $lastRun = if ($runAt) { $runAt.ToString('s') } else { $case.lastRun }
        $want = $case.want
        if ($want -is [scriptblock]) { $want = @(& $want $runAt) }
        $scenario = @{
            script = $status; params = @{ LogPath = $log; ServiceName = $noService }; programFiles = "$dir\pf"; programData = "$dir\pd"
            task = $(if ($case.taskState) { $case.taskState } else { 'ready' }); taskResult = $case.result; lastRun = $lastRun; keyPath = 'HKCU:\Software\ElytraGuardTests\unused'
            result = "$dir\result.json"; owner = 'S-1-5-32-544'; logLine = ''
        }
        if ($case.taskError) { $scenario.taskError = $case.taskError }
        $scenario | ConvertTo-Json -Depth 4 | Set-Content "$dir\scenario.json"
        & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'script-harness.ps1') "$dir\scenario.json" | Out-Null
        $why = @()
        $out = ''
        if (-not (Test-Path "$dir\result.json")) { $why += 'the harness wrote no result' }
        else {
            $r = Get-Content "$dir\result.json" -Raw | ConvertFrom-Json
            $out = @($r.lines) -join [Environment]::NewLine
            if ($r.error) { $why += "error: $($r.error)" }
        }
        foreach ($w in $want) { if (-not $out.Contains($w)) { $why += "missing '$w'" } }
        foreach ($n in @($case.not)) { if ($n -and $out.Contains($n)) { $why += "unexpected '$n'" } }
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            Write-Host ($out -replace '(?m)^', '     | ')
        }
        else { Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green }
    }
}

Remove-Item $work -Recurse -Force
if ($failed) { Write-Host "$failed failed"; exit 1 }
# The last case may leave $LASTEXITCODE at 1 (status.ps1 exits 1 for it), and the
# CI shell ends with `exit $LASTEXITCODE`, which would fail a run that passed.
$global:LASTEXITCODE = 0
Write-Host 'all passed'
