<#
.SYNOPSIS
    Installs ElytraGuard: copies the guard to Program Files and registers a
    SYSTEM scheduled task that runs it at startup and every 5 minutes by default (-IntervalMinutes
    changes it).

.PARAMETER IntervalMinutes
    How often the guard runs.

.PARAMETER GraceMinutes
    Passed to the guard: minimum Elytra uptime before it may be stopped.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 60)][int]$IntervalMinutes = 5,
    [ValidateRange(1, 120)][int]$GraceMinutes = 10
)

$ErrorActionPreference = 'Stop'

# Without admin rights, ask for them (the Windows UAC prompt) and run again
# in a new window that stays open until the result has been read.
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argList = foreach ($p in $PSBoundParameters.GetEnumerator()) {
        if ($p.Value -is [switch]) { if ($p.Value) { "-$($p.Key)" } } else { "-$($p.Key) $($p.Value)" }
    }
    $self = $PSCommandPath -replace "'", "''"
    $command = "`$failed = `$false; try { & '$self' $($argList -join ' ') } catch { Write-Host `$_ -ForegroundColor Red; `$failed = `$true }; " +
        "Read-Host 'Press Enter to close'; if (`$failed) { exit 1 }"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Write-Host 'This needs administrator rights. Accept the Windows prompt to continue in a new window.'
    try {
        $proc = Start-Process powershell.exe -Verb RunAs -Wait -PassThru `
            -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    } catch {
        Write-Host 'Cancelled: no administrator rights were given, so nothing was changed.' -ForegroundColor Yellow
        exit 1
    }
    exit $proc.ExitCode
}

$TaskName = 'ElytraGuard'
$BinDir = Join-Path $env:ProgramFiles 'ElytraGuard'
$LogDir = Join-Path $env:ProgramData 'ElytraGuard'

# A normal user can make C:\ProgramData\ElytraGuard before the install, and
# then stays its owner and can redirect what SYSTEM writes there. A junction
# would also make Set-Acl below change the ACL of its target. So refuse such a
# folder before anything is changed; the user has to remove it first. The check
# runs again right before Set-Acl, as a user can make the folder in between
# (while the task stops and the files are copied). That second check comes too
# late to leave the machine untouched: the new files are already in place, so
# -AfterCopy makes the message say that the install stopped halfway.
#
# Only a folder made in this run (-MadeNow) may be owned by the installing user.
# One that was there before is not: a non-elevated process of the same user
# has the same SID, so it could have made it, and an elytraguard.log inside it
# (which Set-Acl on the folder does not reset) would stay the user's to rewrite.
function Assert-LogDirSafe([switch]$AfterCopy, [switch]$MadeNow) {
    if (-not (Test-Path -LiteralPath $LogDir)) { return }
    $existing = Get-Item -LiteralPath $LogDir -Force
    $owner = (Get-Acl -LiteralPath $LogDir).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    $problem = $null
    if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $problem = "$LogDir is a link (reparse point), not a plain folder. Remove it and run the installer again."
    }
    else {
        # The installing admin may own a folder made in this run (Windows can set the
        # creator as default owner instead of Administrators); that is not a threat.
        $allowed = @('S-1-5-32-544', 'S-1-5-18')
        if ($MadeNow) { $allowed += [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
        if ($owner -notin $allowed) {
            $problem = "$LogDir is owned by $owner, not by Administrators or SYSTEM. Remove it and run the installer again."
        }
        elseif ($MadeNow -and @(Get-ChildItem -LiteralPath $LogDir -Force).Count) {
            # A folder made in this run is empty: a user made this one and put a file in it.
            $problem = "$LogDir was made by someone else while the installer ran (it is not empty). Remove it and run the installer again."
        }
    }
    if (-not $problem) { return }
    if ($AfterCopy) {
        throw "Install stopped halfway: the new files are in $BinDir, but the task was not (re)registered and the log folder was not locked down. $problem"
    }
    throw "Refusing to install: $problem"
}
Assert-LogDirSafe

# A run that finds the game open waits for it, for hours if need be, and
# -MultipleInstances IgnoreNew below makes a new start a no-op while it runs. So
# a reinstall would leave the old code running, and the copy would write over a
# file in use. Stop the run first (as uninstall.ps1 does); if it will not stop,
# warn and go on, as the install is still worth finishing.
$stuck = $false
try {
    $old = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($old -and $old.State -eq 'Running') {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline -and (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running') {
            Start-Sleep -Milliseconds 500
        }
        if ((Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running') {
            Write-Warning 'The ElytraGuard task did not stop within 30 seconds; installing anyway.'
            $stuck = $true
        }
    }
}
catch {
    Write-Warning "Could not stop the ElytraGuard task ($($_.Exception.Message)); installing anyway."
    # The stop may have failed because the run had just ended: look again.
    try { $stuck = (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running' } catch { }
}

# The task runs as SYSTEM, so the script must not be writable by normal users.
# Program Files already grants Users read/execute only.
New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
foreach ($f in 'elytraguard.ps1', 'status.ps1') { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination $BinDir -Force }

# Log folder: SYSTEM and Administrators write, Users read (so a log shipper
# running as the user can read it).
# Decided right before the folder is made, not at the start (the stop and the copy
# take time): only a folder made here may be owned by the installing user.
$made = -not (Test-Path -LiteralPath $LogDir)
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Assert-LogDirSafe -AfterCopy -MadeNow:$made
$acl = New-Object System.Security.AccessControl.DirectorySecurity
$acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
$acl.SetAccessRuleProtection($true, $false)
$inherit = 'ContainerInherit, ObjectInherit'
foreach ($rule in @(
        @('*S-1-5-18', 'FullControl'),       # SYSTEM
        @('*S-1-5-32-544', 'FullControl'),   # Administrators
        @('*S-1-5-32-545', 'ReadAndExecute') # Users
    )) {
    $sid = New-Object System.Security.Principal.SecurityIdentifier($rule[0].TrimStart('*'))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $rule[1], $inherit, 'None', 'Allow')))
}
Set-Acl -LiteralPath $LogDir -AclObject $acl

# The guard writes its warnings and errors to the Windows Application event log
# under this source (Event Viewer > Windows Logs > Application). Registering a
# source needs admin rights, which this script has. The guard works without it
# and writes no events then, so a failure here warns and the install goes on.
$EventSource = 'ElytraGuard'
try {
    if (-not (Test-Path -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\$EventSource")) {
        # New-EventLog does not exist in PowerShell 7.
        if (Get-Command New-EventLog -ErrorAction SilentlyContinue) { New-EventLog -LogName Application -Source $EventSource }
        else { [Diagnostics.EventLog]::CreateEventSource($EventSource, 'Application') }
    }
}
catch { Write-Warning "Could not register the event log source $EventSource ($($_.Exception.Message)); warnings and errors will only be in the log file." }

$script = Join-Path $BinDir 'elytraguard.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -GraceMinutes $GraceMinutes -IntervalMinutes $IntervalMinutes"
$triggers = @(
    (New-ScheduledTaskTrigger -AtStartup),
    (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes))
)
# A run that finds the game open lasts until the game closes. The one-day
# limit only ends a run that has hung; the next trigger starts a fresh one.
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Days 1) -MultipleInstances IgnoreNew -Priority 7
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal `
    -Description 'Stops the Elytra anti-cheat service (WARDOGS) when the game is not running. https://github.com/superhelten/elytraguard' -Force | Out-Null

$LogPath = Join-Path $LogDir 'elytraguard.log'
function Get-LastLogLine {
    # The guard writes the log as UTF-8 without a BOM; 5.1 would read it as ANSI.
    try { if (Test-Path -LiteralPath $LogPath) { Get-Content -LiteralPath $LogPath -Tail 1 -Encoding UTF8 -ErrorAction Stop } } catch { }
}

# Setup shows status.ps1 right after this. On a reinstall the log still ends
# with a line from the old install, possibly weeks old, and status.ps1 would
# report that the guard has stopped running. So wait until this first run has
# logged. Every run logs, also one that then waits for WARDOGS to close.
$before = Get-LastLogLine
Start-ScheduledTask -TaskName $TaskName
$deadline = (Get-Date).AddSeconds(60)
do {
    Start-Sleep -Seconds 1
    $last = Get-LastLogLine
} while ($last -eq $before -and (Get-Date) -lt $deadline)

$info = Get-ScheduledTaskInfo -TaskName $TaskName
# The result is unsigned on Windows, but some hosts hand it over signed
# (-2147216609 is 2147750687): compare it as a positive number, as status.ps1 does.
$taskResult = [long]$info.LastTaskResult
if ($taskResult -lt 0) { $taskResult += 4294967296 }
$runState = switch ($taskResult) {
    0 { 'finished' }
    267009 {
        if ($last -match '"result":\s*"game_running"') { 'still running (it keeps running while WARDOGS is open)' }
        else { 'still running' }
    }
    267011 { 'not started yet' }
    default { "exited with code $taskResult" }
}
# The old run was left running, so IgnoreNew made the start above a no-op: the
# result and the log are the old run's, and no first run was started.
if ($stuck) { $runState = 'not started (the previous run is still running and did not stop)' }
Write-Host "ElytraGuard installed. First run: $runState"
if ($stuck) { Write-Host 'The previous run is still going and no new first run was started; the new version is used from the next run after it ends.' }
elseif ($last -ne $before) { Write-Host "First run logged: $last" }
else {
    # A run that has ended will not log later; one that is going or has not started may.
    $noLog = switch ($taskResult) {
        267009 { 'The first run is still running and has not written to the log after 60 seconds; the status may show an older check until it does.' }
        267011 { 'The first run has not started after 60 seconds, so it has not written to the log; the status may show an older check until it does.' }
        0 { "The first run finished without writing to the log; the status may show an older check until the next run (every $IntervalMinutes minutes)." }
        default { "The first run exited with code $taskResult without writing to the log; the status may show an older check until the next run (every $IntervalMinutes minutes)." }
    }
    Write-Host $noLog
}
Write-Host "Log: $LogPath"
Write-Host "Check health any time: powershell -NoProfile -ExecutionPolicy Bypass -File `"$BinDir\status.ps1`""
