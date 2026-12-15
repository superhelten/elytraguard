<#
.SYNOPSIS
    Helper for footprint.tests.ps1: runs install.ps1 or uninstall.ps1 with the
    machine-changing cmdlets shadowed, so nothing real is touched.
.DESCRIPTION
    Reads a scenario file (JSON) and runs the script from it with its own
    Program Files and ProgramData folders (under the temp folder), a scheduled
    task that is faked, the registry key redirected, and a clock that
    Start-Sleep moves forward instead of waiting. Writes what the script
    printed, the calls it made and any error to the result file named in the
    scenario. Not a test on its own; not run by CI directly.
#>
param([Parameter(Mandatory)][string]$ScenarioPath)

$ErrorActionPreference = 'Stop'
$global:EGT = Get-Content $ScenarioPath -Raw | ConvertFrom-Json
if (-not $EGT.programFiles.StartsWith([IO.Path]::GetTempPath())) { throw 'The test folders must be under the temp folder.' }
$env:ProgramFiles = $EGT.programFiles
$env:ProgramData = $EGT.programData
$global:calls = New-Object System.Collections.Generic.List[string]
$global:lines = New-Object System.Collections.Generic.List[string]
$global:now = [datetime]::Now
$global:stopped = $false
$global:polls = 0
$global:refused = New-Object System.Collections.Generic.List[string]
$global:events = New-Object System.Collections.Generic.List[string]
$global:clockStart = $global:now

function Add-Call($name, $a) { $global:calls.Add((@($name) + @($a | ForEach-Object { "$_" })) -join ' ') }

# The clock: the scripts wait with deadlines, which would take real minutes.
function Get-Date { $global:now }
function Start-Sleep {
    $ms = 0
    for ($i = 0; $i -lt $args.Count; $i++) {
        if ($args[$i] -eq '-Seconds') { $ms = [double]$args[$i + 1] * 1000 }
        elseif ($args[$i] -eq '-Milliseconds') { $ms = [double]$args[$i + 1] }
    }
    $global:now = $global:now.AddMilliseconds($ms)
}

# The task: absent, ready, disabled, running until stopped, or running whatever
# happens ('stuck'; with stopError the stop fails).
function Get-ScheduledTask {
    # Advanced, so -ErrorAction acts as on the real cmdlet. taskError (optional):
    # the lookup itself fails. 'notfound' is the real "no such task" error (its
    # category and id, in any language); 'nocmdlet' is a missing cmdlet, which is
    # a CommandNotFoundException and says nothing about the task; 'badparam' is a
    # code fault (NamedParameterNotFound, InvalidArgument: an id that ends in NotFound
    # but says nothing about the task); any other text is an unrelated failure with
    # that message (such as a stopped Task Scheduler).
    [CmdletBinding()] param([string]$TaskName)
    if ($global:EGT.PSObject.Properties['taskError']) {
        switch ($global:EGT.taskError) {
            'notfound' { Write-Error -Message 'No MSFT_ScheduledTask objects found with property TaskName.' -Category ObjectNotFound -ErrorId 'CmdletizationQuery_NotFound_TaskName,Get-ScheduledTask'; return }
            'nocmdlet' { & 'ElytraGuard-No-Such-Command'; return }
            'badparam' { Write-Error -Message "A parameter cannot be found that matches parameter name 'Bogus'." -Category InvalidArgument -ErrorId 'NamedParameterNotFound,Get-ScheduledTask'; return }
            default { Write-Error $global:EGT.taskError; return }
        }
    }
    $state = switch ($global:EGT.task) {
        'absent' { return $null }
        'stuck' { 'Running' }
        'disabled' { 'Disabled' }
        'running' { if ($global:stopped -and ++$global:polls -gt 2) { 'Ready' } else { 'Running' } }
        default { 'Ready' }
    }
    [pscustomobject]@{ TaskName = 'ElytraGuard'; State = $state }
}
function Stop-ScheduledTask {
    # Advanced, so -ErrorAction acts as on the real cmdlet: a stop that fails is
    # an error that -ErrorAction Stop throws and SilentlyContinue swallows.
    [CmdletBinding()] param([string]$TaskName)
    Add-Call 'Stop-ScheduledTask' @('-TaskName', $TaskName)
    # stopError: the scenario's text for a stop that fails. stopEnds (optional): the
    # run ended anyway, as when it finished just as the stop was asked for.
    if ($global:EGT.PSObject.Properties['stopError']) {
        if ($global:EGT.PSObject.Properties['stopEnds']) { $global:stopped = $true; $global:polls = 2 }  # the next look finds it Ready
        Write-Error $global:EGT.stopError; return
    }
    $global:stopped = $true
}
function Unregister-ScheduledTask {
    Add-Call 'Unregister-ScheduledTask' $args
    # unregisterError (optional): the scenario's text for an unregister that fails
    # (an error the script's $ErrorActionPreference = 'Stop' makes terminating).
    if ($global:EGT.PSObject.Properties['unregisterError']) { Write-Error $global:EGT.unregisterError; return }
}
function New-ScheduledTaskAction { Add-Call 'New-ScheduledTaskAction' $args; 'ACTION' }
function New-ScheduledTaskTrigger { Add-Call 'New-ScheduledTaskTrigger' $args; 'TRIGGER' }
function New-ScheduledTaskSettingsSet { Add-Call 'New-ScheduledTaskSettingsSet' $args; 'SETTINGS' }
function New-ScheduledTaskPrincipal { Add-Call 'New-ScheduledTaskPrincipal' $args; 'PRINCIPAL' }
function Register-ScheduledTask { Add-Call 'Register-ScheduledTask' $args }
# Copy-Item only notes that it ran, so a test can see it came after a stop.
function Copy-Item {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [Parameter(Position = 1)][string]$Destination, [switch]$Force)
    # The scripts pass their own paths as -LiteralPath: keep them literal here too.
    if ($LiteralPath) { $Path = $LiteralPath }
    Add-Call 'Copy-Item' @($Path, $Destination)
    # linkAfterCopy (optional, a folder): the log folder becomes a junction to it
    # during the copy, i.e. after the first check and before the second.
    $logLink = Join-Path $env:ProgramData 'ElytraGuard'
    if ($global:EGT.PSObject.Properties['linkAfterCopy'] -and -not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $logLink)) {
        New-Item -ItemType Junction -Path $logLink -Target $global:EGT.linkAfterCopy | Out-Null
    }
    # fileAfterCopy (optional): a user makes the log folder, with a log file in it,
    # during the copy.
    if ($global:EGT.PSObject.Properties['fileAfterCopy'] -and -not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $logLink)) {
        New-Item -ItemType Directory -Path $logLink | Out-Null
        Set-Content -LiteralPath (Join-Path $logLink 'elytraguard.log') -Value 'x'
    }
    Microsoft.PowerShell.Management\Copy-Item -LiteralPath $Path -Destination $Destination -Force:$Force
}
# Set-Acl notes the path and the owner of the ACL it was given ('none' when the
# ACL has no owner, which leaves the creator as the owner).
function Set-Acl {
    $acl = $args | Where-Object { $_ -isnot [string] } | Select-Object -First 1
    $owner = 'none'
    try { $o = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]); if ($o) { $owner = $o.Value } } catch { }
    Add-Call 'Set-Acl' (@($args | Where-Object { $_ -is [string] }) + "owner=$owner")
}
# The scenario names the owner of the log folder: a test cannot make a folder
# that another user owns.
function Get-Acl {
    $acl = New-Object psobject
    $acl | Add-Member -MemberType ScriptMethod -Name GetOwner -Value { param($type) New-Object System.Security.Principal.SecurityIdentifier($global:EGT.owner) }
    $acl
}
# lastRun (optional, a date string) is when the task last ran; without it the task
# never ran, which Windows reports as 1999-11-30. [long]: the real result is
# unsigned, so 2147750687 is possible.
function Get-ScheduledTaskInfo {
    $run = if ($global:EGT.PSObject.Properties['lastRun']) { [datetime]$global:EGT.lastRun } else { [datetime]'1999-11-30' }
    [pscustomobject]@{ LastTaskResult = [long]$global:EGT.taskResult; LastRunTime = $run }
}
# A first run that logs: the line the guard would write. Empty: it never logs.
function Start-ScheduledTask {
    Add-Call 'Start-ScheduledTask' $args
    if ($global:EGT.logLine) { Add-Content -Path (Join-Path $env:ProgramData 'ElytraGuard\elytraguard.log') -Value $global:EGT.logLine }
}
# The event log source: these only record, in their own list, so the call lists
# of the other cases stay as they are. eventError (optional) is the text of a
# failure.
$global:EventSourceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\ElytraGuard'
function New-EventLog {
    $global:events.Add((@('New-EventLog') + @($args | ForEach-Object { "$_" })) -join ' ')
    if ($global:EGT.PSObject.Properties['eventError']) { throw $global:EGT.eventError }
}
function Remove-EventLog {
    $global:events.Add((@('Remove-EventLog') + @($args | ForEach-Object { "$_" })) -join ' ')
    if ($global:EGT.PSObject.Properties['eventError']) { throw $global:EGT.eventError }
}
# Only reached if the script wrongly takes the "ask for admin" path.
function Start-Process { Add-Call 'Start-Process' $args; throw 'blocked: the script tried to start an elevated process' }

# The seal's registry key is redirected to a test key; nothing else changes.
function Test-Path {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath)
    if ($LiteralPath) { $Path = $LiteralPath }
    if ($Path -eq 'HKLM:\SOFTWARE\ElytraGuard') { $Path = $global:EGT.keyPath }
    # The event log source's key: present or not as the scenario says (eventSource), never read.
    if ($Path -eq $global:EventSourceKey) { return [bool]($global:EGT.PSObject.Properties['eventSource'] -and $global:EGT.eventSource -eq 'present') }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $Path
}
# Deleting is the one thing here that could hurt, so the shadow refuses (throws
# and returns, so the real delete never runs) anything but the temp folder and the test
# key. The path is resolved first, so '..' cannot lead out of the temp folder.
function Remove-Item {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [switch]$Recurse, [switch]$Force)
    if ($LiteralPath) { $Path = $LiteralPath }
    if ($Path -eq 'HKLM:\SOFTWARE\ElytraGuard') { $Path = $global:EGT.keyPath }
    $inTestKey = $Path -like 'HKCU:\Software\ElytraGuardTests\*' -and $Path -notlike '*..*'
    $inTemp = $false
    if (-not $inTestKey) {
        try {
            $full = [IO.Path]::GetFullPath($Path)
            $inTemp = $full.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase)
        }
        catch { }
    }
    if (-not ($inTestKey -or $inTemp)) {
        # Also noted for the result: a script's own -ErrorAction SilentlyContinue
        # may let the run go on after the throw, and the refusal must still fail.
        $message = "Remove-Item refused: '$Path' is outside the temp folder and the HKCU test key."
        $global:refused.Add($message)
        throw $message
        return
    }
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $Path -Recurse:$Recurse -Force:$Force
}

$result = [ordered]@{ lines = @(); calls = @(); events = @(); error = ''; clock = 0 }
try {
    $params = @{}
    foreach ($p in $EGT.params.PSObject.Properties) { $params[$p.Name] = $p.Value }
    & $EGT.script @params *>&1 | ForEach-Object {
        $global:lines.Add($(if ($_ -is [System.Management.Automation.WarningRecord]) { "WARNING: $_" } else { "$_" }))
    }
}
catch { $result.error = $_.Exception.Message }
# A refused delete outranks the script's own error: it means the test is unsafe.
if ($global:refused.Count) { $result.error = $global:refused[0] }
$result.lines = @($global:lines)
$result.calls = @($global:calls)
$result.events = @($global:events)
# How far the fake clock moved: Start-Sleep adds to it, nothing else does.
$result.clock = ($global:now - $global:clockStart).TotalSeconds
$result | ConvertTo-Json -Depth 4 | Set-Content $EGT.result
