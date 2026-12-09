<#
.SYNOPSIS
    Runs elytraguard.ps1 in dry-run mode against real services and checks
    what it logs, under both Windows PowerShell 5.1 and PowerShell 7 when
    present. No admin rights needed, except for the uninstall.ps1 checks, which
    are skipped without them. Every guard run uses -DryRun, so no service is
    ever stopped; nothing outside a temp folder is written. The stop path and
    the error path are run too, with Stop-Service and Get-Service replaced by
    functions that only note the call.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$guard = Join-Path $PSScriptRoot '..\elytraguard.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-guard-tests-$PID"
if (Get-Process -Name 'WardogsLauncher-Shipping', 'WardogsClient-Win64-Shipping' -ErrorAction SilentlyContinue) {
    throw 'Close WARDOGS first: the guard would wait for it to close.'
}
New-Item -ItemType Directory -Force $work | Out-Null

# A stand-in for the game: ping.exe under a known WARDOGS process name. It
# runs for about one second per ping.
$fakeGame = Join-Path $work 'WardogsLauncher-Shipping.exe'
Copy-Item (Join-Path $env:SystemRoot 'System32\PING.EXE') $fakeGame
$marker = Join-Path $work 'second-game-exited.txt'
$baseline = Join-Path $work 'elytra-baseline.json'
# The baseline's seal goes to HKCU here, since HKLM needs admin rights.
$stateKey = "HKCU:\Software\ElytraGuardTests\$PID"
# A stand-in for the game's install folder, so the guard finds one whether or
# not WARDOGS is installed here. Empty, so no process counts as running from it.
$gameDir = Join-Path $work 'WARDOGS'
New-Item -ItemType Directory -Force $gameDir | Out-Null
function Set-TestSeal { Set-ItemProperty $stateKey -Name BaselineSha256 -Value (Get-FileHash $baseline -Algorithm SHA256).Hash }

# EventLog always runs and has been up for longer than a minute.
$running = 'EventLog'
$stopped = (Get-Service | Where-Object { $_.Status -eq 'Stopped' } | Select-Object -First 1).Name
$closed = @('-ServiceName', $running, '-GraceMinutes', 1)
$quick = $closed + @('-SettleSeconds', 1)

$cases = @(
    @{ name = 'service stopped';  args = @('-ServiceName', $stopped); want = 'idle' }
    @{ name = 'started recently'; args = @('-ServiceName', $running, '-GraceMinutes', 100000); want = 'grace' }
    @{ name = 'game closed';      args = $closed; want = 'would_stop'; afterGame = $false }
    @{
        name = 'waits for the game to close'
        args = $quick; game = 5
        first = 'game_running'; want = 'would_stop'; afterGame = $true
    }
    @{
        # A short session: the game has come and gone, so no grace is needed.
        name = 'no grace after the game closed'
        args = @('-ServiceName', $running, '-GraceMinutes', 100000, '-SettleSeconds', 1); game = 4
        first = 'game_running'; want = 'would_stop'
    }
    @{
        name = 'logs while the game stays open'
        args = $quick + @('-HeartbeatMinutes', 0.05); game = 12
        first = 'game_running'; want = 'would_stop'; beats = 3
    }
    @{
        # The launcher closes and the client starts a few seconds later.
        name = 'follows the game into a new process'
        args = $closed + @('-SettleSeconds', 5); game = 6; next = @{ after = 7; pings = 5 }
        first = 'game_running'; want = 'would_stop'
    }
    @{
        # Accepting must not wait for an open game; it records and exits.
        name = 'accepting changes records and exits'
        args = $closed + @('-AcceptElytraChanges'); game = 60; maxSeconds = 20
        want = 'accepted'; footprint = 'recorded'
    }
    @{
        # Over 1 MB, the log moves to '.1' and the new log starts afresh.
        name = 'a log over 1 MB is rotated'
        args = @('-ServiceName', $stopped); prefill = 1MB + 1
        want = 'idle'; rotated = $true
    }
    @{
        # How the log is held: Read access with FileShare.ReadWrite, without
        # Delete. Move-Item needs Delete on a file somebody else has open, so
        # it hits a sharing violation, while the guard's own append (Write
        # access, share ReadWrite|Delete, elytraguard.ps1:97) fits beside the
        # hold. FileShare.None would break the append too, and ReadWrite|Delete
        # would let the Move through.
        name = 'a log held open is not rotated, and the guard goes on'
        args = @('-ServiceName', $stopped); prefill = 1MB + 1; hold = $true
        # The log line says so (log_rotate), or a log that is held for good grows unseen.
        want = 'idle'; rotated = $false; rotateField = 'failed: '
    }
    @{
        # A baseline that can't be saved (here: a folder in its place, as
        # good as a missing admin right) must not be reported as recorded.
        name = 'accepting fails loudly'
        args = $closed + @('-AcceptElytraChanges'); baselineIsDir = $true
        want = 'error'; exit = 1; notInOutput = 'Recorded'; inOutput = 'not recorded'
    }
    @{ name = 'Elytra unchanged';  args = $closed; seed = @{}; want = 'would_stop'; footprint = 'same'; level = 'info' }
    @{
        # A change is a warning, but the guard still does its job.
        name = 'Elytra changed'
        args = $closed; seed = @{ start_mode = 'Disabled' }
        want = 'would_stop'; footprint = 'changed'; level = 'warn'; message = "start type 'Disabled' -> "
    }
    @{
        # Deleting the baseline must not lead to a quiet new one.
        name = 'a deleted baseline is a warning'
        args = $closed; seed = @{}; delete = $true
        want = 'would_stop'; footprint = 'unverified'; level = 'warn'; message = 'has been deleted'; noBaselineAfter = $true
    }
    @{
        # A baseline file with no seal at all (the seal was removed, or the file was put there).
        name = 'a baseline without a seal is a warning'
        args = $closed; seed = @{}; unseal = $true
        want = 'would_stop'; footprint = 'unverified'; level = 'warn'; message = 'has no seal from ElytraGuard'
    }
    @{
        name = 'a baseline edited outside the guard is a warning'
        args = $closed; seed = @{ start_mode = 'Disabled' }; reseal = $false
        want = 'would_stop'; footprint = 'unverified'; level = 'warn'; message = 'was changed outside ElytraGuard'
    }
    @{
        name = 'a broken baseline does not stop the guard'
        args = $closed; corrupt = $true
        want = 'would_stop'; footprint = 'error'; level = 'warn'; message = 'Checking Elytra for changes failed'
    }
)
# With no service of that name the guard looks for one in an Elytra folder,
# so this case only holds on a machine without Elytra.
if (-not (Get-CimInstance Win32_Service | Where-Object { $_.PathName -match '\\Elytra\\' })) {
    $cases += @{ name = 'no service'; args = @('-ServiceName', 'ElytraGuardTestNoSuchService'); want = 'no_service' }
}

$hosts = @('powershell.exe', 'pwsh.exe') | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue }
$failed = 0
foreach ($exe in $hosts) {
    foreach ($case in $cases) {
        $log = Join-Path $work 'elytraguard.log'
        Remove-Item $log, "$log.1", $marker, $baseline -Recurse -ErrorAction SilentlyContinue
        Remove-Item $stateKey -Recurse -ErrorAction SilentlyContinue
        New-Item $stateKey -Force | Out-Null
        if ($case.seed) {
            # Record a baseline, then edit it to stand for Elytra's earlier setup.
            & $exe -NoProfile -ExecutionPolicy Bypass -File $guard -DryRun -LogPath $log -BaselinePath $baseline -StateKey $stateKey -GameDir $gameDir @($case.args) -AcceptElytraChanges | Out-Null
            $b = Get-Content $baseline -Raw | ConvertFrom-Json
            foreach ($k in $case.seed.Keys) { $b.service.$k = $case.seed[$k] }
            $b | ConvertTo-Json -Depth 5 | Set-Content $baseline -Encoding UTF8
            # As if the guard had saved it, unless the case is about an outside edit.
            if ($case.reseal -ne $false) { Set-TestSeal }
            if ($case.delete) { Remove-Item $baseline }
            if ($case.unseal) { Remove-ItemProperty $stateKey -Name BaselineSha256 -ErrorAction Stop }
            Remove-Item $log
        }
        if ($case.baselineIsDir) { New-Item -ItemType Directory $baseline | Out-Null }
        if ($case.corrupt) { Set-Content $baseline '{ not json'; Set-TestSeal }
        # Filler JSON lines to just over $case.prefill bytes: a big log for the guard.
        $prefilled = 0
        if ($case.prefill) {
            $filler = '{"filler":"' + ('x' * 1000) + '"}' + "`r`n"
            [IO.File]::WriteAllText($log, $filler * [int][math]::Ceiling($case.prefill / $filler.Length))
            $prefilled = (Get-Item $log).Length
        }
        $holder = $null
        if ($case.hold) { $holder = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite') }
        $started = @()
        if ($case.game) {
            $started += Start-Process $fakeGame -ArgumentList '-n', $case.game, '127.0.0.1' -WindowStyle Hidden -PassThru
        }
        if ($case.next) {
            $cmd = "Start-Sleep -Seconds $($case.next.after); & '$fakeGame' -n $($case.next.pings) 127.0.0.1 | Out-Null; " +
                "(Get-Date).ToUniversalTime().ToString('o') | Set-Content '$marker'"
            $started += Start-Process powershell.exe -ArgumentList '-NoProfile', '-Command', $cmd -WindowStyle Hidden -PassThru
        }
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $guard -DryRun -LogPath $log -BaselinePath $baseline -StateKey $stateKey -GameDir $gameDir @($case.args) 2>&1 | Out-String
            $code = $LASTEXITCODE
            $took = $clock.Elapsed.TotalSeconds
        }
        finally {
            if ($holder) { $holder.Dispose() }
            foreach ($p in $started) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
            # The second stand-in, started by the wrapper; never the real game.
            Get-Process -Name 'WardogsLauncher-Shipping' -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -eq $fakeGame } | Stop-Process -Force
        }

        $lines = @()
        if (Test-Path $log) { $lines = @(Get-Content $log | ConvertFrom-Json) }

        $why = @()
        $wantExit = if ($case.ContainsKey('exit')) { $case.exit } else { 0 }
        if ($code -ne $wantExit) { $why += "exit $code, expected $wantExit" }
        if ($case.prefill) {
            $old = "$log.1"
            if ($case.rotated) {
                if (-not (Test-Path $old)) { $why += 'no .1 file' }
                elseif ((Get-Item $old).Length -ne $prefilled) { $why += ".1 is $((Get-Item $old).Length) bytes, expected $prefilled" }
                if ($lines.Count -ne 1) { $why += "$($lines.Count) lines in the new log, expected 1" }
            }
            else {
                if (Test-Path $old) { $why += 'rotated although the log was held open' }
                if ((Get-Item $log).Length -le $prefilled) { $why += 'the line was not appended to the held log' }
            }
        }
        if ($case.notInOutput -and $out.Contains($case.notInOutput)) { $why += "output says '$($case.notInOutput)'" }
        if ($case.inOutput -and -not $out.Contains($case.inOutput)) { $why += "output lacks '$($case.inOutput)'" }
        if (-not $lines) { $why += 'no log line' }
        else {
            $last = $lines[-1]
            if ($last.result -ne $case.want) { $why += "last result '$($last.result)', expected '$($case.want)'" }
            if ($last.result -in 'grace', 'would_stop' -and $null -eq $last.uptime_min) { $why += 'no uptime_min' }
            # A manual accept run (also a failing one) must not log the task's interval.
            if (@($case.args) -contains '-AcceptElytraChanges' -and $last.PSObject.Properties['interval_min']) { $why += 'a manual accept run logged interval_min' }
            if (@($case.args) -notcontains '-AcceptElytraChanges' -and -not $last.PSObject.Properties['interval_min']) { $why += 'no interval_min' }
            # A rotation that failed is noted in the line (level unchanged); any other line has no such field.
            $rotate = if ($last.PSObject.Properties['log_rotate']) { "$($last.log_rotate)" } else { $null }
            if ($case.rotateField -and -not ($rotate -and $rotate.StartsWith($case.rotateField))) { $why += "log_rotate '$rotate', expected it to start '$($case.rotateField)'" }
            if (-not $case.rotateField -and $null -ne $rotate) { $why += "unexpected log_rotate '$rotate'" }
            if ($case.rotateField -and $last.level -ne 'info') { $why += "level '$($last.level)', a failed rotation must not change it" }
            if ($case.first -and $lines[0].result -ne $case.first) { $why += "first result '$($lines[0].result)', expected '$($case.first)'" }
            if ($case.first -and $last.game_running -ne $false) { $why += 'last line does not say the game is closed' }
            foreach ($field in 'footprint', 'level') {
                if ($case.$field -and $last.$field -ne $case.$field) { $why += "$field '$($last.$field)', expected '$($case.$field)'" }
            }
            if ($case.message -and -not "$($last.message)".Contains($case.message)) { $why += "message '$($last.message)'" }
            # Seconds from the game closing to the decision: at least the settle time.
            $after = if ($last.PSObject.Properties['after_game_s']) { $last.after_game_s }
            if ($case.afterGame -eq $true -and -not ($after -ge 1 -and $after -lt 30)) { $why += "after_game_s '$after'" }
            if ($case.afterGame -eq $false -and $null -ne $after) { $why += "after_game_s '$after' without a game" }
            if ($case.noBaselineAfter -and (Test-Path $baseline)) { $why += 'a new baseline was recorded' }
            if ($case.maxSeconds -and $took -gt $case.maxSeconds) { $why += "took $([int]$took) s" }
            $beats = @($lines | Where-Object { $_.result -eq 'game_running' }).Count
            if ($case.beats -and $beats -lt $case.beats) { $why += "$beats game_running lines, expected at least $($case.beats)" }
            if ($case.next) {
                if (-not (Test-Path $marker)) { $why += 'second game process did not finish' }
                # PowerShell 7 parses the time as UTC, a cast from a string gives local time.
                elseif (([datetime]$last.time).ToUniversalTime() -le ([datetime](Get-Content $marker)).ToUniversalTime()) {
                    $why += 'acted before the second game process exited'
                }
            }
        }

        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if (Test-Path $log) { Get-Content $log | ForEach-Object { Write-Host "     | $_" } }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else {
            Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green
        }
    }
}

# A stale exit code from an earlier native command must not leak out of a good
# run: under & it becomes the script's code, which the UAC wrapper reads. With
# no such service the guard runs no native command that would reset it.
foreach ($exe in $hosts) {
    Remove-Item $baseline -ErrorAction SilentlyContinue
    New-Item $stateKey -Force | Out-Null
    $cmd = "`$global:LASTEXITCODE = 7; & '$guard' -ServiceName ElytraGuardTestNoSuchService -AcceptElytraChanges -LogPath '$(Join-Path $work 'stale.log')' -BaselinePath '$baseline' -StateKey '$stateKey' -GameDir '$gameDir' | Out-Null; 'code=' + `$LASTEXITCODE"
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1 | Out-String
    if ($out -match '(?m)^code=0\s*$') { Write-Host "pass [$exe] a good accept run ends with code 0 despite a stale one" -ForegroundColor Green }
    else {
        $failed++
        Write-Host "FAIL [$exe] a good accept run ends with code 0 despite a stale one" -ForegroundColor Red
        Write-Host ($out -replace '(?m)^', '     | ')
    }
}

# uninstall.ps1 must stop the task before it removes it (a guard that waits for
# the game would otherwise outlive the removal), and must not say 'removed'
# when a file stays. It asks for admin rights, with a prompt, unless it has
# them, so this only runs as admin. The task cmdlets are swapped for functions
# that only note the call and Program Files points into the temp folder, so no
# real task or file is touched.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$uninstall = Join-Path $PSScriptRoot '..\uninstall.ps1'
$wrapper = Join-Path $work 'uninstall-wrapper.ps1'
Set-Content $wrapper @'
param($Uninstall, $Root, $Calls, [switch]$NoTask, [switch]$RemoveLogs)
$ErrorActionPreference = 'Stop'
$env:ProgramFiles = Join-Path $Root 'ProgramFiles'
$env:ProgramData = Join-Path $Root 'ProgramData'
$state = @{ stopped = $false }
function Get-ScheduledTask { param($TaskName, $ErrorAction) if (-not $NoTask) { [pscustomobject]@{ State = $(if ($state.stopped) { 'Ready' } else { 'Running' }) } } }
function Stop-ScheduledTask { param($TaskName, $ErrorAction) $state.stopped = $true; Add-Content $Calls 'stop' }
function Unregister-ScheduledTask { param($TaskName, $Confirm, $ErrorAction) Add-Content $Calls 'unregister' }
# The registry key is never touched: HKLM paths are only noted, the rest is real.
function Test-Path { [CmdletBinding()] param($Path, $LiteralPath) $p = if ($LiteralPath) { $LiteralPath } else { $Path }; if ($p -like 'HKLM:*') { return $true }; Microsoft.PowerShell.Management\Test-Path @PSBoundParameters }
function Remove-Item { [CmdletBinding()] param($Path, $LiteralPath, [switch]$Recurse, [switch]$Force) $p = if ($LiteralPath) { $LiteralPath } else { $Path }; if ($p -like 'HKLM:*') { Add-Content $Calls 'key'; return }; Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters }
# The event log source's key (HKLM) reads as there, so Remove-EventLog would run: this only notes it, apart from the calls.
function Remove-EventLog { Add-Content "$Calls.events" 'Remove-EventLog' }
foreach ($n in 'Get-ScheduledTask', 'Stop-ScheduledTask', 'Unregister-ScheduledTask', 'Test-Path', 'Remove-Item', 'Remove-EventLog') {
    if ((Get-Command $n).CommandType -ne 'Function') { throw "$n is not the stand-in" }
}
& $Uninstall -RemoveLogs:$RemoveLogs
'@
# hold: a file kept open without sharing, so it cannot be deleted. Setup (Inno)
# does the same to its unins000.dat while it runs uninstall.ps1. ok: the run
# says 'removed' and exits 0. gone/stays: paths under the temp root afterwards.
$uninstallCases = @(
    @{ name = 'uninstall stops the task, then removes it and the files'; ok = $true
       calls = 'stop,unregister'; gone = 'ProgramFiles\ElytraGuard'; stays = 'ProgramData\ElytraGuard\guard.log' }
    @{ name = 'uninstall does not say removed when a file stays'; ok = $false; hold = 'status.ps1'
       calls = 'stop,unregister'; gone = 'ProgramFiles\ElytraGuard\elytraguard.ps1'; stays = 'ProgramFiles\ElytraGuard\status.ps1' }
    @{ name = 'uninstall -RemoveLogs still clears the logs when a file stays'; ok = $false; hold = 'status.ps1'; logs = $true
       calls = 'stop,unregister,key'; gone = 'ProgramData\ElytraGuard', 'ProgramFiles\ElytraGuard\elytraguard.ps1'; stays = 'ProgramFiles\ElytraGuard\status.ps1' }
    @{ name = 'uninstall ignores what setup leaves (unins000.*, uninstall.ps1)'; ok = $true; hold = 'unins000.dat'; logs = $true
       calls = 'stop,unregister,key'; gone = 'ProgramData\ElytraGuard', 'ProgramFiles\ElytraGuard\elytraguard.ps1'; stays = 'ProgramFiles\ElytraGuard\unins000.dat' }
    @{ name = 'uninstall without a task makes no task calls'; ok = $true; notask = $true
       calls = ''; gone = 'ProgramFiles\ElytraGuard'; stays = 'ProgramData\ElytraGuard\guard.log' }
)
foreach ($exe in $hosts) {
    foreach ($case in $uninstallCases) {
        if (-not $isAdmin) {
            Write-Host "skip [$exe] $($case.name): needs admin rights" -ForegroundColor Yellow
            continue
        }
        $root = Join-Path $work 'uninstall-root'
        $calls = Join-Path $work 'uninstall-calls.txt'
        $installed = Join-Path $root 'ProgramFiles\ElytraGuard'
        Remove-Item $root, $calls -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force $installed, (Join-Path $root 'ProgramData\ElytraGuard') | Out-Null
        Set-Content (Join-Path $root 'ProgramData\ElytraGuard\guard.log') 'a log'
        foreach ($f in 'elytraguard.ps1', 'status.ps1', 'unins000.dat', 'unins000.exe', 'uninstall.ps1') {
            Set-Content (Join-Path $installed $f) 'not really the file'
        }
        $holder = $null
        # No sharing, so the file cannot be deleted while the script runs.
        if ($case.hold) { $holder = [IO.File]::Open((Join-Path $installed $case.hold), 'Open', 'Read', 'None') }
        $extra = @()
        if ($case.logs) { $extra += '-RemoveLogs' }
        if ($case.notask) { $extra += '-NoTask' }
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $wrapper -Uninstall $uninstall -Root $root -Calls $calls @extra 2>&1 | Out-String
            $code = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
        }
        finally {
            $ErrorActionPreference = 'Stop'
            if ($holder) { $holder.Dispose() }
        }

        $why = @()
        # Error text can be wrapped by the host, so compare without whitespace.
        $flat = $out -replace '\s', ''
        $got = if (Test-Path $calls) { (Get-Content $calls) -join ',' } else { '' }
        if ($got -ne $case.calls) { $why += "calls '$got', expected '$($case.calls)'" }
        if ($case.ok) {
            if ($code -ne 0) { $why += "exit $code, expected 0" }
            if (-not $flat.Contains('ElytraGuardremoved.')) { $why += "output lacks 'removed'" }
        }
        else {
            if ($code -eq 0) { $why += 'exit 0 although a file stayed' }
            if ($flat.Contains('ElytraGuardremoved.')) { $why += "output says 'removed' although a file stayed" }
            if (-not $flat.Contains('notfullyremoved')) { $why += "output lacks 'not fully removed'" }
        }
        foreach ($p in $case.gone) { if (Test-Path (Join-Path $root $p)) { $why += "$p is still there" } }
        foreach ($p in $case.stays) { if (-not (Test-Path (Join-Path $root $p))) { $why += "$p is gone" } }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green }
    }
}

# Application event log (Write-GuardLog -> Write-GuardEvent). A wrapper dot-sources
# the guard, points the log into a temp folder and replaces the two functions
# that touch the event log (Test-GuardEventSource, Write-GuardEventEntry) with
# ones that only note what they were given, so no real event is ever written
# (that needs the source registered, and so admin rights). It runs
# Write-GuardLog once and prints what happened.
$eventWrapper = Join-Path $work 'event-wrapper.ps1'
Set-Content $eventWrapper @'
param($Guard, $Log, $Level, [switch]$SourceMissing, [switch]$EventThrows, [switch]$LongMessage, [switch]$Dry)
$ErrorActionPreference = 'Stop'
. $Guard
$LogPath = $Log
$DryRun = $Dry.IsPresent
New-Item -ItemType Directory -Force (Split-Path $Log) | Out-Null
$global:noted = @()
function Test-GuardEventSource { -not $SourceMissing }
function Write-GuardEventEntry {
    param([string]$Type, [int]$Id, [string]$Message)
    if ($EventThrows) { throw 'the event log is full' }
    $global:noted += "$Type|$Id|$Message"
}
if ((Get-Command Write-GuardEventEntry).CommandType -ne 'Function') { throw 'Write-GuardEventEntry is not the stand-in' }
$entry = @{ level = $Level; result = 'would_stop'; message = $(if ($LongMessage) { 'x' * 5000 } else { 'start type changed' }) }
$threw = ''
try { Write-GuardLog $entry 3>&1 | Out-Null } catch { $threw = $_.Exception.Message }
"threw=$threw"
"events=$($global:noted.Count)"
foreach ($e in $global:noted) { "event=$e" }
"logline=$(if (Test-Path -LiteralPath $Log -PathType Leaf) { @(Get-Content -LiteralPath $Log).Count } else { 0 })"
'end'
'@
$eventCases = @(
    @{ name = 'a warning is written to the event log'; level = 'warn'; events = @('Warning|1001|would_stop: start type changed'); logline = 1 }
    @{ name = 'an error is written to the event log'; level = 'error'; events = @('Error|1002|would_stop: start type changed'); logline = 1 }
    @{ name = 'an info line is not written to the event log'; level = 'info'; events = @(); logline = 1 }
    @{ name = 'no event without the source, and no throw'; level = 'warn'; missing = $true; events = @(); logline = 1 }
    @{ name = 'a dry run writes no event'; level = 'warn'; dry = $true; events = @(); logline = 1 }
    @{ name = 'an event that cannot be written does not stop Write-GuardLog or the file log'; level = 'error'; eventThrows = $true; events = @(); logline = 1 }
    @{ name = 'a long message is cut to 2000 characters'; level = 'warn'; long = $true; cut = 2000; events = @('Warning|1001|would_stop: '); logline = 1 }
    # A skipped file log says so in the event, whatever the level: with the log folder a link, the console warning is never seen under SYSTEM.
    @{ name = 'the event is also written when the log folder is a link, which skips the file log'; level = 'warn'; link = $true; events = @('Warning|1001|would_stop: start type changed'); has = 'log not written'; logline = 0 }
    @{ name = 'an error stays an error when the log folder is a link'; level = 'error'; link = $true; events = @('Error|1002|would_stop: start type changed'); has = 'log not written'; logline = 0 }
    @{ name = 'an info run is a warning event when the log folder is a link, which skips the file log'; level = 'info'; link = $true; events = @('Warning|1001|would_stop: start type changed'); has = 'log not written'; logline = 0 }
    @{ name = 'the event is also written when the file log fails, which still throws as before'; level = 'error'; logIsFolder = $true; throws = $true; events = @('Error|1002|would_stop: start type changed'); logline = 0 }
)
foreach ($exe in $hosts) {
    foreach ($case in $eventCases) {
        $dir = Join-Path $work "event-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $target = Join-Path $dir 'real'
        $log = Join-Path $dir 'logs\elytraguard.log'
        New-Item -ItemType Directory -Force $dir | Out-Null
        if ($case.link) {
            New-Item -ItemType Directory -Force $target | Out-Null
            New-Item -ItemType Junction -Path (Join-Path $dir 'logs') -Target $target | Out-Null
        }
        if ($case.logIsFolder) { New-Item -ItemType Directory -Force $log | Out-Null }
        $extra = @()
        if ($case.missing) { $extra += '-SourceMissing' }
        if ($case.dry) { $extra += '-Dry' }
        if ($case.eventThrows) { $extra += '-EventThrows' }
        if ($case.long) { $extra += '-LongMessage' }
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $eventWrapper -Guard $guard -Log $log -Level $case.level @extra 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = 'Stop'
            # Only the link goes, not what it points to.
            if ($case.link) { [IO.Directory]::Delete((Join-Path $dir 'logs')) }
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
        $got = @([regex]::Matches($out, '(?m)^event=(.*?)\r?$') | ForEach-Object { $_.Groups[1].Value })
        $why = @()
        if ($code -ne 0) { $why += "exit $code, expected 0" }
        if ($out -notmatch '(?m)^end\s*$') { $why += 'the wrapper did not finish' }
        $threw = if ($out -match '(?m)^threw=(.*?)\r?$') { $Matches[1] } else { '?' }
        if ($case.throws -and -not $threw) { $why += 'Write-GuardLog did not throw, as it did before' }
        if (-not $case.throws -and $threw) { $why += "Write-GuardLog threw: $threw" }
        $count = if ($out -match '(?m)^events=(\d+)') { [int]$Matches[1] } else { -1 }
        if ($count -ne $case.events.Count) { $why += "$count events, expected $($case.events.Count)" }
        elseif ($case.events.Count -eq 1) {
            if ($case.cut) {
                # The text after "Warning|1001|would_stop: " is cut so that the whole message is 2000 characters.
                $text = $got[0].Substring($got[0].IndexOf('|', $got[0].IndexOf('|') + 1) + 1)
                if (-not $got[0].StartsWith($case.events[0]) -or $text.Length -ne $case.cut) { $why += "event message is $($text.Length) characters, expected $($case.cut)" }
            }
            elseif ($case.has) {
                # The event text starts as the case says, then names what was skipped.
                if (-not $got[0].StartsWith($case.events[0])) { $why += "event '$($got[0])', expected it to start '$($case.events[0])'" }
                if (-not $got[0].Contains($case.has)) { $why += "event '$($got[0])' lacks '$($case.has)'" }
            }
            elseif ($got[0] -ne $case.events[0]) { $why += "event '$($got[0])', expected '$($case.events[0])'" }
        }
        if ($out -match '(?m)^logline=(\d+)' -and [int]$Matches[1] -ne $case.logline) { $why += "$($Matches[1]) log lines, expected $($case.logline)" }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] event log: $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] event log: $($case.name)" -ForegroundColor Green }
    }
}

# A run that decided and acted, but whose log line cannot be written, is an
# error (exit 1) whose trace must still say what the run did. A wrapper
# dot-sources the guard, answers Invoke-Guard with 'stopped' (no service is
# touched) and makes Write-GuardLogFile throw: always, or only the first time
# (-Once; the second call is the guard's own, so the line is written). The event
# log stand-ins note what they were given in a file, as the run ends by exit.
$failWrapper = Join-Path $work 'logfail-wrapper.ps1'
Set-Content $failWrapper @'
param($Guard, $Log, $Notes, [switch]$Once)
$ErrorActionPreference = 'Stop'
. $Guard
$LogPath = $Log
$global:writes = 0
$realLogFile = ${function:Write-GuardLogFile}
function Invoke-Guard { param($Entry) 'stopped' }
function Write-GuardLogFile {
    param($Entry)
    $global:writes++
    if (-not $Once -or $global:writes -eq 1) { throw 'disk full' }
    & $realLogFile $Entry
}
function Test-GuardEventSource { $true }
function Write-GuardEventEntry { param([string]$Type, [int]$Id, [string]$Message) Add-Content $Notes "$Type|$Id|$Message" }
foreach ($n in 'Invoke-Guard', 'Write-GuardLogFile', 'Test-GuardEventSource', 'Write-GuardEventEntry') {
    if ((Get-Command $n).CommandType -ne 'Function') { throw "$n is not the stand-in" }
}
Invoke-GuardMain
'end'
'@
$failCases = @(
    @{ name = 'a log line that cannot be written says the run ended as stopped'; once = $false; lines = 0 }
    @{ name = 'a log line that fails once is written the second time, with the same message'; once = $true; lines = 1 }
)
foreach ($exe in $hosts) {
    foreach ($case in $failCases) {
        $log = Join-Path $work 'logfail.log'
        $notes = Join-Path $work 'logfail-notes.txt'
        Remove-Item $log, $notes -Force -ErrorAction SilentlyContinue
        $extra = @()
        if ($case.once) { $extra += '-Once' }
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $failWrapper -Guard $guard -Log $log -Notes $notes @extra 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = 'Stop' }
        $why = @()
        if ($code -ne 1) { $why += "exit $code, expected 1" }
        # Exiting from Invoke-GuardMain ends the wrapper before it says 'end'.
        if ($out -match '(?m)^end\s*$') { $why += 'the run did not exit' }
        $events = @(if (Test-Path $notes) { Get-Content $notes })
        if ($events.Count -ne 1) { $why += "$($events.Count) events, expected 1" }
        elseif ($events[0] -notlike 'Error|1002|error: *disk full*' -or $events[0] -notlike "*ended as 'stopped'*") { $why += "event '$($events[0])' lacks the failure or the text: ended as 'stopped'" }
        $lines = @(if (Test-Path $log) { Get-Content $log | ConvertFrom-Json })
        if ($lines.Count -ne $case.lines) { $why += "$($lines.Count) log lines, expected $($case.lines)" }
        elseif ($lines.Count -eq 1 -and ($lines[0].result -ne 'error' -or "$($lines[0].message)" -notlike "*disk full*ended as 'stopped'*")) { $why += "log line '$($lines[0] | ConvertTo-Json -Compress)'" }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] log failure: $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] log failure: $($case.name)" -ForegroundColor Green }
    }
}

# A failed rotation is noted in the line it fails on, not in the lines after it:
# the entry is reused for the heartbeat lines of one run. A wrapper shadows
# Move-Item (it fails when the case says so, else it moves) and writes one
# entry several times. The wrapper reads the log back itself: an oversized log
# holds a filler of zero bytes before the first JSON line.
$rotWrapper = Join-Path $work 'rotate-wrapper.ps1'
Set-Content $rotWrapper @'
param($Guard, $Log)
$ErrorActionPreference = 'Stop'
. $Guard
$LogPath = $Log
New-Item -ItemType Directory -Force (Split-Path $Log) | Out-Null
$global:failMove = $true
function Move-Item {
    param([string]$LiteralPath, [string]$Destination, [switch]$Force)
    $global:moves++
    if ($global:failMove) { throw 'sharing violation' }
    Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination -Force:$Force
}
if ((Get-Command Move-Item).CommandType -ne 'Function') { throw 'Move-Item is not the stand-in' }
function Last-Note {
    $line = @(Get-Content $Log | Where-Object { $_ -like '*{*' })[-1]
    $json = $line.Substring($line.IndexOf('{')) | ConvertFrom-Json
    if ($json.PSObject.Properties['log_rotate']) { 'note' } else { 'none' }
}
function Fill { [IO.File]::WriteAllBytes($Log, (New-Object byte[] (1MB + 1))) }
$entry = @{ level = 'info'; result = 'idle' }
$global:moves = 0
Fill; Write-GuardLog $entry; "failed=$(Last-Note)"
# The move works now: the next line rotates and carries no note.
$global:failMove = $false
Fill; Write-GuardLog $entry; "worked=$(Last-Note)"
# A failed rotation, then the log shrinks on its own (a shipper, an admin): no rotation is tried, so no note.
$global:failMove = $true
Fill; Write-GuardLog $entry; "failedagain=$(Last-Note)"
[IO.File]::WriteAllBytes($Log, [byte[]]@())
$global:moves = 0
Write-GuardLog $entry; "shrunk=$(Last-Note)"; "movesaftershrink=$($global:moves)"
'end'
'@
$rotCases = @(
    @{ key = 'failed'; want = 'note'; name = 'a failed rotation is noted in its line' }
    @{ key = 'worked'; want = 'none'; name = 'a later rotation that works carries no note' }
    @{ key = 'failedagain'; want = 'note'; name = 'a second failed rotation is noted again' }
    @{ key = 'shrunk'; want = 'none'; name = 'a log that shrank on its own carries no note from before' }
    @{ key = 'movesaftershrink'; want = '0'; name = 'no rotation is tried on a small log' }
)
foreach ($exe in $hosts) {
    $log = Join-Path $work "rotate-$([guid]::NewGuid().ToString('N').Substring(0, 8))\elytraguard.log"
    try {
        $ErrorActionPreference = 'Continue'
        $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $rotWrapper -Guard $guard -Log $log 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = 'Stop' }
    foreach ($case in $rotCases) {
        $why = @()
        if ($code -ne 0 -or $out -notmatch '(?m)^end\s*$') { $why += "exit $code, the wrapper did not finish" }
        $got = if ($out -match "(?m)^$($case.key)=(\S*)") { $Matches[1] } else { '?' }
        if ($got -ne $case.want) { $why += "$($case.key) is '$got', expected '$($case.want)'" }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] rotation note: $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] rotation note: $($case.name)" -ForegroundColor Green }
    }
}

# Steam discovery (elytraguard.ps1: Get-SteamLibraries, Get-WardogsDir). Each
# case runs in its own process under both hosts: a wrapper dot-sources the
# guard (which defines the functions and runs nothing) and calls one of them.
# Nothing real is read or written:
# - Get-ItemProperty is shadowed by a function, so the Steam registry keys are
#   never read (HKLM needs admin rights to write, and a developer machine
#   with Steam would leak its real path into the result). The stand-in answers
#   for one named key only, which picks the branch: WOW6432Node, plain Valve,
#   or neither.
# - With neither key, the guard falls back to ${env:ProgramFiles(x86)}\Steam.
#   The wrapper points that variable at the temp folder, in its own process
#   only. Shadowing alone could not cover this branch, and the variable alone
#   could not keep the real registry out. A function shadow and a process-
#   local variable behave the same under 5.1 and 7 and need no admin rights.
# Every case builds its own Steam folder, libraries and manifests under $work.
$steamWrapper = Join-Path $work 'steam-wrapper.ps1'
Set-Content $steamWrapper @'
param($Guard, $StandInPath, $StandInKey, $Pf86, $Call)
$ErrorActionPreference = 'Stop'
. $Guard
${env:ProgramFiles(x86)} = $Pf86
# Not named Steam: Get-SteamLibraries has its own $steam, which the stand-in would
# see instead (functions read their caller's variables).
function Get-ItemProperty { [CmdletBinding()] param($Path, $Name) if ($Path -eq $StandInKey) { [pscustomobject]@{ InstallPath = $StandInPath } } }
if ((Get-Command Get-ItemProperty).CommandType -ne 'Function') { throw 'Get-ItemProperty is not the stand-in' }
# Non-ASCII goes out as \uXXXX: the console code page would turn it into '?'.
function Show($s) { -join ([char[]]"$s" | ForEach-Object { if ($_ -gt 126) { '\u{0:X4}' -f [int]$_ } else { $_ } }) }
if ($Call -eq 'libs') { foreach ($l in @(Get-SteamLibraries)) { "item=$(Show $l)" } }
else { $d = Get-WardogsDir; "item=$(if ($null -eq $d) { '<null>' } else { Show $d })" }
'end'
'@
# Steam writes both files as UTF-8 without a BOM, which Windows PowerShell 5.1
# reads as ANSI unless told otherwise. Built from code points (AE, O-slash,
# A-ring), so this file's own encoding doesn't matter.
$letters = -join [char[]](0xC6, 0xD8, 0xC5)
$noBom = New-Object Text.UTF8Encoding($false)
function Show($s) { -join ([char[]]"$s" | ForEach-Object { if ($_ -gt 126) { '\u{0:X4}' -f [int]$_ } else { $_ } }) }
$wow = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'
$plain = 'HKLM:\SOFTWARE\Valve\Steam'
# via: which key answers ('fallback' = none). vdf: write libraryfolders.vdf
# naming the Steam folder and both libraries, as Steam does. acfs: manifests
# for app 1867240, in 'steam', 'lib1' or 'lib2'; make = also create the
# install folder; raw = the manifest text, without an installdir. want: paths
# with {steam}, {lib1}, {lib2} filled in, or '<null>'. utf8 = a vdf or
# manifest holds non-ASCII letters (utf8lib: in the first library's folder name).
$steamCases = @(
    @{
        # Every branch of the vdf parse: doubled backslashes become single
        # ones, a path with a space survives, "label" and "apps" lines are
        # ignored, and the Steam folder named in the vdf is not listed twice.
        name = 'libraries: the registry path and two libraries from the vdf'
        call = 'libs'; via = $wow; vdf = $true
        want = '{steam}', '{lib1}', '{lib2}'
    }
    @{
        name = 'libraries: the second registry key is used when the first is missing'
        call = 'libs'; via = $plain; vdf = $true
        want = '{steam}', '{lib1}', '{lib2}'
    }
    @{
        # No registry value and no vdf: only the Steam folder, from Program Files (x86).
        name = 'libraries: no vdf gives only the Steam folder'
        call = 'libs'; via = 'fallback'; vdf = $false
        want = '{steam}'
    }
    @{
        name = 'game folder: manifest in the second library'
        call = 'dir'; via = 'fallback'; vdf = $true
        acfs = @(@{ in = 'lib2'; dir = 'WARDOGS'; make = $true })
        want = '{lib2}\steamapps\common\WARDOGS'
    }
    @{
        name = 'game folder: manifest in the Steam folder itself'
        call = 'dir'; via = $wow; vdf = $false
        acfs = @(@{ in = 'steam'; dir = 'WARDOGS Test'; make = $true })
        want = '{steam}\steamapps\common\WARDOGS Test'
    }
    @{
        # The first library holds a leftover manifest; the loop goes on.
        name = 'game folder: a stale manifest in the first library does not hide the install'
        call = 'dir'; via = 'fallback'; vdf = $true
        acfs = @(@{ in = 'lib1'; dir = 'OldName'; make = $false }, @{ in = 'lib2'; dir = 'WARDOGS'; make = $true })
        want = '{lib2}\steamapps\common\WARDOGS'
    }
    @{
        name = 'game folder: manifest but no install folder gives nothing'
        call = 'dir'; via = 'fallback'; vdf = $true
        acfs = @(@{ in = 'lib2'; dir = 'WARDOGS'; make = $false })
        want = '<null>'
    }
    @{
        name = 'game folder: no manifest gives nothing, even with a folder named WARDOGS'
        call = 'dir'; via = 'fallback'; vdf = $true; strayDir = $true
        want = '<null>'
    }
    @{
        name = 'game folder: manifest without installdir gives nothing'
        call = 'dir'; via = 'fallback'; vdf = $true
        acfs = @(@{ in = 'lib2'; dir = 'WARDOGS'; make = $true; raw = $true })
        want = '<null>'
    }
    @{
        # Windows PowerShell 5.1 would read the vdf as ANSI: the library comes
        # back as 'Spill ' + 2 wrong characters per letter, and no such folder exists.
        name = 'libraries: a library with non-ASCII letters in its path'
        call = 'libs'; via = $wow; vdf = $true; utf8 = $true; utf8lib = $true
        want = '{steam}', '{lib1}', '{lib2}'
    }
    @{
        name = 'game folder: manifest in a library with non-ASCII letters in its path'
        call = 'dir'; via = 'fallback'; vdf = $true; utf8 = $true; utf8lib = $true
        acfs = @(@{ in = 'lib1'; dir = 'WARDOGS'; make = $true })
        want = '{lib1}\steamapps\common\WARDOGS'
    }
    @{
        # Only the manifest holds the letters (the vdf is ASCII), so this one
        # fails when just the acf read is left as ANSI.
        name = 'game folder: installdir with non-ASCII letters'
        call = 'dir'; via = 'fallback'; vdf = $true; utf8 = $true
        acfs = @(@{ in = 'lib2'; dir = "WARDOGS-$letters"; make = $true })
        want = "{lib2}\steamapps\common\WARDOGS-$letters"
    }
)
foreach ($exe in $hosts) {
    foreach ($case in $steamCases) {
        $r = Join-Path $work 'steam-case'
        Remove-Item $r -Recurse -Force -ErrorAction SilentlyContinue
        $pf86 = Join-Path $r 'ProgramFiles-x86'
        $steam = if ($case.via -eq 'fallback') { Join-Path $pf86 'Steam' } else { Join-Path $r 'Registered\Steam' }
        $lib = @{ steam = $steam; lib1 = (Join-Path $r $(if ($case.utf8lib) { "Spill $letters\SteamLibrary" } else { 'Games\SteamLibrary' })); lib2 = (Join-Path $r 'Disk 2\Steam Library') }
        foreach ($d in $lib.Values) { New-Item -ItemType Directory -Force (Join-Path $d 'steamapps') | Out-Null }
        if ($case.vdf) {
            # One entry per library, backslashes doubled as Steam writes them.
            $entries = @($lib.steam, $lib.lib1, $lib.lib2) | ForEach-Object -Begin { $i = 0 } -Process {
                "`t`"$i`"`r`n`t{`r`n`t`t`"path`"`t`t`"$($_ -replace '\\', '\\')`"`r`n`t`t`"label`"`t`t`"`"`r`n" +
                "`t`t`"apps`"`r`n`t`t{`r`n`t`t`t`"228980`"`t`t`"123456`"`r`n`t`t}`r`n`t}`r`n"; $i++
            }
            [IO.File]::WriteAllText((Join-Path $lib.steam 'steamapps\libraryfolders.vdf'), "`"libraryfolders`"`r`n{`r`n$($entries -join '')}`r`n", $noBom)
        }
        foreach ($a in $case.acfs) {
            $body = if ($a.raw) { "`t`"appid`"`t`t`"1867240`"`r`n" } else { "`t`"appid`"`t`t`"1867240`"`r`n`t`"installdir`"`t`t`"$($a.dir)`"`r`n" }
            [IO.File]::WriteAllText((Join-Path $lib[$a.in] 'steamapps\appmanifest_1867240.acf'), "`"AppState`"`r`n{`r`n$body}`r`n", $noBom)
            if ($a.make) { New-Item -ItemType Directory -Force (Join-Path $lib[$a.in] "steamapps\common\$($a.dir)") | Out-Null }
        }
        if ($case.strayDir) { New-Item -ItemType Directory -Force (Join-Path $lib.lib2 'steamapps\common\WARDOGS') | Out-Null }

        $key = if ($case.via -eq 'fallback') { 'none' } else { $case.via }
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $steamWrapper -Guard $guard -StandInPath $steam -StandInKey $key -Pf86 $pf86 -Call $case.call 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = 'Stop' }

        $why = @()
        # The case must really put non-ASCII bytes where the guard reads them.
        if ($case.utf8) {
            $bytes = Get-ChildItem $r -Recurse -Include *.vdf, *.acf | ForEach-Object { [IO.File]::ReadAllBytes($_.FullName) }
            if (-not @($bytes | Where-Object { $_ -gt 127 }).Count) { $why += 'test files hold only ASCII' }
        }
        $lines = @($out -split '\r?\n' | Where-Object { $_ })
        $got = @($lines | Where-Object { $_.StartsWith('item=') } | ForEach-Object { $_.Substring(5) })
        $want = @($case.want | ForEach-Object { $t = $_; foreach ($k in $lib.Keys) { $t = $t.Replace("{$k}", $lib[$k]) }; Show $t })
        if ($code -ne 0) { $why += "exit $code, expected 0" }
        if ($lines -notcontains 'end') { $why += 'the wrapper did not finish' }
        if (($got -join '|') -ne ($want -join '|')) { $why += "got '$($got -join "' '")', expected '$($want -join "' '")'" }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green }
    }
}

# The stop path and the run's last line of defence (the catch that logs an
# error and exits 1). Each case runs in its own process under both hosts: a
# wrapper dot-sources the guard (which runs nothing), swaps the cmdlets that
# touch services and processes for functions that only note the call, and then
# calls Invoke-GuardMain, as the script itself does at its end. No real service
# is stopped. Get-Service answers with an object whose WaitForStatus notes its
# call, as the real one is a method.
# fail: what throws, as a comma list: stop (Stop-Service), wait (WaitForStatus
# times out), lookup (Get-ElytraService), get (Get-Service, which the catch
# uses to read the state); also what is missing: nodate (the service's
# CreationDate is empty), noproc (its process is not listed), nodir (no
# -GameDir and no WARDOGS folder found). calls: the notes, in order. out: log fields that
# must match. absent: a log field that must not exist.
$mainWrapper = Join-Path $work 'main-wrapper.ps1'
Set-Content $mainWrapper @'
param($Guard, $Log, $Base, $Key, $Dir, $Calls, $Fail, [switch]$Accept)
$ErrorActionPreference = 'Stop'
$more = @{}
$failing = @($Fail -split ',')
if ($Accept) { $more.AcceptElytraChanges = $true }
# nodir: no -GameDir, so the guard asks Get-WardogsDir, which finds nothing.
if ($failing -notcontains 'nodir') { $more.GameDir = $Dir }
. $Guard -LogPath $Log -BaselinePath $Base -StateKey $Key @more
$service = [pscustomobject]@{ Name = 'Elytra.Test'; State = 'Running'; ProcessId = 4242 }
# nosvc: Elytra is not installed.
function Get-ElytraService { if ($failing -contains 'lookup') { throw 'service lookup failed' }; if ($failing -contains 'nosvc') { return $null }; $service }
# The footprint check has its own tests; here it must not read the machine.
# forgot: accepting has just removed the record of an Elytra that is gone.
# forgotseal / forgotboth: the same, but what was removed was the seal only, or the file and the seal.
# footfail: the check itself fails.
function Update-Footprint {
    param($Entry, $Svc)
    if ($failing -contains 'footfail') { throw 'footprint check broke' }
    if ($failing -contains 'forgot') { $Entry.footprint = 'accepted'; $script:RemovedRecord = @('file') }
    if ($failing -contains 'forgotseal') { $Entry.footprint = 'accepted'; $script:RemovedRecord = @('seal') }
    if ($failing -contains 'forgotboth') { $Entry.footprint = 'accepted'; $script:RemovedRecord = @('file', 'seal') }
}
# nodate: the start time cannot be read. noproc: the service's process is not listed.
function Get-CimInstance {
    param($ClassName)
    $created = if ($failing -contains 'nodate') { $null } else { (Get-Date).AddMinutes(-30) }
    $id = if ($failing -contains 'noproc') { 1 } else { 4242 }
    [pscustomobject]@{ ProcessId = $id; Name = 'svchost.exe'; ExecutablePath = $null; CreationDate = $created }
}
# Never read Steam: with no -GameDir the real lookup could find a real WARDOGS folder.
function Get-WardogsDir { $null }
# Never write to the real Application log: a machine with ElytraGuard installed has the source.
function Test-GuardEventSource { $false }
function Stop-Service {
    [CmdletBinding()] param($Name, [switch]$Force, [switch]$NoWait)
    Add-Content $Calls "stop $Name force=$($Force.IsPresent) nowait=$($NoWait.IsPresent)"
    if ($failing -contains 'stop') { throw 'Access is denied' }
}
function Get-Service {
    [CmdletBinding()] param($Name)
    Add-Content $Calls "get $Name"
    if ($failing -contains 'get') { throw 'Cannot find any service' }
    $status = if ($failing -contains 'wait') { 'StopPending' } else { 'Running' }
    $o = [pscustomobject]@{ Status = $status }
    $o | Add-Member -MemberType ScriptMethod -Name WaitForStatus -Value ({
        param($Status, $Timeout)
        Add-Content $Calls "wait $Status $($Timeout.TotalSeconds)"
        if ($failing -contains 'wait') { throw 'Timed out waiting for the service to reach Stopped' }
    }.GetNewClosure())
    $o
}
foreach ($n in 'Get-ElytraService', 'Update-Footprint', 'Get-CimInstance', 'Get-WardogsDir', 'Test-GuardEventSource', 'Stop-Service', 'Get-Service') {
    if ((Get-Command $n).CommandType -ne 'Function') { throw "$n is not the stand-in" }
}
Invoke-GuardMain
'end'
'@
$mainCases = @(
    @{
        name = 'stop: stops the service without waiting, then waits 30 s for Stopped'
        fail = 'none'; exit = 0; end = $true; result = 'stopped'; level = 'info'
        calls = 'stop Elytra.Test force=True nowait=True', 'get Elytra.Test', 'wait Stopped 30'
        out = @{ service = 'Elytra.Test'; service_state = 'Stopped'; game_running = $false }
    }
    @{
        # Safety rule: a start time that cannot be read counts as fresh.
        name = 'grace: an unreadable service start time is left alone'
        fail = 'nodate'; exit = 0; end = $true; result = 'grace'; level = 'info'
        calls = @()
        out = @{ service = 'Elytra.Test'; service_state = 'Running'; game_running = $false; game_dir_found = $true }; absent = 'uptime_min'
    }
    @{
        name = 'grace: a service process missing from the list is left alone'
        fail = 'noproc'; exit = 0; end = $true; result = 'grace'; level = 'info'
        calls = @()
        out = @{ service = 'Elytra.Test'; service_state = 'Running'; game_running = $false }; absent = 'uptime_min'
    }
    @{
        # No game folder: still stops (nothing known is running), but warns.
        name = 'warn: no game folder is logged as a warning, and the guard still stops'
        fail = 'nodir'; exit = 0; end = $true; result = 'stopped'; level = 'warn'
        message = 'WARDOGS install folder not found; using known process names only'
        calls = 'stop Elytra.Test force=True nowait=True', 'get Elytra.Test', 'wait Stopped 30'
        out = @{ service = 'Elytra.Test'; service_state = 'Stopped'; game_running = $false; game_dir_found = $false }
    }
    @{
        name = 'error: a stop that fails is logged with the state, and exits 1'
        fail = 'stop'; exit = 1; result = 'error'; level = 'error'; message = 'Access is denied'
        calls = 'stop Elytra.Test force=True nowait=True', 'get Elytra.Test'
        out = @{ service = 'Elytra.Test'; service_state = 'Running' }
    }
    @{
        name = 'error: a stop that times out is logged as an error, and exits 1'
        fail = 'wait'; exit = 1; result = 'error'; level = 'error'; message = 'Timed out waiting for the service to reach Stopped'; wrapped = $true
        calls = 'stop Elytra.Test force=True nowait=True', 'get Elytra.Test', 'wait Stopped 30', 'get Elytra.Test'
        out = @{ service = 'Elytra.Test'; service_state = 'StopPending' }
    }
    @{
        # An earlier warning must survive the error: both are in the one message.
        name = 'error: a stop that fails keeps the earlier warning in the message'
        fail = 'nodir,stop'; exit = 1; result = 'error'; level = 'error'
        message = 'WARDOGS install folder not found; using known process names only; Access is denied'
        calls = 'stop Elytra.Test force=True nowait=True', 'get Elytra.Test'
        out = @{ service = 'Elytra.Test'; service_state = 'Running' }
    }
    @{
        # Accepting with no Elytra records nothing; it must say so.
        name = 'accept: without Elytra it says there is nothing to record'
        fail = 'nosvc'; accept = $true; exit = 0; end = $true; result = 'accepted'; level = 'info'
        calls = @(); inOutput = 'Elytra is not installed, so there is nothing to record'; absent = 'service'
    }
    @{
        name = 'accept: without Elytra it says the old record was removed'
        fail = 'nosvc,forgot'; accept = $true; exit = 0; end = $true; result = 'accepted'; level = 'info'
        calls = @(); inOutput = 'Elytra is not installed; its old record was removed'; absent = 'service'
    }
    @{
        # Only the seal was there: the message must not talk of a file.
        name = 'accept: without Elytra it says only the seal was removed'
        fail = 'nosvc,forgotseal'; accept = $true; exit = 0; end = $true; result = 'accepted'; level = 'info'
        calls = @(); inOutput = 'its old seal was removed from the registry'; notInOutput = 'old record'; absent = 'service'
    }
    @{
        name = 'accept: without Elytra it says the file and the seal were removed'
        fail = 'nosvc,forgotboth'; accept = $true; exit = 0; end = $true; result = 'accepted'; level = 'info'
        calls = @(); inOutput = 'its old record and seal were removed'; absent = 'service'
    }
    @{
        # The failure text is in the message once: the throw carries it.
        name = 'error: accepting when the check fails says why once'
        fail = 'footfail'; accept = $true; exit = 1; result = 'error'; level = 'error'
        message = "Elytra's setup was not recorded: footprint check broke"
        calls = 'get Elytra.Service'; inOutput = 'footprint check broke'
        out = @{ footprint = 'error' }
    }
    @{
        # Not accepting: the failure is only a warning, and the guard still stops.
        name = 'warn: a failed check is noted once and the guard goes on'
        fail = 'footfail'; exit = 0; end = $true; result = 'stopped'; level = 'warn'
        message = 'Checking Elytra for changes failed: footprint check broke'
        calls = 'stop Elytra.Test force=True nowait=True', 'get Elytra.Test', 'wait Stopped 30'
        out = @{ footprint = 'error'; service_state = 'Stopped' }
    }
    @{
        name = 'error: before a service is found the configured name is used'
        fail = 'lookup'; exit = 1; result = 'error'; level = 'error'; message = 'service lookup failed'
        calls = 'get Elytra.Service'
        out = @{ service_state = 'Running' }; absent = 'service'
    }
    @{
        name = 'error: still logged and exits 1 when the state cannot be read'
        fail = 'lookup,get'; exit = 1; result = 'error'; level = 'error'; message = 'service lookup failed'
        calls = 'get Elytra.Service'
        absent = 'service_state'
    }
    @{
        name = 'error: accepting prints the message and exits 1'
        fail = 'lookup'; accept = $true; exit = 1; result = 'error'; level = 'error'; message = 'service lookup failed'
        calls = 'get Elytra.Service'; inOutput = 'service lookup failed'
        out = @{ service_state = 'Running' }
    }
)
foreach ($exe in $hosts) {
    foreach ($case in $mainCases) {
        $log = Join-Path $work 'main.log'
        $calls = Join-Path $work 'main-calls.txt'
        Remove-Item $log, $calls, $baseline -Recurse -Force -ErrorAction SilentlyContinue
        $extra = @()
        if ($case.accept) { $extra += '-Accept' }
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $mainWrapper -Guard $guard -Log $log -Base $baseline -Key $stateKey -Dir $gameDir -Calls $calls -Fail $case.fail @extra 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = 'Stop' }

        $why = @()
        $lines = @()
        if (Test-Path $log) { $lines = @(Get-Content $log | ConvertFrom-Json) }
        $got = if (Test-Path $calls) { @(Get-Content $calls) } else { @() }
        if ($code -ne $case.exit) { $why += "exit $code, expected $($case.exit)" }
        # Exiting from the function ends the wrapper before it says 'end'.
        $ended = [bool]($out -match '(?m)^end\s*$')
        if ($ended -ne [bool]$case.end) { $why += "the wrapper's 'end' is $(if ($case.end) { 'missing' } else { 'there' })" }
        if (($got -join '|') -ne ($case.calls -join '|')) { $why += "calls '$($got -join ' | ')', expected '$($case.calls -join ' | ')'" }
        if ($case.inOutput -and -not $out.Contains($case.inOutput)) { $why += "output lacks '$($case.inOutput)'" }
        if ($case.notInOutput -and $out.Contains($case.notInOutput)) { $why += "output says '$($case.notInOutput)'" }
        # Dot-sourcing must have run nothing: one line, from Invoke-GuardMain.
        if ($lines.Count -ne 1) { $why += "$($lines.Count) log lines, expected 1" }
        else {
            $l = $lines[0]
            if ($l.result -ne $case.result) { $why += "result '$($l.result)', expected '$($case.result)'" }
            if ($l.level -ne $case.level) { $why += "level '$($l.level)', expected '$($case.level)'" }
            # The whole message, not a part of it. A throw inside the scripted WaitForStatus
            # may come back wrapped by PowerShell ('Exception calling ...'), which such a
            # case allows for; any other difference fails.
            if ($case.message) {
                $msg = "$($l.message)"
                $wrapped = "Exception calling `"WaitForStatus`" with `"2`" argument(s): `"$($case.message)`""
                if ($msg -cne $case.message -and -not ($case['wrapped'] -eq $true -and $msg -ceq $wrapped)) { $why += "message '$msg', expected '$($case.message)'" }
            }
            if (-not $case.message -and $l.PSObject.Properties['message']) { $why += "unexpected message '$($l.message)'" }
            foreach ($k in $case.out.Keys) {
                if ("$($l.$k)" -ne "$($case.out[$k])") { $why += "$k '$($l.$k)', expected '$($case.out[$k])'" }
            }
            if ($case.absent -and $l.PSObject.Properties[$case.absent]) { $why += "unexpected field $($case.absent)" }
            if ($case.result -eq 'stopped' -and -not ($l.uptime_min -ge 29 -and $l.uptime_min -lt 40)) { $why += "uptime_min '$($l.uptime_min)'" }
            foreach ($k in 'time', 'version') { if (-not $l.PSObject.Properties[$k]) { $why += "no $k" } }
            # A manual -AcceptElytraChanges run, failed or not, says nothing about the
            # task's interval; status.ps1 reads interval_min, so only normal runs log it.
            $hasInterval = [bool]$l.PSObject.Properties['interval_min']
            if ($case.accept -and $hasInterval) { $why += 'a manual accept run logged interval_min' }
            if (-not $case.accept -and -not $hasInterval) { $why += 'no interval_min' }
        }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green }
    }
}

# Wait-ProcessExit: false while the process lives, true once its id is gone. The
# branch that polls when the process cannot be waited on (access denied) is not
# run: it needs a process this user may not open, and sleeps 5 s per round.
$waitWrapper = Join-Path $work 'wait-wrapper.ps1'
Set-Content $waitWrapper @'
param($Guard, $Which)
$ErrorActionPreference = 'Stop'
. $Guard
if ($Which -eq 'alive') { $id = $PID }
else {
    # A child that has exited: nothing has its id now.
    $me = (Get-Process -Id $PID).Path
    $child = Start-Process $me -ArgumentList '-NoProfile', '-Command', 'exit 0' -PassThru -Wait -NoNewWindow
    $id = $child.Id
    $child.Dispose()
}
$r = Wait-ProcessExit -Id $id -Milliseconds 1000
"is_bool=$($r -is [bool])"
"result=$r"
'end'
'@
$waitCases = @(
    @{ name = 'Wait-ProcessExit: false while the process still runs'; which = 'alive'; want = 'False' }
    @{ name = 'Wait-ProcessExit: true when the process id does not exist'; which = 'gone'; want = 'True' }
)
foreach ($exe in $hosts) {
    foreach ($case in $waitCases) {
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $waitWrapper -Guard $guard -Which $case['which'] 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = 'Stop' }
        $why = @()
        if ($code -ne 0) { $why += "exit $code, expected 0" }
        if ($out -notmatch '(?m)^end\s*$') { $why += 'the wrapper did not finish' }
        if ($out -notmatch '(?m)^is_bool=True\s*$') { $why += 'the result is not a bool' }
        if ($out -notmatch "(?m)^result=$($case['want'])\s*$") { $why += "result is not $($case['want'])" }
        if ($why) {
            $failed++
            Write-Host "FAIL [$exe] $($case['name'])" -ForegroundColor Red
            $why | ForEach-Object { Write-Host "     $_" }
            if ($out.Trim()) { Write-Host ($out -replace '(?m)^', '     | ') }
        }
        else { Write-Host "pass [$exe] $($case['name'])" -ForegroundColor Green }
    }
}

Remove-Item $work -Recurse -Force
Remove-Item 'HKCU:\Software\ElytraGuardTests' -Recurse -ErrorAction SilentlyContinue
if ($failed) { Write-Host "$failed failed"; exit 1 }
# The last case exits 1 on purpose, and the pwsh step ends with exit $LASTEXITCODE.
$global:LASTEXITCODE = 0
Write-Host 'all passed'
