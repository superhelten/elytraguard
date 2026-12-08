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
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline -and (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running') {
        Start-Sleep -Milliseconds 500
    }
    if ((Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State -eq 'Running') {
        Write-Warning 'The ElytraGuard task did not stop within 30 seconds; removing it anyway.'
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

# A path that is not there is fine. One that cannot be removed (a file in use,
# no rights) stops the script, so it does not report a removal that did not happen.
function Remove-ElytraGuardPath([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    try { Remove-Item $Path -Recurse -Force -ErrorAction Stop }
    catch { throw "Could not remove $Path ($($_.Exception.Message)). ElytraGuard was not fully removed." }
}

Remove-ElytraGuardPath (Join-Path $env:ProgramFiles 'ElytraGuard')
if ($RemoveLogs) {
    Remove-ElytraGuardPath (Join-Path $env:ProgramData 'ElytraGuard')
    # The baseline's seal; without the baseline it would read as deleted.
    Remove-ElytraGuardPath 'HKLM:\SOFTWARE\ElytraGuard'
}
Write-Host 'ElytraGuard removed.'
