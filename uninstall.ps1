<#
.SYNOPSIS
    Removes ElytraGuard: the scheduled task and the Program Files folder.
    Elytra itself is not touched. Logs and the record of Elytra's setup are
    kept unless -RemoveLogs is given.
#>
[CmdletBinding()]
param([switch]$RemoveLogs)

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

# A run that finds the game open waits for it, for hours if need be. Stop it
# before the task and the files go, or it outlives the removal and writes to
# the log after the guard is gone.
#
# Only "no such task" means there is nothing to stop. A lookup that fails for
# another reason (the Task Scheduler service is down, access is denied) says
# nothing about the task, which may still be there and running: that is a
# problem, reported at the end, never a silent "removed". "No such task" is told
# by the error's category and id (as status.ps1 does), not by its text, which is
# translated on non-English Windows. A missing cmdlet is not "no such task".
$problems = New-Object System.Collections.Generic.List[string]
$task = $null
try { $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop }
catch {
    $err = $_
    # The id is matched by its exact prefix, not '*NotFound*': NamedParameterNotFound
    # (a code fault) ends the same way and is not "no such task".
    $missing = $err.CategoryInfo.Category -eq 'ObjectNotFound' -or $err.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*'
    if (-not ($missing -and $err.Exception -isnot [Management.Automation.CommandNotFoundException])) {
        $problems.Add("Could not read the ElytraGuard task, so it was not stopped or removed ($($err.Exception.Message.Trim())).")
    }
}
if ($task) {
    # A stop that fails is said so (as install.ps1 does) and not waited for: the
    # task would still be running, and 30 s of waiting would end in a warning
    # that blames the timeout. A task that is not running (Ready, Disabled) is
    # not stopped: that stop would fail and warn for nothing.
    $stopFailed = $false
    try { if ($task.State -in 'Running', 'Queued') { Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop } }
    catch {
        $stopFailed = $true
        Write-Warning "Could not stop the ElytraGuard task ($($_.Exception.Message)); removing it anyway."
    }
    if (-not $stopFailed) {
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline -and (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running') {
            Start-Sleep -Milliseconds 500
        }
        if ((Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running') {
            Write-Warning 'The ElytraGuard task did not stop within 30 seconds; removing it anyway.'
        }
    }
    # A task that stays is a problem like any other: reported at the end, after the
    # files and the rest have been tried.
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
    catch { $problems.Add("Could not remove the ElytraGuard task ($($_.Exception.Message.Trim())).") }
}

# Every path is tried, whatever happened to the others, and the failures are
# reported together at the end, so one stuck file never leaves the logs or the
# registry key behind. A path that is not there is fine. A folder is emptied as
# far as it goes (one locked file does not stop the rest). Setup (Inno) runs this
# script from the Program Files folder while it holds its own unins* files open
# there, and deletes them itself afterwards, so those do not count as a failure.
# Any other file left in the folder does. A link (junction or symlink) is removed
# as the link and never followed: Get-ChildItem -Recurse in Windows PowerShell 5.1
# goes through junctions, and what a link points to is not ours to delete.
function Test-ElytraGuardLink($Item) { [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) }

function Get-ElytraGuardTree([string]$Path) {
    foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) {
        $child
        if ($child.PSIsContainer -and -not (Test-ElytraGuardLink $child)) { Get-ElytraGuardTree $child.FullName }
    }
}

function Remove-ElytraGuardFolder([string]$Path, [switch]$SetupOwnsRoot) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $rootItem = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($rootItem -and (Test-ElytraGuardLink $rootItem)) {
        # Not recursive: only the link goes.
        try { [IO.Directory]::Delete($Path) } catch { throw "Could not remove $Path ($($_.Exception.Message))." }
        return
    }
    # Each item on its own, children before parents: Remove-Item -Recurse can give
    # up on the rest of a folder after the first locked file.
    $items = @(Get-ElytraGuardTree $Path | Sort-Object { $_.FullName.Length } -Descending)
    foreach ($item in $items) {
        if (Test-ElytraGuardLink $item) {
            try { if ($item.PSIsContainer) { [IO.Directory]::Delete($item.FullName) } else { [IO.File]::Delete($item.FullName) } } catch { }
            continue
        }
        if ($item.PSIsContainer -and (Get-ChildItem -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue)) { continue }
        Remove-Item -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue
    }
    if (-not (Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $root = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $left = @(Get-ElytraGuardTree $Path | Where-Object { (-not $_.PSIsContainer) -or (Test-ElytraGuardLink $_) } |
        Where-Object { -not ($SetupOwnsRoot -and $_.Name -like 'unins*' -and [IO.Path]::GetDirectoryName($_.FullName).TrimEnd('\', '/') -eq $root) })
    if ($SetupOwnsRoot -and -not $left) { return }
    $what = if ($left) { "$($left.Count) file(s) stayed, e.g. $($left[0].Name)" } else { 'the folder stayed' }
    throw "Could not remove $Path ($what)."
}

function Remove-ElytraGuardKey([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    try { Remove-Item $Path -Recurse -Force -ErrorAction Stop }
    catch { throw "Could not remove $Path ($($_.Exception.Message))." }
}

# The Application event log source install.ps1 registered. The events already
# written stay in the log; only the source goes. Not there is fine.
function Remove-ElytraGuardEventSource {
    $source = 'ElytraGuard'
    if (-not (Test-Path -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\$source")) { return }
    try {
        # Remove-EventLog does not exist in PowerShell 7.
        if (Get-Command Remove-EventLog -ErrorAction SilentlyContinue) { Remove-EventLog -Source $source }
        else { [Diagnostics.EventLog]::DeleteEventSource($source) }
    }
    catch { throw "Could not remove the event log source $source ($($_.Exception.Message))." }
}

$steps = @({ Remove-ElytraGuardFolder (Join-Path $env:ProgramFiles 'ElytraGuard') -SetupOwnsRoot }, { Remove-ElytraGuardEventSource })
if ($RemoveLogs) {
    $steps += { Remove-ElytraGuardFolder (Join-Path $env:ProgramData 'ElytraGuard') }
    # The baseline's seal; without the baseline it would read as deleted.
    $steps += { Remove-ElytraGuardKey 'HKLM:\SOFTWARE\ElytraGuard' }
}
foreach ($step in $steps) {
    try { & $step } catch { $problems.Add($_.Exception.Message) }
}
if ($problems.Count) { throw "$($problems -join ' ') ElytraGuard was not fully removed." }
Write-Host 'ElytraGuard removed.'
