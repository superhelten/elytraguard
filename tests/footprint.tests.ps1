<#
.SYNOPSIS
    Checks how elytraguard.ps1 compares Elytra's setup with its baseline,
    and that it inventories a folder, under both Windows PowerShell 5.1 and
    PowerShell 7 when present. Also checks install.ps1 and uninstall.ps1
    with the task, the ACL and the registry key faked (see
    script-harness.ps1); those cases need admin rights and are skipped
    without them, or fail when the CI variable is set (the runner is admin).
    Nothing outside a temp folder and a HKCU test key is written; the key is
    removed when the run ends.
#>
[CmdletBinding()]
param([switch]$Inner)

if (-not $Inner) {
    $failed = 0
    try {
        foreach ($exe in @('powershell.exe', 'pwsh.exe') | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue }) {
            & $exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Inner
            if ($LASTEXITCODE) { $failed++ }
        }
    }
    finally {
        # The cases keep their registry keys under this one; a run that died
        # half-way (or exited 1) must not leave them behind.
        Remove-Item 'HKCU:\Software\ElytraGuardTests' -Recurse -ErrorAction SilentlyContinue
    }
    if ($failed) { exit 1 }
    $global:LASTEXITCODE = 0
    Write-Host 'all passed'
    return
}

. (Join-Path $PSScriptRoot '..\elytraguard.ps1')
$exe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }

# A file record; $thumb '' means not signed.
function File($path, $hash, $thumb = 'T1', $signer = 'Vaiiya Corporate Limited') {
    if (-not $thumb) { $signer = '' }
    [pscustomobject]@{ path = $path; sha256 = $hash; signer = $signer; thumbprint = $thumb; chain = $(if ($thumb) { "$thumb>ROOT" } else { '' }) }
}
function Footprint([hashtable]$service = @{}, $files = $null, $related = @(), [bool]$inWindows = $false) {
    $svc = @{
        name = 'Elytra.Service'; path = 'C:\Program Files\Elytra\service.exe'; start_mode = 'Manual'
        account = 'LocalSystem'; type = 'Own Process'; dacl = 'D:(A;;RPWP;;;AU)'; recovery = ''; depends = ''
    }
    foreach ($k in $service.Keys) { $svc[$k] = $service[$k] }
    if ($null -eq $files) { $files = @((File 'control.exe' 'AAAA1111'), (File 'service.exe' 'BBBB2222')) }
    [pscustomobject]@{
        service = [pscustomobject]$svc; dir = 'C:\Program Files\Elytra'; dir_in_windows = $inWindows
        files = @($files); related = @($related)
    }
}

$base = Footprint
$cases = @(
    @{ name = 'nothing changed'; new = (Footprint); want = @() }
    @{
        name = 'an update signed by the same company'
        new  = (Footprint -files @((File 'control.exe' 'AAAA1111'), (File 'service.exe' 'CCCC3333')))
        want = @('info:service.exe changed (CCCC3333)')
    }
    @{
        name = 'a changed file that is not signed'
        new  = (Footprint -files @((File 'control.exe' 'AAAA1111'), (File 'service.exe' 'CCCC3333' '')))
        want = @('warn:service.exe changed, not signed')
    }
    @{
        name = 'a new file signed by someone else'
        new  = (Footprint -files @((File 'control.exe' 'AAAA1111'), (File 'service.exe' 'BBBB2222'), (File 'x.dll' 'DDDD4444' 'T9' 'Someone Else')))
        want = @("warn:x.dll added, signed with a new certificate: 'Someone Else' T9")
    }
    @{
        # Same company name on another certificate: not trusted on the name alone.
        name = 'the same company name on another certificate'
        new  = (Footprint -files @((File 'control.exe' 'AAAA1111'), (File 'service.exe' 'CCCC3333' 'T2')))
        want = @("warn:service.exe changed, signed with a new certificate: 'Vaiiya Corporate Limited' T2")
    }
    @{
        name = 'a driver file, even from the same company'
        new  = (Footprint -files @((File 'control.exe' 'AAAA1111'), (File 'service.exe' 'BBBB2222'), (File 'drv\elytra.sys' 'EEEE5555')))
        want = @('warn:driver file drv\elytra.sys added')
    }
    @{
        name = 'a file removed'
        new  = (Footprint -files @((File 'service.exe' 'BBBB2222')))
        want = @('info:control.exe removed')
    }
    @{
        name = 'starts with Windows'
        new  = (Footprint -service @{ start_mode = 'Auto' })
        want = @("warn:start type 'Manual' -> 'Auto'")
    }
    @{
        name = 'runs as another account'
        new  = (Footprint -service @{ account = '.\ElytraUser' })
        want = @("warn:service account 'LocalSystem' -> '.\ElytraUser'")
    }
    @{
        name = 'permissions and recovery actions'
        new  = (Footprint -service @{ dacl = 'D:(A;;RP;;;SY)'; recovery = 'AAAA' })
        want = @('warn:service permissions changed', 'warn:service recovery actions changed')
    }
    @{
        name = 'a new scheduled task and a removed driver'
        old  = (Footprint -related @('driver:elytrakm'))
        new  = (Footprint -related @('task:\Elytra\Update'))
        want = @('warn:new task:\Elytra\Update', 'info:driver:elytrakm removed')
    }
    @{
        name = 'moved into the Windows folder'
        new  = (Footprint -inWindows $true -files @())
        want = @('warn:service program moved into the Windows folder', 'info:control.exe removed', 'info:service.exe removed')
    }
    @{
        name = 'an older baseline without some fields'
        old  = [pscustomobject]@{ service = [pscustomobject]@{ name = 'Elytra.Service' }; dir = 'C:\Program Files\Elytra' }
        new  = (Footprint -files @())
        want = @("warn:service program '' -> 'C:\Program Files\Elytra\service.exe'", "warn:start type '' -> 'Manual'",
                 "warn:service account '' -> 'LocalSystem'", "warn:service type '' -> 'Own Process'",
                 'warn:service permissions changed')
    }
)

$failed = 0
foreach ($case in $cases) {
    $old = if ($case.ContainsKey('old')) { $case.old } else { $base }
    # Round-trip through JSON, as the guard reads its baseline from a file.
    $old = $old | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    $got = @(Compare-ElytraFootprint $old $case.new | ForEach-Object { "$($_.severity):$($_.text)" })
    $missing = @($case.want | Where-Object { $_ -notin $got })
    $extra = @($got | Where-Object { $_ -notin $case.want })
    if ($missing -or $extra) {
        $failed++
        Write-Host "FAIL [$exe] $($case.name)" -ForegroundColor Red
        $missing | ForEach-Object { Write-Host "     missing $_" }
        $extra | ForEach-Object { Write-Host "     unexpected $_" }
    }
    else { Write-Host "pass [$exe] $($case.name)" -ForegroundColor Green }
}

# A folder with [ ] in its path (D:\Games [SSD]\Elytra) must be inventoried
# too: wildcard matching would otherwise give an empty list and no error. Only
# .exe, .dll and .sys count, whatever the case; .txt and .json are left out.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-tests-$PID"
$dir = Join-Path $work 'Elytra [x]'
New-Item -ItemType Directory -Force $dir | Out-Null
foreach ($name in 'svc.exe', 'lib.dll', 'LOUD.EXE', 'notes.txt', 'elytra-baseline.json') {
    Set-Content -LiteralPath (Join-Path $dir $name) 'not really anything'
}
$fp = Get-ElytraFootprint ([pscustomobject]@{
        Name = 'ElytraGuardTestNoSuchService'; PathName = "`"$(Join-Path $dir 'svc.exe')`""
        StartMode = 'Manual'; StartName = 'LocalSystem'; ServiceType = 'Own Process'
    }) $null
$paths = (@($fp.files | ForEach-Object { $_.path }) -join ',')
Remove-Item $work -Recurse -Force
if ($paths -ne 'lib.dll,LOUD.EXE,svc.exe') {
    $failed++
    Write-Host "FAIL [$exe] inventory of a folder with brackets in its path" -ForegroundColor Red
    Write-Host "     files '$paths'"
}
else { Write-Host "pass [$exe] inventory of a folder with brackets in its path" -ForegroundColor Green }

# Inventory of a real folder: program files only, Content\ left out, an
# unsigned file recorded without a signer, and a known hash not re-checked.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-tests-$PID"
New-Item -ItemType Directory -Force (Join-Path $work 'Content'), (Join-Path $work 'bin') | Out-Null
Set-Content (Join-Path $work 'service.exe') 'not really a program'
Set-Content (Join-Path $work 'bin\helper.dll') 'not really a library'
Set-Content (Join-Path $work 'Content\data.dll') 'data package'
Set-Content (Join-Path $work 'readme.txt') 'text'
$svc = [pscustomobject]@{
    Name = 'ElytraGuardTestNoSuchService'; PathName = "`"$(Join-Path $work 'service.exe')`" --flag"
    StartMode = 'Manual'; StartName = 'LocalSystem'; ServiceType = 'Own Process'
}
$serviceHash = (Get-FileHash (Join-Path $work 'service.exe') -Algorithm SHA256).Hash
$previous = [pscustomobject]@{ files = @((File 'service.exe' $serviceHash 'REMEMBERED' 'Remembered Signer')) }
$fp = Get-ElytraFootprint $svc $previous
$paths = @($fp.files | ForEach-Object { $_.path })
$why = @()
if (($paths -join ',') -ne 'bin\helper.dll,service.exe') { $why += "files '$($paths -join ',')'" }
$helper = @($fp.files | Where-Object { $_.path -eq 'bin\helper.dll' })[0]
if ($helper.signer -or $helper.thumbprint) { $why += 'unsigned file got a signer' }
if (@($fp.files | Where-Object { $_.path -eq 'service.exe' })[0].thumbprint -ne 'REMEMBERED') { $why += 'known hash was checked again' }
if ($fp.service.path -ne (Join-Path $work 'service.exe')) { $why += "service path '$($fp.service.path)'" }
if ($fp.dir_in_windows) { $why += 'temp folder taken for the Windows folder' }
if ($fp.service.dacl) { $why += 'permissions read for a service that does not exist' }
Remove-Item $work -Recurse -Force
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] inventory of a folder" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] inventory of a folder" -ForegroundColor Green }

# A service in the Windows folder: no inventory of System32.
$fp = Get-ElytraFootprint ([pscustomobject]@{
        Name = 'EventLog'; PathName = "$env:SystemRoot\System32\svchost.exe -k LocalServiceNetworkRestricted -p"
        StartMode = 'Auto'; StartName = 'NT AUTHORITY\LocalService'; ServiceType = 'Share Process'
    }) $null
if (-not $fp.dir_in_windows -or @($fp.files).Count) {
    $failed++
    Write-Host "FAIL [$exe] no inventory of the Windows folder" -ForegroundColor Red
}
else { Write-Host "pass [$exe] no inventory of the Windows folder" -ForegroundColor Green }

# A read that fails is not "gone". Each of the three reads that used to be
# silent (the service's registry key, Elytra's folder, the scheduled tasks) is
# made to fail in turn, as a denied folder or an unreachable Task Scheduler
# would. The footprint must throw instead of coming back without the files,
# tasks or settings; through Invoke-Guard that is footprint 'error' plus a
# warning, the run still ends as it would, and neither the baseline nor its seal
# moves. With the failure gone again the same record still matches ('same').
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-readfail-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
Set-Content (Join-Path $work 'service.exe') 'not really a program'
Set-Content (Join-Path $work 'helper.dll') 'not really a library'
$BaselinePath = Join-Path $work 'elytra-baseline.json'
$StateKey = "HKCU:\Software\ElytraGuardTests\readfail-$PID"
$script:readFailSvc = [pscustomobject]@{
    Name = 'ElytraGuardTestNoSuchService'; PathName = "`"$(Join-Path $work 'service.exe')`""
    StartMode = 'Manual'; StartName = 'LocalSystem'; ServiceType = 'Own Process'; State = 'Stopped'
}
$shadows = [ordered]@{
    'Get-ScheduledTask' = { [CmdletBinding()] param() Write-Error 'The Task Scheduler service is unavailable.' }
    'Get-ChildItem'     = { [CmdletBinding()] param([string]$LiteralPath, [switch]$Recurse, [switch]$File) Write-Error "Access to the path '$LiteralPath' is denied." }
    'Get-ItemProperty'  = {
        [CmdletBinding()] param([Parameter(Position = 0)][string]$Path)
        if ($Path -like '*\Services\*') { Write-Error 'Requested registry access is not allowed.'; return }
        Microsoft.PowerShell.Management\Get-ItemProperty -Path $Path
    }
}
$realGetService = (Get-Item function:Get-ElytraService).ScriptBlock
New-Item function:Get-ElytraService -Value { $script:readFailSvc } -Force | Out-Null
$why = @()
try {
    $e = @{ level = 'info' }
    Update-Footprint $e $script:readFailSvc
    if ($e['footprint'] -ne 'recorded') { $why += "first record: footprint '$($e['footprint'])', $($e['message'])" }
    $baselineBefore = (Get-FileHash $BaselinePath -Algorithm SHA256).Hash
    $sealBefore = Get-Seal
    foreach ($cmdlet in $shadows.Keys) {
        New-Item "function:$cmdlet" -Value $shadows[$cmdlet] -Force | Out-Null
        try {
            $threw = ''
            try { Get-ElytraFootprint $script:readFailSvc $null | Out-Null } catch { $threw = $_.Exception.Message }
            if (-not $threw) { $why += "$cmdlet failing: Get-ElytraFootprint carried on without it" }
            $e = @{ level = 'info' }
            $result = Invoke-Guard $e
        }
        finally { Remove-Item "function:$cmdlet" }
        if ($result -ne 'idle') { $why += "$cmdlet failing: the run ended '$result', not as usual ('idle')" }
        if ($e['footprint'] -ne 'error') { $why += "$cmdlet failing: footprint '$($e['footprint'])', expected 'error'" }
        if ($e.level -ne 'warn' -or "$($e['message'])" -notlike 'Checking Elytra for changes failed: could not*') {
            $why += "$cmdlet failing: level '$($e.level)', message '$($e['message'])'"
        }
        if ((Get-FileHash $BaselinePath -Algorithm SHA256).Hash -ne $baselineBefore -or (Get-Seal) -ne $sealBefore) {
            $why += "$cmdlet failing: the baseline or its seal changed"
        }
        $e = @{ level = 'info' }
        Update-Footprint $e $script:readFailSvc
        if ($e['footprint'] -ne 'same') { $why += "after $cmdlet worked again: footprint '$($e['footprint'])', $($e['message'])" }
    }
}
finally {
    New-Item function:Get-ElytraService -Value $realGetService -Force | Out-Null
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $StateKey -Recurse -ErrorAction SilentlyContinue
}
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] a failed read is an error, not a removal" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] a failed read is an error, not a removal" -ForegroundColor Green }

# Content\ is not part of the footprint and changes all the time, so a read
# error that names a path under it (a folder deleted while it was listed) must
# not turn the footprint into an error; the same error elsewhere still does.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-content-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
Set-Content (Join-Path $work 'service.exe') 'not really a program'
$script:contentSvc = [pscustomobject]@{
    Name = 'ElytraGuardTestNoSuchService'; PathName = "`"$(Join-Path $work 'service.exe')`""
    StartMode = 'Manual'; StartName = 'LocalSystem'; ServiceType = 'Own Process'; State = 'Stopped'
}
$script:errTarget = Join-Path $work 'Content\gone'
$why = @()
try {
    New-Item function:Get-ChildItem -Value {
        [CmdletBinding()] param([string]$LiteralPath, [switch]$Recurse, [switch]$File)
        Write-Error -Message 'Could not find a part of the path.' -TargetObject $script:errTarget
        Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $LiteralPath -Recurse -File
    } -Force | Out-Null
    $threw = ''
    try { Get-ElytraFootprint $script:contentSvc $null | Out-Null } catch { $threw = $_.Exception.Message }
    if ($threw) { $why += "an error under Content\ made the footprint fail: $threw" }
    $script:errTarget = Join-Path $work 'bin\gone'
    $threw = ''
    try { Get-ElytraFootprint $script:contentSvc $null | Out-Null } catch { $threw = $_.Exception.Message }
    if (-not $threw) { $why += 'an error outside Content\ did not make the footprint fail' }
}
finally {
    Remove-Item function:Get-ChildItem -ErrorAction SilentlyContinue
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] a read error under Content\ is not a footprint error" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] a read error under Content\ is not a footprint error" -ForegroundColor Green }

# Steam repair: the Elytra folder is deleted and its files are verified again
# while the service stays registered. While the folder is missing (or holds no
# program files) the recorded file list must be kept, not replaced by an empty
# one: otherwise every file that comes back is "added" and, with no known
# certificate left, a warning. The missing folder stays visible as an info
# message on every run; it is not a warning and not a change of the baseline.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-repair-$PID"
$elytraDir = Join-Path $work 'Elytra'
$BaselinePath = Join-Path $work 'elytra-baseline.json'
$StateKey = "HKCU:\Software\ElytraGuardTests\repair-$PID"
$script:repairSvc = [pscustomobject]@{
    Name = 'ElytraGuardTestNoSuchService'; PathName = "`"$(Join-Path $elytraDir 'service.exe')`""
    StartMode = 'Manual'; StartName = 'LocalSystem'; ServiceType = 'Own Process'; State = 'Stopped'
}
function Write-RepairFiles([string]$serviceText) {
    New-Item -ItemType Directory -Force $elytraDir | Out-Null
    Set-Content (Join-Path $elytraDir 'service.exe') $serviceText
    Set-Content (Join-Path $elytraDir 'helper.dll') 'not really a library'
}
$realGetSigner = (Get-Item function:Get-Signer).ScriptBlock
New-Item function:Get-Signer -Value {
    param([string]$Path)
    [pscustomobject]@{ signer = 'Vaiiya Corporate Limited'; thumbprint = 'T1'; chain = 'T1>ROOT' }
} -Force | Out-Null
$why = @()
try {
    Write-RepairFiles 'version one'
    $e = @{ level = 'info' }
    Update-Footprint $e $script:repairSvc
    if ($e['footprint'] -ne 'recorded') { $why += "first record: footprint '$($e['footprint'])'" }
    $before = (Get-FileHash $BaselinePath -Algorithm SHA256).Hash
    $sealBefore = Get-Seal

    # (a) The folder is gone, the service is still there; the guard runs more than once.
    Remove-Item $elytraDir -Recurse -Force
    foreach ($run in 1, 2) {
        $e = @{ level = 'info' }
        Update-Footprint $e $script:repairSvc
        if ($e['footprint'] -ne 'same' -or $e.level -ne 'info') { $why += "folder missing, run ${run}: footprint '$($e['footprint'])', level '$($e.level)', $($e['message'])" }
        if ("$($e['message'])" -notlike '*folder is missing*') { $why += "folder missing, run ${run}: the missing folder is not said: '$($e['message'])'" }
        if ((Get-FileHash $BaselinePath -Algorithm SHA256).Hash -ne $before -or (Get-Seal) -ne $sealBefore) { $why += "folder missing, run ${run}: the baseline or its seal was replaced" }
    }
    if (@((Get-Content -LiteralPath $BaselinePath -Raw -Encoding UTF8 | ConvertFrom-Json).files).Count -ne 2) { $why += 'folder missing: the file list in the baseline is not the two recorded files' }

    # An empty folder is the same as a missing one (Steam creates it before it fills it).
    New-Item -ItemType Directory -Force $elytraDir | Out-Null
    $e = @{ level = 'info' }
    Update-Footprint $e $script:repairSvc
    if ($e['footprint'] -ne 'same' -or $e.level -ne 'info' -or (Get-FileHash $BaselinePath -Algorithm SHA256).Hash -ne $before) { $why += "empty folder: footprint '$($e['footprint'])', level '$($e.level)', $($e['message'])" }

    # (b) The same files come back.
    Write-RepairFiles 'version one'
    $e = @{ level = 'info' }
    Update-Footprint $e $script:repairSvc
    if ($e['footprint'] -ne 'same' -or $e.level -ne 'info' -or $e.ContainsKey('message')) { $why += "same files back: footprint '$($e['footprint'])', level '$($e.level)', $($e['message'])" }
    if ((Get-FileHash $BaselinePath -Algorithm SHA256).Hash -ne $before) { $why += 'same files back: the baseline changed' }

    # (c) A new version comes back, signed by a certificate the baseline knows: an update.
    Remove-Item $elytraDir -Recurse -Force
    $e = @{ level = 'info' }
    Update-Footprint $e $script:repairSvc
    Write-RepairFiles 'version two'
    $e = @{ level = 'info' }
    Update-Footprint $e $script:repairSvc
    if ($e['footprint'] -ne 'updated' -or $e.level -ne 'info' -or "$($e['message'])" -notlike 'Elytra updated: service.exe changed*') {
        $why += "new version back: footprint '$($e['footprint'])', level '$($e.level)', $($e['message'])"
    }

    # A changed service is still caught while the folder is missing.
    Remove-Item $elytraDir -Recurse -Force
    $changedSvc = $script:repairSvc.PSObject.Copy()
    $changedSvc.StartMode = 'Auto'
    $e = @{ level = 'info' }
    Update-Footprint $e $changedSvc
    if ($e['footprint'] -ne 'changed' -or $e.level -ne 'warn' -or "$($e['message'])" -notlike "*start type 'Manual' -> 'Auto'*") {
        $why += "folder missing, service changed: footprint '$($e['footprint'])', level '$($e.level)', $($e['message'])"
    }
}
finally {
    New-Item function:Get-Signer -Value $realGetSigner -Force | Out-Null
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $StateKey -Recurse -ErrorAction SilentlyContinue
}
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] Steam repair of Elytra's folder is no false alarm" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] Steam repair of Elytra's folder is no false alarm" -ForegroundColor Green }

# Elytra's service gone but its folder left behind: a warning, which
# accepting clears by forgetting the old setup.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-gone-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
$BaselinePath = Join-Path $work 'elytra-baseline.json'
$StateKey = "HKCU:\Software\ElytraGuardTests\footprint-$PID"
Save-Baseline ([pscustomobject]@{ dir = $work })
$why = @()
$e = @{ level = 'info' }
Update-Footprint $e $null
if ($e.level -ne 'warn' -or "$($e['message'])" -notlike '*service is gone*') { $why += "no warning: level '$($e.level)'" }
$AcceptElytraChanges = $true
$e = @{ level = 'info' }
Update-Footprint $e $null
$AcceptElytraChanges = $false
if ($e['footprint'] -ne 'accepted' -or $e.level -ne 'info') { $why += "accept gave footprint '$($e['footprint'])', level '$($e.level)'" }
if (Test-Path $BaselinePath) { $why += 'baseline still there after accepting' }
$e = @{ level = 'info' }
Update-Footprint $e $null
if ($e.level -ne 'info') { $why += 'still warns after accepting' }
Remove-Item $work -Recurse -Force
Remove-Item $StateKey -Recurse -ErrorAction SilentlyContinue
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] Elytra gone, folder left behind" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] Elytra gone, folder left behind" -ForegroundColor Green }

# Elytra gone, accepting: what is reported removed is what was there. Only the
# seal (no file) names no file; file and seal name both; a removal that fails
# makes accepting fail instead of reporting the record gone.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-footprint-forget-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
$BaselinePath = Join-Path $work 'elytra-baseline.json'
$StateKey = "HKCU:\Software\ElytraGuardTests\forget-$PID"
$why = @()
$AcceptElytraChanges = $true
try {
    $script:RemovedRecord = @('not set')
    Set-Seal 'ABC123'
    $e = @{ level = 'info' }
    Update-Footprint $e $null
    if ($e['footprint'] -ne 'accepted') { $why += "seal only: footprint '$($e['footprint'])'" }
    if ((@($script:RemovedRecord) -join ',') -ne 'seal') { $why += "seal only: removed '$(@($script:RemovedRecord) -join ',')', expected 'seal'" }
    if (Get-Seal) { $why += 'seal only: the seal is still there' }

    Set-Content $BaselinePath '{}'
    $script:RemovedRecord = @('not set')
    Set-Seal 'ABC123'
    $e = @{ level = 'info' }
    Update-Footprint $e $null
    if ((@($script:RemovedRecord) -join ',') -ne 'file,seal') { $why += "file and seal: removed '$(@($script:RemovedRecord) -join ',')', expected 'file,seal'" }
    if ((Test-Path $BaselinePath) -or (Get-Seal)) { $why += 'file and seal: something is still there' }

    # A file somebody holds open without Delete sharing can't be removed.
    Set-Content $BaselinePath '{}'
    $script:RemovedRecord = @('not set')
    Set-Seal 'ABC123'
    $e = @{ level = 'info' }
    $holder = [IO.File]::Open($BaselinePath, 'Open', 'Read', 'None')
    $threw = $false
    try { Update-Footprint $e $null } catch { $threw = $true }
    finally { $holder.Dispose() }
    if (-not $threw) { $why += 'a file that cannot be removed did not stop accepting' }
    if ($e['footprint'] -eq 'accepted') { $why += 'a file that cannot be removed was called accepted' }
    if (-not (Test-Path $BaselinePath)) { $why += 'the held file is gone' }
}
finally { $AcceptElytraChanges = $false }
Remove-Item $work -Recurse -Force
Remove-Item $StateKey -Recurse -ErrorAction SilentlyContinue
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] Elytra gone, accepting names what it removed" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] Elytra gone, accepting names what it removed" -ForegroundColor Green }

# A baseline holding non-ASCII letters in its paths, saved as UTF-8 without a
# BOM (what PowerShell 7 writes; Windows PowerShell 5.1 writes a BOM): reading
# it back must not garble the paths, or Elytra looks changed on every run. Also
# with a BOM, which the guard itself writes under Windows PowerShell 5.1. Built
# from code points, so this file's own encoding doesn't matter.
$letters = -join [char[]](0xC6, 0xD8, 0xC5)
foreach ($bom in $false, $true) {
    $work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-utf8-$letters-$PID"
    New-Item -ItemType Directory -Force (Join-Path $work 'bin') | Out-Null
    Set-Content (Join-Path $work 'service.exe') 'not really a program'
    Set-Content (Join-Path $work "bin\helper-$letters.dll") 'not really a library'
    $BaselinePath = Join-Path $work 'elytra-baseline.json'
    $StateKey = "HKCU:\Software\ElytraGuardTests\utf8-$PID"
    $svc = [pscustomobject]@{
        Name = 'ElytraGuardTestNoSuchService'; PathName = "`"$(Join-Path $work 'service.exe')`" --flag"
        StartMode = 'Manual'; StartName = 'LocalSystem'; ServiceType = 'Own Process'
    }
    $why = @()
    try {
        $json = Get-ElytraFootprint $svc $null | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($BaselinePath, $json, (New-Object Text.UTF8Encoding($bom)))
        Set-Seal (Get-FileHash $BaselinePath -Algorithm SHA256).Hash
        $bytes = [IO.File]::ReadAllBytes($BaselinePath)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        if ($hasBom -ne $bom) { $why += "test file has BOM $hasBom, expected $bom" }
        if (-not (@($bytes | Where-Object { $_ -gt 127 }).Count)) { $why += 'test baseline holds only ASCII' }
        $e = @{ level = 'info' }
        Update-Footprint $e $svc
        if ($e['footprint'] -ne 'same') { $why += "footprint '$($e['footprint'])', expected 'same': $($e['message'])" }
        if ($e.level -ne 'info') { $why += "level '$($e.level)'" }
    }
    finally {
        Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item $StateKey -Recurse -ErrorAction SilentlyContinue
    }
    $label = "baseline with non-ASCII paths, $(if ($bom) { 'with' } else { 'without' }) BOM"
    if ($why) {
        $failed++
        Write-Host "FAIL [$exe] $label" -ForegroundColor Red
        $why | ForEach-Object { Write-Host "     $_" }
    }
    else { Write-Host "pass [$exe] $label" -ForegroundColor Green }
}

# Only a valid signature counts: a certificate Windows doesn't trust, or a
# signed file changed afterwards, reads as not signed.
$work = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-signer-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Vaiiya Corporate Limited' -CertStoreLocation Cert:\CurrentUser\My
$why = @()
try {
    $script = Join-Path $work 'signed.ps1'
    Set-Content $script "'hello'"
    Set-AuthenticodeSignature $script $cert | Out-Null
    $s = Get-Signer $script
    if ($s.signer -or $s.thumbprint) { $why += "untrusted certificate accepted as '$($s.signer)'" }
    Add-Content $script "'changed'"
    $s = Get-Signer $script
    if ($s.signer -or $s.thumbprint) { $why += 'tampered file accepted' }
}
finally {
    Remove-Item "Cert:\CurrentUser\My\$($cert.Thumbprint)" -ErrorAction SilentlyContinue
    Remove-Item $work -Recurse -Force
}
# A validly signed program, if this machine has one to hand.
$signed = @("$PSHOME\pwsh.exe", "$env:ProgramFiles\PowerShell\7\pwsh.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($signed) {
    $s = Get-Signer $signed
    if (-not $s.signer -or $s.thumbprint -notmatch '^[0-9A-F]{40}$' -or $s.chain -notlike "$($s.thumbprint)>*") {
        $why += "valid signature read as '$($s.signer)' / '$($s.thumbprint)' / '$($s.chain)'"
    }
}
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] only valid signatures count" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] only valid signatures count" -ForegroundColor Green }

# The log and baseline folders: ProgramData lets Users write, so a folder the
# guard makes itself is locked down: SYSTEM and Administrators write, Users read
# (as install.ps1 does for the log folder). A folder that is already there is
# left alone. Here the ACL and Set-Acl are stand-ins that note the call (they
# live in the child scope of & { } and go away after it); the rules themselves
# are checked below, on Windows only.
$aclWork = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-acl-tests-$PID"
$newLog = Join-Path $aclWork 'newlog'
$newBase = Join-Path $aclWork 'newbase'
$oldDir = Join-Path $aclWork 'existing'
New-Item -ItemType Directory -Force $oldDir | Out-Null
$aclCalls = New-Object System.Collections.Generic.List[string]
& {
    function New-GuardFolderAcl { 'THE-ACL' }
    function Set-Acl { param($LiteralPath, $AclObject) $aclCalls.Add("$LiteralPath|$AclObject") }
    function Set-Seal { param($Hash) }
    $LogPath = Join-Path $newLog 'elytraguard.log'
    $BaselinePath = Join-Path $newBase 'elytra-baseline.json'
    Write-GuardLog @{ result = 'idle' }
    Save-Baseline ([pscustomobject]@{ files = @() })
    # A second write into the made folders must not set the rights again.
    Write-GuardLog @{ result = 'idle' }
    $LogPath = Join-Path $oldDir 'elytraguard.log'
    $BaselinePath = Join-Path $oldDir 'elytra-baseline.json'
    Write-GuardLog @{ result = 'idle' }
    Save-Baseline ([pscustomobject]@{ files = @() })
}
$why = @()
$want = @("$newLog|THE-ACL", "$newBase|THE-ACL")
if ((@($aclCalls) -join ' ; ') -ne ($want -join ' ; ')) { $why += "Set-Acl calls '$(@($aclCalls) -join ' ; ')', expected '$($want -join ' ; ')'" }
foreach ($f in @(@($newLog, 'elytraguard.log'), @($newBase, 'elytra-baseline.json'), @($oldDir, 'elytraguard.log'), @($oldDir, 'elytra-baseline.json'))) {
    if (-not (Test-Path (Join-Path $f[0] $f[1]))) { $why += "$($f[1]) was not written in $($f[0])" }
}
Remove-Item $aclWork -Recurse -Force
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] the guard locks down the folders it makes" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] the guard locks down the folders it makes" -ForegroundColor Green }

# The guard's own paths are literal: '[' and ']' in a folder name (a Steam
# library, ProgramData) are not wildcards. Without -LiteralPath, Test-Path
# on 'a[x]b' looks for 'axb', so the log was never rotated, the baseline read as
# deleted, and the Steam files were not found. The log, the baseline, the Steam
# files and the game folder all sit in folders with brackets here. The seal
# (registry) and the ACL are stand-ins.
$litWork = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-literal-$PID"
$litDir = Join-Path $litWork 'a[x]b'
$litNew = Join-Path $litWork 'new[y]'
$litSteam = Join-Path $litWork 'steam[1]'
$litLib = Join-Path $litWork 'lib[2]'
[void][IO.Directory]::CreateDirectory($litDir)
[void][IO.Directory]::CreateDirectory((Join-Path $litSteam 'steamapps'))
[void][IO.Directory]::CreateDirectory((Join-Path $litLib 'steamapps\common\Game[x]'))
$litLog = Join-Path $litDir 'elytraguard.log'
[IO.File]::WriteAllText($litLog, ('x' * 1100000))
[IO.File]::WriteAllText((Join-Path $litSteam 'steamapps\libraryfolders.vdf'), "`"libraryfolders`" { `"0`" { `"path`" `"$($litLib.Replace('\', '\\'))`" } }")
[IO.File]::WriteAllText((Join-Path $litLib "steamapps\appmanifest_$WardogsAppId.acf"), '"AppState" { "installdir" "Game[x]" }')
$lit = @{ seal = '' }
try {
    & {
        function New-GuardFolderAcl { 'THE-ACL' }
        function Set-Acl { param($LiteralPath, $AclObject) }
        function Set-Seal { param($Hash) $lit.seal = $Hash }
        function Get-Seal { $lit.seal }
        function Remove-ItemProperty { [CmdletBinding()] param($Path, $Name) $lit.seal = '' }
        function Get-ItemProperty { [CmdletBinding()] param($Path, $Name) [pscustomobject]@{ InstallPath = $litSteam } }
        $LogPath = $litLog
        $BaselinePath = Join-Path $litDir 'elytra-baseline.json'
        Write-GuardLog @{ result = 'idle' }
        $lit.rotated = Test-Path -LiteralPath "$litLog.1"
        $lit.rotatedSize = if ($lit.rotated) { (Get-Item -LiteralPath "$litLog.1").Length } else { 0 }
        $lit.logSize = if (Test-Path -LiteralPath $litLog) { (Get-Item -LiteralPath $litLog).Length } else { -1 }
        $LogPath = Join-Path $litNew 'elytraguard.log'
        Write-GuardLog @{ result = 'idle' }
        $lit.newLog = Test-Path -LiteralPath $LogPath
        Save-Baseline ([pscustomobject]@{ dir = $litDir }) @{ level = 'info' }
        $lit.baseline = Test-Path -LiteralPath $BaselinePath
        $lit.tmpLeft = Test-Path -LiteralPath "$BaselinePath.tmp"
        $lit.problem = Test-Baseline
        $e = @{ level = 'info' }
        Update-Footprint $e $null
        $lit.footprint = "$($e['footprint'])"
        $lit.wardogs = Get-WardogsDir
        $AcceptElytraChanges = [switch]$true
        $e = @{ level = 'info' }
        Update-Footprint $e $null
        $lit.accepted = "$($e['footprint'])"
        $lit.baselineLeft = Test-Path -LiteralPath $BaselinePath
    }
}
catch { $lit.error = $_.Exception.Message }
finally {
    if (Test-Path -LiteralPath $litWork) { Remove-Item -LiteralPath $litWork -Recurse -Force }
}
$why = @()
if ($lit['error']) { $why += "error: $($lit.error)" }
if (-not $lit['rotated']) { $why += 'the log of 1.1 MB in a folder with [ ] was not rotated' }
elseif ($lit.rotatedSize -lt 1MB -or $lit.logSize -gt 1000 -or $lit.logSize -lt 1) { $why += "after rotation the old log is $($lit.rotatedSize) bytes and the new one $($lit.logSize)" }
if (-not $lit['newLog']) { $why += 'no log was written in a new folder with [ ]' }
if (-not $lit['baseline']) { $why += 'the baseline was not written in a folder with [ ]' }
if ($lit['tmpLeft']) { $why += 'the .tmp baseline was left behind' }
if ($lit['problem']) { $why += "Test-Baseline: the baseline $($lit.problem)" }
if ($lit['footprint'] -ne 'changed') { $why += "reading the baseline: footprint '$($lit['footprint'])', expected 'changed' (service gone, folder still there)" }
if ($lit['wardogs'] -ne (Join-Path $litLib 'steamapps\common\Game[x]')) { $why += "Get-WardogsDir found '$($lit['wardogs'])' in Steam folders with [ ]" }
if ($lit['accepted'] -ne 'accepted' -or $lit['baselineLeft'] -or $lit['seal']) { $why += "accepting: footprint '$($lit['accepted'])', baseline left $($lit['baselineLeft'])" }
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] the guard's own paths are literal (brackets in a folder name)" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] the guard's own paths are literal (brackets in a folder name)" -ForegroundColor Green }

# A folder that cannot be locked down (Set-Acl throws, e.g. not elevated) must
# not stop the guard: the log line is still written, and it says so as a
# warning (the task runs as SYSTEM, where a console warning is never seen).
$failWork = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-acl-fail-$PID"
& {
    function New-GuardFolderAcl { 'THE-ACL' }
    function Set-Acl { param($LiteralPath, $AclObject) throw 'access denied' }
    $LogPath = Join-Path $failWork 'elytraguard.log'
    $script:aclFailThrew = $false
    try { Write-GuardLog @{ result = 'idle'; level = 'info' } 3>$null } catch { $script:aclFailThrew = $true }
}
$why = @()
if ($aclFailThrew) { $why += 'a failing Set-Acl aborted Write-GuardLog' }
if (-not (Test-Path -LiteralPath (Join-Path $failWork 'elytraguard.log'))) { $why += 'the log line was not written after a failing Set-Acl' }
else {
    $line = Get-Content -LiteralPath (Join-Path $failWork 'elytraguard.log') -Encoding UTF8 | Select-Object -Last 1 | ConvertFrom-Json
    if ($line.level -ne 'warn') { $why += "the log line's level is '$($line.level)', expected warn" }
    if (-not ($line.PSObject.Properties['message'] -and $line.message -like 'Could not lock down*access denied*')) { $why += "the log line's message is '$($line.PSObject.Properties['message'] | ForEach-Object Value)', expected it to start with 'Could not lock down' and give the reason" }
}
if (Test-Path -LiteralPath $failWork) { Remove-Item -LiteralPath $failWork -Recurse -Force }
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] a folder that cannot be locked down does not stop the guard" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] a folder that cannot be locked down does not stop the guard" -ForegroundColor Green }

# The baseline and its seal move together. A seal that cannot be written (the
# registry is closed to us) must not leave the new baseline next to the old
# seal: every later run would report "changed outside ElytraGuard" or "no seal"
# and blame someone else. So the seal goes first; if it fails, the old baseline
# and old seal stay (no .tmp left) and the error says the seal was the problem.
# If the move then fails, the old seal is put back. The seal is held in memory.
# The real Move-Item -Force over an existing file deletes it first and then
# moves, so a locked .tmp would leave no baseline: with a baseline in place the
# guard uses File.Replace, which fails without touching it. The cases for that:
# 'lock' holds the .tmp open (from inside the seal stand-in, once the .tmp is
# written) so Replace fails like a scanner's lock; 'movedeletes' is a Move-Item
# that deletes the target and then throws, which must never be reached with a
# baseline in place; 'gone' removes the baseline during the seal write.
$sealWork = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-sealfail-$PID"
[void][IO.Directory]::CreateDirectory($sealWork)
$seal = @{ value = ''; fail = $false; failMove = $false; mode = ''; held = $null; moves = 0 }
$sealRun = {
    param($name, [bool]$hadOld, [bool]$failSeal, [bool]$failMove, [string]$mode = '')
    $BaselinePath = Join-Path $sealWork "$name.json"
    $seal.value = ''
    $seal.fail = $false
    $seal.failMove = $false
    $seal.mode = ''
    $seal.moves = 0
    if ($hadOld) { Save-Baseline ([pscustomobject]@{ files = @('old') }) }
    $oldBytes = if ($hadOld) { [IO.File]::ReadAllText($BaselinePath) } else { $null }
    $oldSeal = $seal.value
    # The set-up save above went through Move-Item (no baseline yet): not counted.
    $seal.moves = 0
    $seal.fail = $failSeal
    $seal.failMove = $failMove
    $seal.mode = $mode
    $threw = ''
    try { Save-Baseline ([pscustomobject]@{ files = @('new') }) } catch { $threw = $_.Exception.Message }
    $res = @{
        threw = $threw; problem = (Test-Baseline); tmpLeft = (Test-Path -LiteralPath "$BaselinePath.tmp")
        exists = (Test-Path -LiteralPath $BaselinePath); sealSame = ($seal.value -eq $oldSeal)
        bytesSame = ($hadOld -and (Test-Path -LiteralPath $BaselinePath) -and ([IO.File]::ReadAllText($BaselinePath) -eq $oldBytes))
        moves = $seal.moves
    }
    if ($seal.held) { $seal.held.Dispose(); $seal.held = $null }
    $res
}
$sealRes = @{}
& {
    function New-GuardFolderAcl { 'THE-ACL' }
    function Set-Acl { param($LiteralPath, $AclObject) }
    function Set-Seal {
        param($Hash)
        if ($seal.fail) { throw 'Requested registry access is not allowed.' }
        $seal.value = $Hash
        # Only the first write of a run (the new seal) touches the files; the
        # one that puts the old seal back must find them as the move left them.
        if ($seal.mode -eq 'lock' -and -not $seal.held) {
            $seal.held = New-Object IO.FileStream("$BaselinePath.tmp", [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }
        if ($seal.mode -eq 'gone' -and (Test-Path -LiteralPath $BaselinePath)) { [IO.File]::Delete($BaselinePath) }
    }
    function Get-Seal { $seal.value }
    function Remove-ItemProperty { [CmdletBinding()] param($Path, $Name) $seal.value = '' }
    function Move-Item {
        [CmdletBinding()] param($LiteralPath, $Destination, [switch]$Force)
        $seal.moves++
        if ($seal.mode -eq 'movedeletes') {
            # What the real cmdlet does with -Force over an existing target.
            if (Test-Path -LiteralPath $Destination) { [IO.File]::Delete($Destination) }
            throw 'The process cannot access the file because it is being used by another process.'
        }
        if ($seal.failMove) { throw 'The process cannot access the file.' }
        Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination -Force:$Force
    }
    $sealRes.update = & $sealRun 'update' $true $true $false
    $sealRes.first = & $sealRun 'first' $false $true $false
    $sealRes.move = & $sealRun 'move' $true $false $false 'lock'
    $sealRes.moveDeletes = & $sealRun 'movedeletes' $true $false $false 'movedeletes'
    $sealRes.gone = & $sealRun 'gone' $true $false $true 'gone'
    $sealRes.moveFirst = & $sealRun 'movefirst' $false $false $true
    $sealRes.ok = & $sealRun 'ok' $true $false $false
}
Remove-Item -LiteralPath $sealWork -Recurse -Force
$why = @()
foreach ($k in 'update', 'first') {
    $r = $sealRes[$k]
    if ($r.threw -notlike '*seal*not allowed*') { $why += "${k}: the error is '$($r.threw)', expected it to say the seal could not be written, with the reason" }
    if ($r.problem) { $why += "${k}: the next run would say the baseline $($r.problem)" }
    if ($r.tmpLeft) { $why += "${k}: the .tmp baseline was left behind" }
}
if (-not $sealRes.update.bytesSame) { $why += 'update: the old baseline was replaced although its seal could not be written' }
if ($sealRes.first.exists) { $why += 'first: a baseline was left with no seal' }
foreach ($k in 'move', 'moveFirst') {
    $r = $sealRes[$k]
    if (-not $r.threw) { $why += "${k}: a failing move did not throw" }
    if (-not $r.sealSame) { $why += "${k}: the seal was changed although the baseline was not moved" }
    if ($r.problem) { $why += "${k}: the next run would say the baseline $($r.problem)" }
}
# A locked .tmp over an existing baseline: the old baseline stays, with its content and seal.
$r = $sealRes.move
if (-not $r.exists) { $why += 'move: the old baseline is gone after a locked .tmp' }
if (-not $r.bytesSame) { $why += 'move: the old baseline was changed or removed by a move that failed' }
# A Move-Item that deletes the target before it fails is never reached with a baseline in place.
$r = $sealRes.moveDeletes
if ($r.moves) { $why += 'movedeletes: Move-Item was used over an existing baseline (it deletes the target first)' }
if ($r.threw -or $r.problem -or $r.sealSame -or -not $r.exists) { $why += "movedeletes: error '$($r.threw)', baseline $($r.problem), exists $($r.exists), seal unchanged $($r.sealSame)" }
# A baseline that vanished while the seal was written: the failure says so, and the next run says deleted.
$r = $sealRes.gone
if ($r.threw -notlike '*is gone*') { $why += "gone: the error is '$($r.threw)', expected it to say the old baseline is gone" }
if ($r.problem -ne 'has been deleted') { $why += "gone: the next run says '$($r.problem)', expected 'has been deleted'" }
$ok = $sealRes.ok
if ($ok.threw -or $ok.problem -or $ok.sealSame) { $why += "a normal save: error '$($ok.threw)', baseline $($ok.problem), seal unchanged $($ok.sealSame)" }
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] a seal that cannot be written does not leave a baseline that blames someone else" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] a seal that cannot be written does not leave a baseline that blames someone else" -ForegroundColor Green }

# A junction as the log or baseline folder is not followed: SYSTEM would write
# and rotate there, in a folder it did not choose. The log is skipped with a
# warning and never throws (a throw would change when Elytra is stopped); the
# baseline throws (Update-Footprint turns that into a warning). Set-Acl and the
# seal are stand-ins, so nothing outside the temp folder changes.
$linkWork = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-link-tests-$PID"
$linkTarget = Join-Path $linkWork 'target'
$linkLog = Join-Path $linkWork 'loglink'
$linkBase = Join-Path $linkWork 'baselink'
$linkLogThrew = $false
$linkLogWarned = $false
$linkBaseError = ''
$linkAclCalls = New-Object System.Collections.Generic.List[string]
$why = @()
try {
    New-Item -ItemType Directory -Force $linkTarget | Out-Null
    New-Item -ItemType Junction -Path $linkLog -Target $linkTarget | Out-Null
    New-Item -ItemType Junction -Path $linkBase -Target $linkTarget | Out-Null
    & {
        function New-GuardFolderAcl { 'THE-ACL' }
        function Set-Acl { param($LiteralPath, $AclObject) $linkAclCalls.Add("$LiteralPath") }
        function Set-Seal { param($Hash) }
        $LogPath = Join-Path $linkLog 'elytraguard.log'
        $BaselinePath = Join-Path $linkBase 'elytra-baseline.json'
        try { $out = @(Write-GuardLog @{ result = 'idle' } 3>&1) }
        catch { $script:linkLogThrew = $true; $out = @() }
        $script:linkLogWarned = [bool](@($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count)
        try { Save-Baseline ([pscustomobject]@{ files = @() }) }
        catch { $script:linkBaseError = $_.Exception.Message }
    }
    $inTarget = @(Get-ChildItem -LiteralPath $linkTarget -Force | ForEach-Object Name)
    if ($inTarget) { $why += "files were written through the link: $($inTarget -join ', ')" }
    if ($linkLogThrew) { $why += 'Write-GuardLog threw for a log folder that is a link' }
    if (-not $linkLogWarned) { $why += 'Write-GuardLog gave no warning for a log folder that is a link' }
    if ($linkBaseError -notlike '*is a link*') { $why += "Save-Baseline's error is '$linkBaseError', expected it to say the path is a link" }
    if ($linkAclCalls.Count) { $why += "Set-Acl was called on a link: $(@($linkAclCalls) -join ', ')" }
}
finally {
    # Delete only the links (not recursive), so nothing behind them is touched.
    foreach ($l in $linkLog, $linkBase) { if (Test-Path -LiteralPath $l) { [IO.Directory]::Delete($l) } }
    if (Test-Path -LiteralPath $linkWork) { Remove-Item -LiteralPath $linkWork -Recurse -Force }
}
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] the guard does not write through a link as its log or baseline folder" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] the guard does not write through a link as its log or baseline folder" -ForegroundColor Green }

# A link made between the first check and the New-Item (a user can race the
# guard) must not get the ACL either: the folder is checked again before
# Set-Acl. Test-GuardLink is a stand-in that sees a link once the folder is
# there, as a junction made in that window would be. Write-GuardLog still never
# throws; Save-Baseline's error is the same as for a link that was there first.
$raceWork = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-race-tests-$PID"
$raceAclCalls = New-Object System.Collections.Generic.List[string]
$raceLogThrew = $false
$raceLogWarned = $false
$raceBaseError = ''
$why = @()
try {
    & {
        function New-GuardFolderAcl { 'THE-ACL' }
        function Set-Acl { param($LiteralPath, $AclObject) $raceAclCalls.Add("$LiteralPath") }
        function Set-Seal { param($Hash) }
        function Test-GuardLink { param([string]$Path) [bool](Test-Path -LiteralPath $Path) }
        $LogPath = Join-Path $raceWork 'log\elytraguard.log'
        $BaselinePath = Join-Path $raceWork 'base\elytra-baseline.json'
        try { $out = @(Write-GuardLog @{ result = 'idle' } 3>&1) }
        catch { $script:raceLogThrew = $true; $out = @() }
        $script:raceLogWarned = [bool](@($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count)
        try { Save-Baseline ([pscustomobject]@{ files = @() }) }
        catch { $script:raceBaseError = $_.Exception.Message }
    }
    if ($raceLogThrew) { $why += 'Write-GuardLog threw for a log folder that became a link' }
    if (-not $raceLogWarned) { $why += 'Write-GuardLog gave no warning for a log folder that became a link' }
    if ($raceBaseError -notlike '*is a link*') { $why += "Save-Baseline's error is '$raceBaseError', expected it to say the path is a link" }
    if ($raceAclCalls.Count) { $why += "Set-Acl was called on a folder that became a link: $(@($raceAclCalls) -join ', ')" }
}
finally {
    if (Test-Path -LiteralPath $raceWork) { Remove-Item -LiteralPath $raceWork -Recurse -Force }
}
if ($why) {
    $failed++
    Write-Host "FAIL [$exe] the guard checks again for a link before it sets the rights of a folder it made" -ForegroundColor Red
    $why | ForEach-Object { Write-Host "     $_" }
}
else { Write-Host "pass [$exe] the guard checks again for a link before it sets the rights of a folder it made" -ForegroundColor Green }

# The rules of that ACL, read back from the object (nothing is set on disk).
# The ACL classes exist on Windows only.
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { Write-Host "skip [$exe] the folder ACL's rules (Windows only)" -ForegroundColor Yellow }
else {
    $why = @()
    $acl = New-GuardFolderAcl
    if (-not $acl.AreAccessRulesProtected) { $why += 'the ACL inherits from ProgramData' }
    $sidType = [System.Security.Principal.SecurityIdentifier]
    $rules = @($acl.GetAccessRules($true, $true, $sidType) | ForEach-Object {
            "$($_.IdentityReference.Value) $($_.AccessControlType) $($_.FileSystemRights) $($_.InheritanceFlags) inherited=$($_.IsInherited)"
        })
    $inh = 'ContainerInherit, ObjectInherit'
    $readExec = [System.Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize'
    $wantRules = @("S-1-5-18 Allow FullControl $inh inherited=False", "S-1-5-32-544 Allow FullControl $inh inherited=False", "S-1-5-32-545 Allow $readExec $inh inherited=False")
    # Users must not hold any right that changes the folder or what is in it.
    $writeBits = [int]([System.Security.AccessControl.FileSystemRights]'WriteData, AppendData, WriteAttributes, WriteExtendedAttributes, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership')
    foreach ($r in $acl.GetAccessRules($true, $true, $sidType)) {
        if ($r.IdentityReference.Value -eq 'S-1-5-32-545' -and (([int]$r.FileSystemRights -band $writeBits) -ne 0)) { $why += "Users can write: $($r.FileSystemRights)" }
    }
    if ((@($rules | Sort-Object) -join ' ; ') -ne (@($wantRules | Sort-Object) -join ' ; ')) { $why += "rules '$($rules -join ' ; ')'" }
    if ($acl.GetOwner($sidType).Value -ne 'S-1-5-32-544') { $why += "owner '$($acl.GetOwner($sidType).Value)', expected Administrators" }
    if ($why) {
        $failed++
        Write-Host "FAIL [$exe] the folder ACL's rules" -ForegroundColor Red
        $why | ForEach-Object { Write-Host "     $_" }
    }
    else { Write-Host "pass [$exe] the folder ACL's rules" -ForegroundColor Green }
}

# install.ps1 and uninstall.ps1, run in a child process by tests\script-harness.ps1
# with the scheduled task, the ACL, the registry key and the clock faked and
# Program Files and ProgramData moved to a temp folder. The script body needs
# admin rights (without them the script asks for a UAC prompt), so the cases
# that run it are skipped, with a note, when the tests run without them.
$igAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$igKey = "HKCU:\Software\ElytraGuardTests\install-$PID"
$igMe = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value  # the SID the child process runs as

function Invoke-Harness([string]$dir, [string]$target, [hashtable]$params = @{}, [hashtable]$scenario = @{}) {
    $s = @{
        script = (Join-Path (Split-Path $PSScriptRoot) $target); params = $params; programFiles = "$dir\pf"; programData = "$dir\pd"
        task = 'absent'; taskResult = 0; logLine = '{"result":"ok"}'; keyPath = $igKey; result = "$dir\result.json"
        owner = 'S-1-5-32-544'  # the owner an existing log folder appears to have
    }
    foreach ($k in $scenario.Keys) { $s[$k] = $scenario[$k] }
    $s | ConvertTo-Json -Depth 4 | Set-Content "$dir\scenario.json"
    & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'script-harness.ps1') "$dir\scenario.json" | Out-Null
    if (-not (Test-Path "$dir\result.json")) { return [pscustomobject]@{ lines = @(); calls = @(); events = @(); error = 'the harness wrote no result'; clock = -1.0 } }
    $r = Get-Content "$dir\result.json" -Raw | ConvertFrom-Json
    # clock: seconds the fake clock moved, i.e. how long the script waited.
    [pscustomobject]@{ lines = @($r.lines); calls = @($r.calls); events = @($r.events); error = "$($r.error)"; clock = [double]$r.clock }
}
function Get-Call($r, [string]$name) { @($r.calls | Where-Object { $_.StartsWith($name) }) }
function Test-AnyContains($list, [string]$part) { @($list | Where-Object { $_.Contains($part) }).Count -gt 0 }

# Runs $run with a fresh temp folder and a list to add reasons to; fails if any.
function Test-InstallCase([string]$name, [bool]$needsAdmin, [scriptblock]$run) {
    if ($needsAdmin -and -not $igAdmin) {
        # The CI runner is admin, so there a missing right is a fault, not a reason to skip.
        if ($env:CI) {
            $script:failed++
            Write-Host "FAIL [$exe] $name (needs admin rights, and this CI run has none)" -ForegroundColor Red
        }
        else { Write-Host "skip [$exe] $name (needs admin rights)" -ForegroundColor Yellow }
        return
    }
    $dir = Join-Path ([IO.Path]::GetTempPath()) "elytraguard-install-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Force "$dir\pf", "$dir\pd" | Out-Null
    $why = New-Object System.Collections.Generic.List[string]
    try { & $run $dir $why } catch { $why.Add("threw: $($_.Exception.Message)") }
    finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
    if ($why.Count) {
        $script:failed++
        Write-Host "FAIL [$exe] $name" -ForegroundColor Red
        $why | ForEach-Object { Write-Host "     $_" }
    }
    else { Write-Host "pass [$exe] $name" -ForegroundColor Green }
}

# install.ps1: what it registers, copies and reports.
Test-InstallCase 'install: defaults, files and task' $true {
    param($dir, $why)
    $r = Invoke-Harness $dir 'install.ps1'
    if ($r.error) { $why.Add("error: $($r.error)") }
    if (-not (Test-AnyContains (Get-Call $r 'New-ScheduledTaskAction') "-File `"$dir\pf\ElytraGuard\elytraguard.ps1`" -GraceMinutes 10 -IntervalMinutes 5")) { $why.Add('action does not run the installed guard with 10 and 5') }
    $triggers = Get-Call $r 'New-ScheduledTaskTrigger'
    if (-not (Test-AnyContains $triggers '-AtStartup')) { $why.Add('no trigger at startup') }
    if (-not (Test-AnyContains $triggers '-RepetitionInterval 00:05:00')) { $why.Add('no repeat every 5 minutes') }
    if (-not (Test-AnyContains (Get-Call $r 'New-ScheduledTaskPrincipal') '-UserId SYSTEM')) { $why.Add('not run as SYSTEM') }
    if (-not (Test-AnyContains (Get-Call $r 'Register-ScheduledTask') '-TaskName ElytraGuard')) { $why.Add('task ElytraGuard not registered') }
    if (-not (Test-AnyContains (Get-Call $r 'Set-Acl') "$dir\pd\ElytraGuard")) { $why.Add('log folder permissions not set') }
    # Without an owner in the ACL, a user who made the folder first would keep it.
    if (-not (Test-AnyContains (Get-Call $r 'Set-Acl') 'owner=S-1-5-32-544')) { $why.Add("log folder ACL owner is not Administrators: $((Get-Call $r 'Set-Acl') -join ' | ')") }
    foreach ($f in 'elytraguard.ps1', 'status.ps1') { if (-not (Test-Path "$dir\pf\ElytraGuard\$f")) { $why.Add("$f not copied") } }
    $names = @($r.calls | ForEach-Object { $_.Split(' ')[0] })
    $reg = [array]::IndexOf($names, 'Register-ScheduledTask')
    if ($reg -lt 0 -or [array]::IndexOf($names, 'Start-ScheduledTask') -lt $reg) { $why.Add("register/start order: $($names -join ', ')") }
    if ($r.lines -notcontains 'ElytraGuard installed. First run: finished') { $why.Add("report: $($r.lines -join ' | ')") }
    if (-not (Test-AnyContains $r.lines 'First run logged: {"result":"ok"}')) { $why.Add('first log line not shown') }
}

# The Application event log source: registered once, not again when it is there,
# and a failure to register is a warning, not the end of the install. The
# harness only records the calls (in $r.events, apart from $r.calls).
$registerSource = 'New-EventLog -LogName Application -Source ElytraGuard'
foreach ($c in @(
        @{ name = 'registers the event log source once'; scenario = @{}; events = @($registerSource) }
        @{ name = 'leaves an event log source that is there'; scenario = @{ eventSource = 'present' }; events = @() }
        @{ name = 'goes on when the event log source cannot be registered'; scenario = @{ eventError = 'access denied' }; events = @($registerSource)
            warn = 'WARNING: Could not register the event log source ElytraGuard (access denied); warnings and errors will only be in the log file.' }
    )) {
    Test-InstallCase "install: $($c.name)" $true {
        param($dir, $why)
        $r = Invoke-Harness $dir 'install.ps1' @{} $c.scenario
        if ($r.error) { $why.Add("error: $($r.error)") }
        if (($r.events -join ' ; ') -ne ($c.events -join ' ; ')) { $why.Add("event source calls '$($r.events -join ' ; ')', wanted '$($c.events -join ' ; ')'") }
        if ($c['warn'] -and $r.lines -notcontains $c['warn']) { $why.Add("no warning: $($r.lines -join ' | ')") }
        if (-not $c['warn'] -and (Test-AnyContains $r.lines 'WARNING')) { $why.Add("unexpected warning: $($r.lines -join ' | ')") }
        # The install is not cut short: the task is registered and the report is made.
        if (-not (Test-AnyContains (Get-Call $r 'Register-ScheduledTask') '-TaskName ElytraGuard')) { $why.Add('task ElytraGuard not registered') }
        if ($r.lines -notcontains 'ElytraGuard installed. First run: finished') { $why.Add("report: $($r.lines -join ' | ')") }
    }
}

# A log folder that already exists is used only if Administrators or SYSTEM own
# it; one made first by a normal user (or a link) is refused before anything
# is changed. The owner is faked by the harness; a link is a real junction.
foreach ($c in @(
        @{ owner = 'S-1-5-32-544'; ok = $true }, @{ owner = 'S-1-5-18'; ok = $true }
        @{ owner = 'S-1-5-21-1-2-3-1001'; ok = $false }, @{ owner = 'S-1-1-0'; ok = $false }
        # The installing user's own SID: a folder that a non-elevated process of the
        # same user made before the install is refused (see the next case for one
        # made by the install itself).
        @{ owner = $igMe; ok = $false }
    )) {
    Test-InstallCase "install: an existing log folder owned by $($c['owner']) is $(if ($c['ok']) { 'used' } else { 'refused' })" $true {
        param($dir, $why)
        New-Item -ItemType Directory "$dir\pd\ElytraGuard" | Out-Null
        $r = Invoke-Harness $dir 'install.ps1' @{} @{ owner = $c['owner'] }
        if ($c['ok']) {
            if ($r.error) { $why.Add("error: $($r.error)") }
            if (-not (Test-AnyContains (Get-Call $r 'Set-Acl') 'owner=S-1-5-32-544')) { $why.Add('log folder ACL owner is not Administrators') }
            return
        }
        if (-not $r.error.Contains($c['owner'])) { $why.Add("the error does not name the owner, it says '$($r.error)'") }
        if ($r.calls.Count) { $why.Add("it went on: $($r.calls -join ' | ')") }
        if (Test-Path "$dir\pf\ElytraGuard") { $why.Add('files were copied') }
    }
}
# A folder made by this run (not there at the first check) may be owned by the
# installing user: Windows can make the creator the default owner. The harness's
# Get-Acl names that owner whether or not the folder existed.
Test-InstallCase 'install: a log folder made by the install itself may be owned by the installing user' $true {
    param($dir, $why)
    $r = Invoke-Harness $dir 'install.ps1' @{} @{ owner = $igMe }
    if ($r.error) { $why.Add("error: $($r.error)") }
    if (-not (Test-AnyContains (Get-Call $r 'Set-Acl') 'owner=S-1-5-32-544')) { $why.Add('log folder ACL owner is not Administrators') }
    if ($r.lines -notcontains 'ElytraGuard installed. First run: finished') { $why.Add("report: $($r.lines -join ' | ')") }
}
# A folder that is not there at the first check, but made by a normal user
# before New-Item runs (while the task stops and the files are copied), is
# found by the second check: the harness's Get-Acl names the owner whether or
# not the folder existed, so a non-admin owner here is the folder a user won.
Test-InstallCase 'install: a log folder made by a normal user after the first check is refused before Set-Acl' $true {
    param($dir, $why)
    $r = Invoke-Harness $dir 'install.ps1' @{} @{ owner = 'S-1-5-21-1-2-3-1001' }
    if (-not $r.error.Contains('S-1-5-21-1-2-3-1001')) { $why.Add("the error does not name the owner, it says '$($r.error)'") }
    if (Test-AnyContains $r.calls 'Set-Acl') { $why.Add("Set-Acl was called: $((Get-Call $r 'Set-Acl') -join ' | ')") }
    if (Test-AnyContains $r.calls 'Register-ScheduledTask') { $why.Add('the task was registered') }
}
# A folder that a user of the same SID makes during the stop and the copy, with a
# log file in it, must not pass as "made by this run" (owner = the installing user).
Test-InstallCase 'install: a log folder with a file in it made during the copy says the install stopped halfway' $true {
    param($dir, $why)
    $r = Invoke-Harness $dir 'install.ps1' @{} @{ owner = $igMe; fileAfterCopy = $true }
    if (-not $r.error.Contains('halfway')) { $why.Add("the error does not say the install stopped halfway, it says '$($r.error)'") }
    if (Test-AnyContains $r.calls 'Set-Acl') { $why.Add('Set-Acl was called') }
    if (Test-AnyContains $r.calls 'Register-ScheduledTask') { $why.Add('the task was registered') }
}
Test-InstallCase 'install: a log folder that is a link is refused' $true {
    param($dir, $why)
    New-Item -ItemType Directory "$dir\elsewhere" | Out-Null
    New-Item -ItemType Junction -Path "$dir\pd\ElytraGuard" -Target "$dir\elsewhere" | Out-Null
    try { $r = Invoke-Harness $dir 'install.ps1' }
    # Delete only the link (not recursive), so nothing behind it is touched.
    finally { [IO.Directory]::Delete("$dir\pd\ElytraGuard") }
    if (-not $r.error.Contains('reparse point')) { $why.Add("the error does not say it is a link, it says '$($r.error)'") }
    if ($r.calls.Count) { $why.Add("it went on: $($r.calls -join ' | ')") }
    if (Test-Path "$dir\pf\ElytraGuard") { $why.Add('files were copied') }
}
# A link that appears only after the first check (during the copy) is found by
# the second check, when the old task has been stopped and the new files are
# already in place. The message must say so, not "Refusing to install".
Test-InstallCase 'install: a log folder that becomes a link after the copy says the install stopped halfway' $true {
    param($dir, $why)
    New-Item -ItemType Directory "$dir\elsewhere" | Out-Null
    try { $r = Invoke-Harness $dir 'install.ps1' @{} @{ linkAfterCopy = "$dir\elsewhere" } }
    finally { if (Test-Path "$dir\pd\ElytraGuard") { [IO.Directory]::Delete("$dir\pd\ElytraGuard") } }
    if (-not $r.error.Contains('halfway')) { $why.Add("the error does not say the install stopped halfway, it says '$($r.error)'") }
    if ($r.error.StartsWith('Refusing to install')) { $why.Add("the error claims nothing was changed: '$($r.error)'") }
    if (-not $r.error.Contains("$dir\pf\ElytraGuard")) { $why.Add("the error does not name where the new files are: '$($r.error)'") }
    if (-not $r.error.Contains('reparse point')) { $why.Add("the error does not say it is a link, it says '$($r.error)'") }
    if (-not (Test-Path "$dir\pf\ElytraGuard\elytraguard.ps1")) { $why.Add('the files were not copied, so the test did not reach the second check') }
    if (Test-AnyContains $r.calls 'Set-Acl') { $why.Add('Set-Acl was called') }
    if (Test-AnyContains $r.calls 'Register-ScheduledTask') { $why.Add('the task was registered') }
}

# The limits of -IntervalMinutes (1 to 60) and -GraceMinutes (1 to 120).
foreach ($pair in @(@(1, 1), @(60, 120))) {
    Test-InstallCase "install: -IntervalMinutes $($pair[0]) -GraceMinutes $($pair[1]) is accepted" $true {
        param($dir, $why)
        $r = Invoke-Harness $dir 'install.ps1' @{ IntervalMinutes = $pair[0]; GraceMinutes = $pair[1] }
        if ($r.error) { $why.Add("error: $($r.error)") }
        if (-not (Test-AnyContains (Get-Call $r 'New-ScheduledTaskAction') "-GraceMinutes $($pair[1]) -IntervalMinutes $($pair[0])")) { $why.Add('action has other minutes') }
        $every = [timespan]::FromMinutes($pair[0]).ToString()
        if (-not (Test-AnyContains (Get-Call $r 'New-ScheduledTaskTrigger') "-RepetitionInterval $every")) { $why.Add("no repeat every $every") }
    }
}
# A refused value stops before anything is copied or registered. These run
# without admin rights too, as the check comes before the script body.
foreach ($bad in @(@{ IntervalMinutes = 0 }, @{ IntervalMinutes = 61 }, @{ GraceMinutes = 0 }, @{ GraceMinutes = 121 }, @{ IntervalMinutes = 'abc' })) {
    $arg = @($bad.Keys)[0]
    Test-InstallCase "install: -$arg $($bad[$arg]) is refused" $false {
        param($dir, $why)
        $r = Invoke-Harness $dir 'install.ps1' $bad
        if (-not $r.error.Contains($arg)) { $why.Add("the error does not name $arg, it says '$($r.error)'") }
        if ($r.calls.Count) { $why.Add("it went on: $($r.calls -join ' | ')") }
        if (Test-Path "$dir\pf\ElytraGuard") { $why.Add('files were copied') }
    }
}

# The old run is still going: the report says no first run was started and does not
# call it a first run that is going, nor show a log line as the first run's.
function Test-HeldReport($r, $why) {
    $head = 'ElytraGuard installed. First run: not started (the previous run is still running and did not stop)'
    $tail = 'The previous run is still going and no new first run was started; the new version is used from the next run after it ends.'
    foreach ($line in @($head, $tail)) { if ($r.lines -notcontains $line) { $why.Add("missing '$line'; got: $($r.lines -join ' | ')") } }
    if (Test-AnyContains $r.lines 'First run: still running') { $why.Add('said the first run is still running') }
    if (Test-AnyContains $r.lines 'First run logged') { $why.Add('showed a log line as the first run') }
    if (Test-AnyContains $r.lines 'without writing to the log') { $why.Add('blamed the first run for not logging') }
}
# A guard that is running (it waits for the game, up to a day) must be stopped
# before the files are copied and the task is registered again, or the new
# install changes nothing: -MultipleInstances IgnoreNew makes a start a no-op.
$stopStuck = 'WARNING: The ElytraGuard task did not stop within 30 seconds; installing anyway.'
$stopFailed = 'WARNING: Could not stop the ElytraGuard task (access denied); installing anyway.'
$reinstall = @(
    @{ name = 'a running task is stopped before the copy and the registration'; task = 'running'; stop = $true }
    @{ name = 'an idle task is not stopped'; task = 'ready'; stop = $false }
    @{ name = 'no task, nothing to stop'; task = 'absent'; stop = $false }
    # The old run still goes, so Start-ScheduledTask (IgnoreNew) starts nothing: the
    # report must say so, not that a first run is going (its result is 267009).
    @{ name = 'a task that will not stop: warns after 30 seconds and goes on'; task = 'stuck'; stop = $true; warn = $stopStuck; held = $true }
    @{ name = 'a stop that fails and the run still goes: warns and goes on'; task = 'running'; stop = $true; warn = $stopFailed; stopError = 'access denied'; held = $true }
    @{ name = 'a stop that fails but the run had ended: reports a normal first run'; task = 'running'; stop = $true; warn = $stopFailed; stopError = 'access denied'; stopEnds = $true }
)
foreach ($c in $reinstall) {
    Test-InstallCase "install: $($c.name)" $true {
        param($dir, $why)
        $scenario = @{ task = $c.task }
        if ($c['stopError']) { $scenario['stopError'] = $c['stopError'] }
        if ($c['stopEnds']) { $scenario['stopEnds'] = $true }
        if ($c['held']) { $scenario['taskResult'] = 267009 }
        $r = Invoke-Harness $dir 'install.ps1' @{} $scenario
        if ($r.error) { $why.Add("error: $($r.error)") }
        $names = @($r.calls | ForEach-Object { $_.Split(' ')[0] })
        $stopAt = [array]::IndexOf($names, 'Stop-ScheduledTask')
        if ($c.stop) {
            if ($stopAt -lt 0) { $why.Add("no Stop-ScheduledTask: $($names -join ', ')") }
            elseif (-not (Test-AnyContains (Get-Call $r 'Stop-ScheduledTask') '-TaskName ElytraGuard')) { $why.Add('the stop does not name the task') }
            # The first copy and the registration both come after the stop.
            foreach ($later in 'Copy-Item', 'Register-ScheduledTask', 'Start-ScheduledTask') {
                $at = [array]::IndexOf($names, $later)
                if ($at -lt 0) { $why.Add("no $later after the stop") }
                elseif ($stopAt -ge 0 -and $at -lt $stopAt) { $why.Add("$later came before the stop: $($names -join ', ')") }
            }
        }
        elseif ($stopAt -ge 0) { $why.Add("it stopped a task that was not running: $($names -join ', ')") }
        # The install goes on whatever the stop did: the files and the report.
        if ($c['held']) { Test-HeldReport $r $why }
        elseif ($r.lines -notcontains 'ElytraGuard installed. First run: finished') { $why.Add("report: $($r.lines -join ' | ')") }
        elseif (Test-AnyContains $r.lines 'previous run') { $why.Add("blamed a previous run: $($r.lines -join ' | ')") }
        if (-not (Test-Path "$dir\pf\ElytraGuard\elytraguard.ps1")) { $why.Add('elytraguard.ps1 not copied') }
        if ($c['warn']) { if ($r.lines -notcontains $c['warn']) { $why.Add("no warning '$($c['warn'])': $($r.lines -join ' | ')") } }
        elseif (Test-AnyContains $r.lines 'WARNING') { $why.Add("unexpected warning: $($r.lines -join ' | ')") }
        # The wait is on the fake clock: the whole 30 s for a task that will not
        # stop (its first run logs at once, so a second or so more), less for one
        # that stops, none when nothing runs or the stop itself failed.
        if ($c.task -eq 'stuck') { if ($r.clock -lt 30 -or $r.clock -ge 40) { $why.Add("the clock moved $($r.clock) s, expected about 30") } }
        elseif ($r.clock -ge 30) { $why.Add("the clock moved $($r.clock) s, expected under 30") }
    }
}

# What install says about the first run, also on a reinstall over an old log.
# What it says when no line came in 60 seconds depends on how the run stands:
# a finished run will not write one later, a run that is going or not started may.
$noLogRunning = 'The first run is still running and has not written to the log after 60 seconds; the status may show an older check until it does.'
$noLogFinished = 'The first run finished without writing to the log; the status may show an older check until the next run (every 5 minutes).'
$noLogNotStarted = 'The first run has not started after 60 seconds, so it has not written to the log; the status may show an older check until it does.'
$noLogExited = 'The first run exited with code 1 without writing to the log; the status may show an older check until the next run (every 5 minutes).'
$noLogSigned = 'The first run exited with code 2147750687 without writing to the log; the status may show an older check until the next run (every 5 minutes).'
$firstRun = @(
    @{ name = 'still running while WARDOGS is open'; result = 267009; log = '{"result":"game_running"}'
        want = @('ElytraGuard installed. First run: still running (it keeps running while WARDOGS is open)') }
    @{ name = 'still running'; result = 267009; log = '{"result":"ok"}'; want = @('ElytraGuard installed. First run: still running') }
    @{ name = 'not started yet'; result = 267011; log = '{"result":"ok"}'; want = @('ElytraGuard installed. First run: not started yet') }
    @{ name = 'exited with an error'; result = 1; log = '{"result":"ok"}'; want = @('ElytraGuard installed. First run: exited with code 1') }
    @{ name = 'never logs'; result = 0; log = ''; want = @('ElytraGuard installed. First run: finished', $noLogFinished) }
    @{ name = 'never logs, still running'; result = 267009; log = ''
        want = @('ElytraGuard installed. First run: still running', $noLogRunning) }
    @{ name = 'never logs, not started'; result = 267011; log = ''
        want = @('ElytraGuard installed. First run: not started yet', $noLogNotStarted) }
    @{ name = 'never logs, exited with an error'; result = 1; log = ''
        want = @('ElytraGuard installed. First run: exited with code 1', $noLogExited) }
    # Some hosts hand the result over signed: -2147216609 is 2147750687.
    @{ name = 'signed result'; result = -2147216609; log = '{"result":"ok"}'
        want = @('ElytraGuard installed. First run: exited with code 2147750687') }
    @{ name = 'signed result, never logs'; result = -2147216609; log = ''
        want = @('ElytraGuard installed. First run: exited with code 2147750687', $noLogSigned) }
    @{ name = 'logs over an old line'; result = 0; log = 'NEWLINE'; old = 'OLDLINE'
        want = @('ElytraGuard installed. First run: finished', 'First run logged: NEWLINE') }
    @{ name = 'does not log over an old line'; result = 0; log = ''; old = 'OLDLINE'; want = @($noLogFinished) }
    # The task could not be stopped: Windows reports the old run (267009), and the old
    # run may even log in the 60 seconds, neither of which is the first run.
    @{ name = 'previous run would not stop'; task = 'stuck'; result = 267009; log = '{"result":"ok"}'; held = $true }
    @{ name = 'previous run would not stop, nothing logs'; task = 'stuck'; result = 267009; log = ''; held = $true }
)
foreach ($c in $firstRun) {
    Test-InstallCase "install: first run $($c.name)" $true {
        param($dir, $why)
        if ($c['old']) { New-Item -ItemType Directory -Force "$dir\pd\ElytraGuard" | Out-Null; Set-Content "$dir\pd\ElytraGuard\elytraguard.log" $c['old'] }
        $scenario = @{ taskResult = $c.result; logLine = $c.log }
        if ($c['task']) { $scenario['task'] = $c['task'] }
        $r = Invoke-Harness $dir 'install.ps1' @{} $scenario
        if ($r.error) { $why.Add("error: $($r.error)") }
        if ($c['held']) { Test-HeldReport $r $why }
        elseif (Test-AnyContains $r.lines 'previous run') { $why.Add("blamed a previous run: $($r.lines -join ' | ')") }
        foreach ($line in @($c['want'] | Where-Object { $_ })) { if ($r.lines -notcontains $line) { $why.Add("missing '$line'; got: $($r.lines -join ' | ')") } }
        if (-not $c.log -and (Test-AnyContains $r.lines 'First run logged')) { $why.Add('reported an old line as the first run') }
        if (Test-AnyContains $r.lines 'code -') { $why.Add('printed a negative exit code') }
    }
}

# uninstall.ps1: what stops, what is removed, what is kept and what is reported.
function New-InstalledFiles([string]$dir) {
    New-Item -ItemType Directory -Force "$dir\pf\ElytraGuard\bin", "$dir\pd\ElytraGuard" | Out-Null
    foreach ($f in 'pf\ElytraGuard\elytraguard.ps1', 'pf\ElytraGuard\status.ps1', 'pf\ElytraGuard\bin\x.dll',
        'pd\ElytraGuard\elytraguard.log', 'pd\ElytraGuard\elytra-baseline.json') { Set-Content "$dir\$f" 'x' }
    New-Item $igKey -Force | Out-Null
}
$stuck = 'WARNING: The ElytraGuard task did not stop within 30 seconds; removing it anyway.'
$noStop = 'WARNING: Could not stop the ElytraGuard task (access denied); removing it anyway.'
$unCases = @(
    @{ name = 'no task: keeps the logs and the seal'; task = 'absent'; calls = @()
        gone = @('pf\ElytraGuard'); kept = @('pd\ElytraGuard\elytraguard.log', 'pd\ElytraGuard\elytra-baseline.json'); key = $true }
    @{ name = 'running task is stopped, then removed'; task = 'running'; calls = @('Stop-ScheduledTask', 'Unregister-ScheduledTask')
        gone = @('pf\ElytraGuard'); kept = @('pd\ElytraGuard\elytraguard.log'); key = $true }
    @{ name = 'idle task is removed'; task = 'ready'; calls = @('Unregister-ScheduledTask')
        gone = @('pf\ElytraGuard'); kept = @('pd\ElytraGuard\elytraguard.log'); key = $true }
    @{ name = 'task that will not stop: warns after 30 seconds, removes anyway'; task = 'stuck'; warn = $stuck; wait = $true
        calls = @('Stop-ScheduledTask', 'Unregister-ScheduledTask'); gone = @('pf\ElytraGuard'); kept = @(); key = $true }
    @{ name = 'a stop that fails: says so, does not wait, removes anyway'; task = 'running'; warn = $noStop; stopError = 'access denied'
        calls = @('Stop-ScheduledTask', 'Unregister-ScheduledTask'); gone = @('pf\ElytraGuard'); kept = @(); key = $true }
    @{ name = '-RemoveLogs removes the logs and the seal too'; task = 'absent'; params = @{ RemoveLogs = $true }; calls = @()
        gone = @('pf\ElytraGuard', 'pd\ElytraGuard'); kept = @(); key = $false }
)
foreach ($c in $unCases) {
    Test-InstallCase "uninstall: $($c.name)" $true {
        param($dir, $why)
        New-InstalledFiles $dir
        $params = if ($c['params']) { $c['params'] } else { @{} }
        $scenario = @{ task = $c.task }
        if ($c['stopError']) { $scenario['stopError'] = $c['stopError'] }
        $r = Invoke-Harness $dir 'uninstall.ps1' $params $scenario
        if ($r.error) { $why.Add("error: $($r.error)") }
        $names = @($r.calls | ForEach-Object { $_.Split(' ')[0] })
        if (($names -join ',') -ne ($c.calls -join ',')) { $why.Add("calls '$($names -join ',')', wanted '$($c.calls -join ',')'") }
        if ($r.lines -notcontains 'ElytraGuard removed.') { $why.Add("report: $($r.lines -join ' | ')") }
        if ($c['warn'] -and $r.lines -notcontains $c['warn']) { $why.Add("no warning: $($r.lines -join ' | ')") }
        if (-not $c['warn'] -and (Test-AnyContains $r.lines 'WARNING')) { $why.Add('unexpected warning') }
        if ($c['warn'] -ne $stuck -and (Test-AnyContains $r.lines 'did not stop')) { $why.Add('said the task did not stop within 30 seconds') }
        # The wait is on the fake clock: 30 s for a task that will not stop (the
        # deadline, in 0.5 s steps), less for one that stops or whose stop fails,
        # none without a task.
        if ($c['wait']) { if ($r.clock -lt 30 -or $r.clock -ge 31) { $why.Add("the clock moved $($r.clock) s, expected 30") } }
        elseif ($r.clock -ge 30) { $why.Add("the clock moved $($r.clock) s, expected under 30") }
        foreach ($f in $c.gone) { if (Test-Path "$dir\$f") { $why.Add("$f still there") } }
        foreach ($f in $c.kept) { if (-not (Test-Path "$dir\$f")) { $why.Add("$f was removed") } }
        if ((Test-Path $igKey) -ne $c.key) { $why.Add("registry key present: $(Test-Path $igKey)") }
    }
}

# An unregister that fails is a problem reported at the end, not the end of the
# script: the Program Files folder, the event log source and (with -RemoveLogs)
# the logs and the seal are still removed.
Test-InstallCase 'uninstall: a task that cannot be unregistered is reported, the rest is still removed' $true {
    param($dir, $why)
    New-InstalledFiles $dir
    $r = Invoke-Harness $dir 'uninstall.ps1' @{ RemoveLogs = $true } @{ task = 'ready'; unregisterError = 'access denied'; eventSource = 'present' }
    if (($r.calls | ForEach-Object { $_.Split(' ')[0] }) -join ',' -ne 'Unregister-ScheduledTask') { $why.Add("calls '$($r.calls -join ' ; ')'") }
    if (-not $r.error.Contains('Could not remove the ElytraGuard task (access denied).')) { $why.Add("the error does not name the failure: '$($r.error)'") }
    if (-not $r.error.EndsWith('ElytraGuard was not fully removed.')) { $why.Add("error '$($r.error)'") }
    if ($r.lines -contains 'ElytraGuard removed.') { $why.Add('said removed') }
    if (Test-Path "$dir\pf\ElytraGuard") { $why.Add('the program folder is still there') }
    if (Test-Path "$dir\pd\ElytraGuard") { $why.Add('the log folder is still there') }
    if (Test-Path $igKey) { $why.Add('the seal is still there') }
    if (-not (Test-AnyContains $r.events 'Remove-EventLog')) { $why.Add('the event log source was not removed') }
}

# A task lookup that fails for another reason than "no such task" (the Task
# Scheduler service is down, access is denied, the cmdlet is missing) says
# nothing about whether the task is there: the script must not report "removed"
# for a task it never stopped or unregistered, and names what went wrong. The
# rest is still removed. "No such task" is told by the error's category and id,
# never by its text (the first case's text says "not found" and still counts as
# a failure; the second case's text is not English).
foreach ($c in @(
        @{ name = 'a task lookup that fails (service down) is not "removed"'; taskError = 'The Task Scheduler service is not found or not running.'; problem = 'The Task Scheduler service is not found or not running.' }
        @{ name = 'a task lookup that is denied is not "removed"'; taskError = 'Tilgang nektet (0x80070005).'; problem = 'Tilgang nektet (0x80070005).' }
        @{ name = 'a missing Get-ScheduledTask cmdlet is not "no such task"'; taskError = 'nocmdlet'; problem = 'ElytraGuard-No-Such-Command' }
        @{ name = 'a code fault whose id ends in NotFound (NamedParameterNotFound) is not "no such task"'; taskError = 'badparam'; problem = "A parameter cannot be found that matches parameter name 'Bogus'." }
        @{ name = 'no such task (by its error category, not its text) is still "removed"'; taskError = 'notfound'; problem = '' }
    )) {
    Test-InstallCase "uninstall: $($c.name)" $true {
        param($dir, $why)
        New-InstalledFiles $dir
        $r = Invoke-Harness $dir 'uninstall.ps1' @{} @{ task = 'ready'; taskError = $c.taskError }
        if ($r.calls.Count) { $why.Add("calls '$($r.calls -join ' ; ')', wanted none") }
        if ($c.problem) {
            if ($r.lines -contains 'ElytraGuard removed.') { $why.Add('said removed') }
            if (-not $r.error.Contains($c.problem)) { $why.Add("the error does not name the failure: '$($r.error)'") }
            if (-not $r.error.Contains('Could not read the ElytraGuard task')) { $why.Add("the error does not say what was not done: '$($r.error)'") }
            if (-not $r.error.EndsWith('ElytraGuard was not fully removed.')) { $why.Add("error '$($r.error)'") }
        }
        else {
            if ($r.error) { $why.Add("error: $($r.error)") }
            if ($r.lines -notcontains 'ElytraGuard removed.') { $why.Add("report: $($r.lines -join ' | ')") }
        }
        # The other paths are tried whatever happened to the task.
        if (Test-Path "$dir\pf\ElytraGuard") { $why.Add('the program folder is still there') }
    }
}

# The Application event log source goes with the install, also without
# -RemoveLogs (it is a registration, not a log); not there is fine, and a failure
# is reported like the other failed removals, after the rest has been removed.
foreach ($c in @(
        @{ name = 'removes the event log source'; scenario = @{ eventSource = 'present' }; events = @('Remove-EventLog -Source ElytraGuard') }
        @{ name = 'an event log source that is not there is fine'; scenario = @{}; events = @() }
        @{ name = 'a failed event log source removal is reported'; scenario = @{ eventSource = 'present'; eventError = 'access denied' }
            events = @('Remove-EventLog -Source ElytraGuard'); error = 'Could not remove the event log source ElytraGuard (access denied). ElytraGuard was not fully removed.' }
    )) {
    Test-InstallCase "uninstall: $($c.name)" $true {
        param($dir, $why)
        New-InstalledFiles $dir
        $r = Invoke-Harness $dir 'uninstall.ps1' @{} $c.scenario
        if (($r.events -join ' ; ') -ne ($c.events -join ' ; ')) { $why.Add("event source calls '$($r.events -join ' ; ')', wanted '$($c.events -join ' ; ')'") }
        if ($c['error']) {
            if ($r.error -ne $c['error']) { $why.Add("error '$($r.error)'") }
            if ($r.lines -contains 'ElytraGuard removed.') { $why.Add('said removed') }
        }
        elseif ($r.error) { $why.Add("error: $($r.error)") }
        # The rest is removed whatever happens to the source.
        if (Test-Path "$dir\pf\ElytraGuard") { $why.Add('the program folder is still there') }
    }
}

# A link inside the log folder is removed as the link: what it points to is not
# followed, emptied or deleted (Windows PowerShell 5.1 recurses into junctions).
Test-InstallCase 'uninstall: -RemoveLogs removes a link as the link, not what it points to' $true {
    param($dir, $why)
    New-InstalledFiles $dir
    New-Item -ItemType Directory "$dir\victim\deep" | Out-Null
    foreach ($f in 'victim\keep.txt', 'victim\deep\keep.txt') { Set-Content "$dir\$f" 'x' }
    New-Item -ItemType Junction -Path "$dir\pd\ElytraGuard\link" -Target "$dir\victim" | Out-Null
    try { $r = Invoke-Harness $dir 'uninstall.ps1' @{ RemoveLogs = $true } }
    # Delete only the link (not recursive), so nothing behind it is touched.
    finally { if (Test-Path "$dir\pd\ElytraGuard\link") { [IO.Directory]::Delete("$dir\pd\ElytraGuard\link") } }
    if ($r.error) { $why.Add("error: $($r.error)") }
    foreach ($f in 'victim\keep.txt', 'victim\deep\keep.txt') { if (-not (Test-Path "$dir\$f")) { $why.Add("$f behind the link was removed") } }
    if (Test-Path "$dir\pd\ElytraGuard") { $why.Add('the log folder is still there') }
}

# The log folder itself is a link: it is removed as the link (uninstall.ps1:83-88),
# not followed. Without that, Get-ChildItem would list the target and -RemoveLogs
# would delete its content.
Test-InstallCase 'uninstall: -RemoveLogs on a log folder that is itself a link leaves the target' $true {
    param($dir, $why)
    New-InstalledFiles $dir
    [IO.Directory]::Delete("$dir\pd\ElytraGuard", $true)
    New-Item -ItemType Directory "$dir\victim\deep" | Out-Null
    foreach ($f in 'victim\keep.txt', 'victim\deep\keep.txt') { Set-Content "$dir\$f" 'x' }
    New-Item -ItemType Junction -Path "$dir\pd\ElytraGuard" -Target "$dir\victim" | Out-Null
    try {
        $r = Invoke-Harness $dir 'uninstall.ps1' @{ RemoveLogs = $true }
        $linkLeft = Test-Path "$dir\pd\ElytraGuard"
    }
    # Delete only the link (not recursive), so nothing behind it is touched.
    finally { if (Test-Path "$dir\pd\ElytraGuard") { [IO.Directory]::Delete("$dir\pd\ElytraGuard") } }
    if ($r.error) { $why.Add("error: $($r.error)") }
    foreach ($f in 'victim\keep.txt', 'victim\deep\keep.txt') { if (-not (Test-Path "$dir\$f")) { $why.Add("$f behind the link was removed") } }
    if ($linkLeft) { $why.Add('the link itself is still there') }
}

# A file held open (share mode None) cannot be deleted.
$lockCases = @(
    @{ name = "Setup's own unins file in the root is not a failure"; lock = 'unins000.dat'; error = '' }
    @{ name = 'another locked file fails, but logs and seal still go with -RemoveLogs'; lock = 'elytraguard.ps1'
        error = '1 file(s) stayed, e.g. elytraguard.ps1). ElytraGuard was not fully removed.'; params = @{ RemoveLogs = $true } }
    @{ name = 'a locked unins file in a subfolder is a failure'; lock = 'bin\unins000.dat'
        error = '1 file(s) stayed, e.g. unins000.dat). ElytraGuard was not fully removed.' }
)
foreach ($c in $lockCases) {
    Test-InstallCase "uninstall: $($c.name)" $true {
        param($dir, $why)
        New-InstalledFiles $dir
        $held = [IO.File]::Open("$dir\pf\ElytraGuard\$($c.lock)", 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            $params = if ($c['params']) { $c['params'] } else { @{} }
            $r = Invoke-Harness $dir 'uninstall.ps1' $params
        }
        finally { $held.Dispose() }
        if ($c['error']) { if (-not $r.error.EndsWith($c['error'])) { $why.Add("error '$($r.error)'") } }
        elseif ($r.error) { $why.Add("error: $($r.error)") }
        if ($c['error'] -and $r.lines -contains 'ElytraGuard removed.') { $why.Add('said removed') }
        if (-not (Test-Path "$dir\pf\ElytraGuard\$($c.lock)")) { $why.Add('the locked file is gone') }
        foreach ($f in 'elytraguard.ps1', 'status.ps1', 'bin\x.dll') {
            if ($f -ne $c.lock -and (Test-Path "$dir\pf\ElytraGuard\$f")) { $why.Add("$f stayed too") }
        }
        if ($c['params'] -and ((Test-Path "$dir\pd\ElytraGuard") -or (Test-Path $igKey))) { $why.Add('logs or seal left behind') }
    }
}
Remove-Item $igKey -Recurse -ErrorAction SilentlyContinue

if ($failed) { exit 1 }
