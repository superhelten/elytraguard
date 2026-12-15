<#
.SYNOPSIS
    Stops the Elytra anti-cheat service when WARDOGS is not running.

.DESCRIPTION
    WARDOGS installs the Elytra anti-cheat as a demand-start Windows service
    (Elytra.Service) running as LocalSystem. The game starts it on launch, but
    it can keep running after the game has closed. ElytraGuard stops it again
    once no process from the WARDOGS install folder is running.

    Meant to run as SYSTEM from the scheduled task that install.ps1 creates.
    Every run appends one JSON line to the log, so a missing or failing guard
    can be noticed (see README).

    A run that finds the game open stays until the game closes, then stops
    Elytra in under a minute instead of at the next scheduled run. While
    it waits it logs a line every HeartbeatMinutes, as the task would.

    Safety rules, in order:
      - never stop the service while any process from the game folder, or a
        known game process name, is running;
      - leave a freshly started service alone for GraceMinutes, so a game that
        is still starting up is not cut off, unless this run has just seen
        the game open and close;
      - if the service start time can't be read, treat it as fresh.

.PARAMETER GraceMinutes
    Minimum service uptime before it may be stopped.

.PARAMETER LogPath
    JSON-lines log. Rotated to <name>.1 at 1 MB.

.PARAMETER DryRun
    Log what would happen without stopping anything.

.PARAMETER ServiceName
    The Elytra service. If no service has this name, one running from an
    Elytra folder is used instead.

.PARAMETER SettleSeconds
    How long the game must stay closed before the guard acts, so the switch
    from launcher to game client isn't taken for the game closing.

.PARAMETER HeartbeatMinutes
    While waiting for the game to close, log a line this often.

.PARAMETER IntervalMinutes
    How often the scheduled task starts the guard (install.ps1 passes its own
    -IntervalMinutes). It is only written to the log, so status.ps1 knows how
    long a silence is normal. It changes nothing about what the guard does.

.PARAMETER BaselinePath
    The record of how Elytra is set up: its service settings, its program
    files and anything else it installed. Each run compares against it; see
    README, "Watching Elytra for changes".

.PARAMETER StateKey
    Registry key holding the baseline's SHA-256, written each time the guard
    saves the baseline. A baseline that is missing or doesn't match it is a
    warning rather than a fresh start.

.PARAMETER GameDir
    The WARDOGS install folder. Found through Steam when left out; the tests
    set it so they don't depend on the game being installed.

.PARAMETER AcceptElytraChanges
    Record Elytra's current setup as the new baseline, then exit. Run this as
    admin after checking a change the guard warned about.
#>
[CmdletBinding()]
param(
    [int]$GraceMinutes = 10,
    [string]$LogPath = (Join-Path $env:ProgramData 'ElytraGuard\elytraguard.log'),
    [switch]$DryRun,
    [string]$ServiceName = 'Elytra.Service',
    [int]$SettleSeconds = 45,
    [double]$HeartbeatMinutes = 5,
    [ValidateRange(1, 60)][int]$IntervalMinutes = 5,
    [string]$BaselinePath = (Join-Path $env:ProgramData 'ElytraGuard\elytra-baseline.json'),
    [string]$StateKey = 'HKLM:\SOFTWARE\ElytraGuard',
    [string]$GameDir,
    [switch]$AcceptElytraChanges
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
# What accepting removed of the old record of an Elytra that is gone: 'file',
# 'seal' or both. Update-Footprint sets it for Invoke-Guard's message.
$script:RemovedRecord = @()

$WardogsAppId = '1867240'
$KnownGameProcesses = @('WardogsLauncher-Shipping', 'WardogsClient-Win64-Shipping')
$GuardEventSource = 'ElytraGuard'

# The ACL for a folder the guard makes itself: SYSTEM and Administrators write,
# Users read, nothing inherited. The ProgramData ACL it would get otherwise lets
# Users write there, and a program of theirs could then rewrite the log, or the
# baseline whose seal is checked in the registry. Users keep read access so
# status.ps1 and a log shipper running as the user can read the log. Built as
# install.ps1 builds the log folder's ACL.
function New-GuardFolderAcl {
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = 'ContainerInherit, ObjectInherit'
    foreach ($rule in @(
            @('S-1-5-18', 'FullControl'),       # SYSTEM
            @('S-1-5-32-544', 'FullControl'),   # Administrators
            @('S-1-5-32-545', 'ReadAndExecute') # Users
        )) {
        $who = New-Object System.Security.Principal.SecurityIdentifier($rule[0])
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($who, $rule[1], $inherit, 'None', 'Allow')))
    }
    $acl
}

# True when the path is a junction or symlink (a reparse point), as install.ps1
# and uninstall.ps1 test it. Writing through one would put the log or baseline
# in a folder SYSTEM did not choose.
function Test-GuardLink {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    [bool]($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

# Makes a folder the guard needs (log, baseline) and locks it down. A folder
# that is already there is left as it is: the guard never resets the rights
# of a folder it did not make. A link is refused: it throws.
function New-GuardFolder {
    param([string]$Path, [hashtable]$Entry)
    if (Test-GuardLink $Path) { throw "$Path is a link (reparse point), not a plain folder; the guard does not write through it." }
    if (Test-Path -LiteralPath $Path) { return }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    # A user may have made a link there since the check above; Set-Acl would follow it.
    if (Test-GuardLink $Path) { throw "$Path is a link (reparse point), not a plain folder; the guard does not write through it." }
    # A folder that could not be locked down (the owner can only be set from an
    # elevated process) must not stop the guard: the log line and the stop
    # matter more. It keeps the inherited rights and says so: in the log line
    # when there is one (the task runs as SYSTEM, where a console warning is
    # never seen), and as a console warning too.
    try { Set-Acl -LiteralPath $Path -AclObject (New-GuardFolderAcl) }
    catch {
        $text = "Could not lock down ${Path}: $($_.Exception.Message)"
        Write-Warning $text
        if ($null -ne $Entry) {
            Add-Message $Entry $text
            # An error stays an error; anything milder becomes a warning.
            if ($Entry['level'] -ne 'error') { $Entry['level'] = 'warn' }
        }
    }
}

# Warnings and errors also go to the Application event log (source ElytraGuard,
# registered by install.ps1), where someone who never opens the log file sees
# them. Never throws, and changes nothing else: the event log being missing,
# full or closed to us must not fail a run or move when it stops Elytra. Not
# written in a dry run, so a rehearsal leaves no events.
function Test-GuardEventSource { [Diagnostics.EventLog]::SourceExists($GuardEventSource) }
function Write-GuardEventEntry {
    param([string]$Type, [int]$Id, [string]$Message)
    [Diagnostics.EventLog]::WriteEntry($GuardEventSource, $Message, [Diagnostics.EventLogEntryType]$Type, $Id)
}
function Write-GuardEvent {
    param([hashtable]$Entry, [string]$Skipped)
    try {
        if ($DryRun -or $null -eq $Entry -or -not $Entry.ContainsKey('level')) { return }
        # One fixed id per level, so an alert can match on it. A skipped file log
        # (Write-GuardLogFile says why) is at least a warning: it leaves no trace
        # otherwise, and the console warning is never seen under SYSTEM.
        $level = "$($Entry['level'])"
        if ($Skipped -and $level -ne 'error') { $level = 'warn' }
        if ($level -eq 'warn') { $type = 'Warning'; $id = 1001 }
        elseif ($level -eq 'error') { $type = 'Error'; $id = 1002 }
        else { return }
        if (-not (Test-GuardEventSource)) { return }
        $text = if ($Entry.ContainsKey('result')) { "$($Entry['result'])" } else { '' }
        if ($Entry.ContainsKey('message') -and $Entry['message']) { $text = "${text}: $($Entry['message'])" }
        # The reason is the point of the event, so it is the message that gets cut.
        $tail = if ($Skipped) { "; $Skipped" } else { '' }
        if ($text.Length + $tail.Length -gt 2000) { $text = $text.Substring(0, [math]::Max(0, 2000 - $tail.Length)) }
        $text += $tail
        Write-GuardEventEntry $type $id $text
    }
    catch { }
}

# The event is tried whatever happens to the file log: a log folder that is a
# link, or a write that fails, is when someone most needs to hear of it. When
# the file log is skipped, the event says so.
function Write-GuardLog {
    param([hashtable]$Entry)
    $skipped = $null
    try { $skipped = Write-GuardLogFile $Entry }
    finally { Write-GuardEvent $Entry $skipped }
}

# Returns why the log was skipped (a link), or nothing when it was written.
function Write-GuardLogFile {
    param([hashtable]$Entry)
    # Skip, never throw: a throw here would change when the guard stops Elytra.
    if (Test-GuardLink (Split-Path $LogPath)) {
        Write-Warning "Log not written: $(Split-Path $LogPath) is a link (reparse point), not a plain folder."
        return "log not written: $(Split-Path $LogPath) is a link"
    }
    # New-GuardFolder throws for a link made since the check above: skip then too.
    try { New-GuardFolder (Split-Path $LogPath) $Entry }
    catch {
        # Only the link case skips the log; any other failure throws as before.
        if ($_.Exception.Message -notlike '*is a link (reparse point)*') { throw }
        Write-Warning "Log not written: $($_.Exception.Message)"
        return "log not written: $(Split-Path $LogPath) is a link"
    }
    # The entry is reused for the later lines of one run: a failed rotation is
    # noted on the line it failed on, and on no line after it.
    $Entry.Remove('log_rotate')
    if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
        # A log shipper may hold the file open; rotate next time instead. The line
        # says so, or a log that is held for good grows unseen.
        try { Move-Item -LiteralPath $LogPath -Destination "$LogPath.1" -Force }
        catch { $Entry['log_rotate'] = "failed: $($_.Exception.Message)" }
    }
    $Entry['time'] = (Get-Date).ToUniversalTime().ToString('o')
    $Entry['version'] = '1.2.7'
    # A manual -AcceptElytraChanges run says nothing about how often the task
    # starts the guard (it would log the default), and status.ps1 reads this field.
    if (-not $AcceptElytraChanges) { $Entry['interval_min'] = $IntervalMinutes }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Entry | ConvertTo-Json -Compress) + "`r`n")
    # Share read/write/delete: Add-Content fails while a log shipper (e.g. a
    # Docker bind mount) has the file open.
    $fs = [IO.File]::Open($LogPath, [IO.FileMode]::Append, [IO.FileAccess]::Write,
        [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
}

function Get-SteamLibraries {
    $steam = $null
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        $p = Get-ItemProperty $key -Name InstallPath -ErrorAction SilentlyContinue
        if ($p) { $steam = $p.InstallPath; break }
    }
    if (-not $steam) { $steam = Join-Path ${env:ProgramFiles(x86)} 'Steam' }

    $libs = @($steam)
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw -Encoding UTF8), '"path"\s+"([^"]+)"')) {
            $libs += $m.Groups[1].Value -replace '\\\\', '\'
        }
    }
    $libs | Select-Object -Unique
}

function Get-WardogsDir {
    foreach ($lib in Get-SteamLibraries) {
        $acf = Join-Path $lib "steamapps\appmanifest_$WardogsAppId.acf"
        if (Test-Path -LiteralPath $acf) {
            $m = [regex]::Match((Get-Content -LiteralPath $acf -Raw -Encoding UTF8), '"installdir"\s+"([^"]+)"')
            if ($m.Success) {
                $dir = Join-Path $lib ("steamapps\common\" + $m.Groups[1].Value)
                if (Test-Path -LiteralPath $dir) { return $dir }
            }
        }
    }
    $null
}

function Get-ElytraService {
    # By name first; by binary path in case a future version renames the service.
    $all = Get-CimInstance Win32_Service
    $svc = $all | Where-Object { $_.Name -eq $ServiceName } | Select-Object -First 1
    if (-not $svc) {
        $svc = $all | Where-Object { $_.PathName -match '\\Elytra\\[^\\]*\.exe' } | Select-Object -First 1
    }
    $svc
}

function Add-Message {
    param([hashtable]$Entry, [string]$Text)
    # StrictMode throws on $Entry.message while the key is missing.
    if ($Entry.ContainsKey('message')) { $Entry['message'] += "; $Text" } else { $Entry['message'] = $Text }
}

# A property of a baseline read from JSON, or $null. StrictMode throws on a
# missing property, and an older baseline may lack a newer field.
function Get-Field {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $null }
}

function Get-List {
    param($Object, [string]$Name)
    @(Get-Field $Object $Name | Where-Object { $null -ne $_ })
}

# Who signed a file: the certificate's name, its thumbprint and the
# thumbprints of its chain up to the root. All empty unless Windows finds the
# signature valid: intact, and chained to a root it trusts. A tampered file
# still carries its certificate but fails that check.
function Get-Signer {
    param([string]$Path)
    $none = [pscustomobject]@{ signer = ''; thumbprint = ''; chain = '' }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) { return $none }
    $cert = $sig.SignerCertificate
    $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
    # Revocation lists would mean going online; validity is already Windows' verdict.
    $chain.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    [void]$chain.Build($cert)
    [pscustomobject]@{
        signer     = $cert.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
        thumbprint = $cert.Thumbprint
        chain      = @($chain.ChainElements | ForEach-Object { $_.Certificate.Thumbprint }) -join '>'
    }
}

function Get-BinaryPath {
    param([string]$PathName)
    if ($PathName -match '^"([^"]+)"') { return $Matches[1] }
    if ($PathName -match '^(.+?\.(exe|sys))(\s|$)') { return $Matches[1] }
    $PathName
}

# Elytra's setup as it is now. Files whose hash is in $Previous keep their
# recorded signer, so only new or changed files are checked for signatures.
function Get-ElytraFootprint {
    param($Service, $Previous)
    $bin = Get-BinaryPath $Service.PathName
    $dir = Split-Path $bin
    $prefix = $dir.TrimEnd('\') + '\'
    $inWindows = $prefix.StartsWith($env:SystemRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $prefix.Length -le 3

    $sd = & sc.exe sdshow $Service.Name
    $dacl = if ($LASTEXITCODE -eq 0) { (@($sd) | Where-Object { "$_".Trim() }) -join '' } else { '' }
    $recovery = ''
    $depends = ''
    # No such key is an empty answer; a key that cannot be read is an error. A
    # footprint that quietly lacked its recovery actions would look like a change
    # (and, once recorded, hide one). A throw is caught around Update-Footprint.
    $reg = $null
    try { $reg = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$($Service.Name)" -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { }
    catch { throw "could not read the service's registry key: $($_.Exception.Message)" }
    if (Get-Field $reg 'FailureActions') { $recovery = [Convert]::ToBase64String($reg.FailureActions) }
    if (Get-Field $reg 'DependOnService') { $depends = @($reg.DependOnService) -join ',' }

    # Program files only. Content\ holds data packages that change all the time.
    $known = @{}
    foreach ($f in Get-List $Previous 'files') {
        # Entries from before thumbprints were recorded get checked again.
        if ($f.PSObject.Properties['thumbprint']) { $known[$f.sha256] = $f }
    }
    $files = @()
    if (-not $inWindows -and (Test-Path -LiteralPath $dir)) {
        # -LiteralPath, since a folder may hold [ ]. No -Include: Windows PowerShell 5.1 ignores it
        # together with -LiteralPath and -Recurse, so the extension is checked here.
        # A folder that cannot be listed is an error, not an empty folder: files
        # that were only unreadable must not be reported as removed. Content\ is
        # not part of the footprint and changes all the time (a folder deleted
        # while it is read), so a read error there is not an error here.
        $contentPrefix = "$($prefix)Content"
        $listErr = $null
        try { $listed = @(Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue -ErrorVariable listErr) }
        catch { throw "could not list Elytra's folder: $($_.Exception.Message)" }
        $listFail = @($listErr | Where-Object {
            $t = "$($_.TargetObject)"
            -not ($t -and ($t -eq $contentPrefix -or $t.StartsWith("$contentPrefix\", [StringComparison]::OrdinalIgnoreCase)))
        })
        if ($listFail.Count -gt 0) { throw "could not list Elytra's folder: $($listFail[0].Exception.Message)" }
        $files = @($listed |
            Where-Object { $_.Extension -in '.exe', '.dll', '.sys' } |
            Where-Object { -not $_.FullName.StartsWith("$($prefix)Content\", [StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object FullName | ForEach-Object {
                $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                $s = if ($known.ContainsKey($hash)) { $known[$hash] } else { Get-Signer $_.FullName }
                [pscustomobject]@{
                    path = $_.FullName.Substring($prefix.Length); sha256 = $hash
                    signer = "$(Get-Field $s 'signer')"; thumbprint = "$(Get-Field $s 'thumbprint')"; chain = "$(Get-Field $s 'chain')"
                }
            })
    }

    # Other services, drivers and scheduled tasks that belong to Elytra, going
    # by name or by where their program lives.
    $isElytra = {
        param([string]$Name, [string]$Path)
        ("$Name $Path" -match 'elytra|vaiiya' -and $Name -ne 'ElytraGuard') -or
        (-not $inWindows -and $Path -and $Path.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    }
    $related = @()
    foreach ($s in Get-CimInstance Win32_Service) {
        if ($s.Name -ne $Service.Name -and (& $isElytra "$($s.Name) $($s.DisplayName)" $s.PathName)) { $related += "service:$($s.Name)" }
    }
    foreach ($d in Get-CimInstance Win32_SystemDriver) {
        if (& $isElytra "$($d.Name) $($d.DisplayName)" $d.PathName) { $related += "driver:$($d.Name)" }
    }
    # No tasks is an empty list; a Task Scheduler that cannot be read is an error,
    # or every Elytra task would look removed.
    try { $tasks = @(Get-ScheduledTask -ErrorAction Stop) }
    catch { throw "could not list scheduled tasks: $($_.Exception.Message)" }
    foreach ($t in $tasks) {
        $exec = @($t.Actions | ForEach-Object { Get-Field $_ 'Execute' }) -join ' '
        if (& $isElytra $t.TaskName $exec) { $related += "task:$($t.TaskPath)$($t.TaskName)" }
    }

    [pscustomobject]@{
        service        = [pscustomobject]@{
            name = $Service.Name; path = $bin; start_mode = $Service.StartMode; account = $Service.StartName
            type = $Service.ServiceType; dacl = $dacl; recovery = $recovery; depends = $depends
        }
        dir            = $dir
        dir_in_windows = $inWindows
        files          = $files
        related        = @($related | Sort-Object)
    }
}

# What differs between two footprints. 'warn' for anything that changes what
# Elytra can do or who signed it; 'info' for an ordinary update.
function Compare-ElytraFootprint {
    param($Old, $New)
    $changes = @()
    $labels = [ordered]@{
        name = 'service name'; path = 'service program'; start_mode = 'start type'; account = 'service account'
        type = 'service type'; depends = 'service dependencies'; dacl = 'service permissions'; recovery = 'service recovery actions'
    }
    $oldSvc = Get-Field $Old 'service'
    $newSvc = Get-Field $New 'service'
    foreach ($field in $labels.Keys) {
        $a = "$(Get-Field $oldSvc $field)"
        $b = "$(Get-Field $newSvc $field)"
        if ($a -eq $b) { continue }
        # Permissions and recovery actions are long encoded strings; say that they changed, not how.
        $text = if ($field -in 'dacl', 'recovery') { "$($labels[$field]) changed" } else { "$($labels[$field]) '$a' -> '$b'" }
        $changes += @{ severity = 'warn'; text = $text }
    }
    if ((Get-Field $New 'dir_in_windows') -and -not (Get-Field $Old 'dir_in_windows')) {
        $changes += @{ severity = 'warn'; text = "service program moved into the Windows folder" }
    }

    # A known signer is a known certificate, by thumbprint: another certificate
    # with the same company name, even from a trusted CA, is not the same thing.
    $certs = @{}
    $oldFiles = @{}
    foreach ($f in Get-List $Old 'files') {
        $oldFiles[$f.path] = $f
        $t = Get-Field $f 'thumbprint'
        if ($t) { $certs[$t] = $true }
    }
    $newPaths = @{}
    foreach ($f in Get-List $New 'files') {
        $newPaths[$f.path] = $true
        $o = $oldFiles[$f.path]
        if ($o -and $o.sha256 -eq $f.sha256) { continue }
        $what = if ($o) { 'changed' } else { 'added' }
        $thumb = "$(Get-Field $f 'thumbprint')"
        $short = { param($s) "$s" -replace '^(.{8}).+', '$1' }
        $changes += if ($f.path -like '*.sys') { @{ severity = 'warn'; text = "driver file $($f.path) $what" } }
        elseif (-not $thumb) { @{ severity = 'warn'; text = "$($f.path) $what, not signed" } }
        elseif (-not $certs.ContainsKey($thumb)) {
            @{ severity = 'warn'; text = "$($f.path) $what, signed with a new certificate: '$($f.signer)' $(& $short $thumb)" }
        }
        else { @{ severity = 'info'; text = "$($f.path) $what ($(& $short $f.sha256))" } }
    }
    foreach ($p in $oldFiles.Keys) {
        if (-not $newPaths.ContainsKey($p)) { $changes += @{ severity = 'info'; text = "$p removed" } }
    }

    $oldRelated = Get-List $Old 'related'
    $newRelated = Get-List $New 'related'
    foreach ($r in $newRelated) { if ($r -notin $oldRelated) { $changes += @{ severity = 'warn'; text = "new $r" } } }
    foreach ($r in $oldRelated) { if ($r -notin $newRelated) { $changes += @{ severity = 'info'; text = "$r removed" } } }
    $changes
}

# The baseline's seal: its SHA-256, kept in the registry apart from the file,
# so a baseline that was deleted or edited behind the guard's back shows.
function Get-Seal {
    "$(Get-Field (Get-ItemProperty $StateKey -ErrorAction SilentlyContinue) 'BaselineSha256')"
}

function Set-Seal {
    param([string]$Hash)
    if (-not (Test-Path $StateKey)) { New-Item $StateKey -Force | Out-Null }
    Set-ItemProperty $StateKey -Name BaselineSha256 -Value $Hash
}

function Save-Baseline {
    param($Footprint, [hashtable]$Entry)
    New-GuardFolder (Split-Path $BaselinePath) $Entry
    # A folder in the baseline's place: Move-Item would put the file inside it
    # and call that saved, and nothing would be recorded. Refuse before any
    # seal is written.
    if (Test-Path -LiteralPath $BaselinePath -PathType Container) {
        throw "could not save the baseline: $BaselinePath is a folder"
    }
    $tmp = "$BaselinePath.tmp"
    $Footprint | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding UTF8
    # The seal goes first: the move leaves the same bytes, and a seal that
    # cannot be written must not leave a new baseline next to the old seal,
    # which every later run would blame on someone outside. A failed write
    # changes nothing, so the old baseline and its seal stay as they were.
    $oldSeal = Get-Seal
    $hadBaseline = Test-Path -LiteralPath $BaselinePath
    try { Set-Seal (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash }
    catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "could not write the seal to $StateKey (the old record was kept): $($_.Exception.Message)"
    }
    try {
        # Over an existing baseline Move-Item -Force deletes the target first
        # and then moves: a locked .tmp (a scanner) would leave no baseline at
        # all. File.Replace swaps the two in one step and normally leaves the old
        # baseline alone when it fails (the catch below checks it is still there). [NullString] because PowerShell turns
        # a plain $null into '' for a string argument, and '' is no backup path.
        if (Test-Path -LiteralPath $BaselinePath) { [IO.File]::Replace($tmp, $BaselinePath, [NullString]::Value) }
        else { Move-Item -LiteralPath $tmp -Destination $BaselinePath -Force }
    }
    catch {
        $e = $_.Exception
        if ($e.InnerException) { $e = $e.InnerException }
        $moveError = $e.Message
        if ((Test-Path -LiteralPath $BaselinePath) -or -not $hadBaseline) {
            # The old baseline is still in place (or there never was one): its
            # seal goes back with it.
            try { if ($oldSeal) { Set-Seal $oldSeal } else { Remove-ItemProperty $StateKey -Name BaselineSha256 -ErrorAction Stop } }
            catch { $moveError += "; its old seal could not be put back either: $($_.Exception.Message)" }
        }
        else {
            # The baseline was there and is gone. No seal is put back: the
            # next run says it was deleted, which is what happened, and the
            # error says so too.
            $moveError += "; the old baseline at $BaselinePath is gone"
        }
        throw $moveError
    }
}

# Why the baseline can't be trusted, or '' if it can. No baseline and no seal
# is a first run.
function Test-Baseline {
    $seal = Get-Seal
    $exists = Test-Path -LiteralPath $BaselinePath
    if (-not $exists) { if ($seal) { return 'has been deleted' } else { return '' } }
    if (-not $seal) { return 'has no seal from ElytraGuard' }
    if ($seal -ne (Get-FileHash -LiteralPath $BaselinePath -Algorithm SHA256).Hash) { return 'was changed outside ElytraGuard' }
    ''
}

# Compares Elytra's setup with the baseline and notes the outcome in $Entry.
# Ordinary updates move the baseline along; anything else is logged as a
# warning on every run until an admin accepts it with -AcceptElytraChanges.
function Update-Footprint {
    param([hashtable]$Entry, $Service)
    if (-not $AcceptElytraChanges) {
        # Never start over silently: that would accept whatever Elytra is now.
        $problem = Test-Baseline
        if ($problem) {
            $Entry.footprint = 'unverified'
            $Entry.level = 'warn'
            Add-Message $Entry "The record of Elytra's setup $problem; check Elytra, then run -AcceptElytraChanges"
            return
        }
    }
    $old = $null
    if (Test-Path -LiteralPath $BaselinePath) {
        # Accepting replaces the baseline, so a damaged one mustn't block it.
        try { $old = Get-Content -LiteralPath $BaselinePath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { if (-not $AcceptElytraChanges) { throw } }
    }
    if (-not $Service) {
        $dir = Get-Field $old 'dir'
        if ($AcceptElytraChanges -and ((Test-Path -LiteralPath $BaselinePath) -or (Get-Seal))) {
            # Elytra is gone; accepting that means forgetting its old setup.
            # A removal that fails throws, so the old record is never called gone.
            $removed = @()
            if (Test-Path -LiteralPath $BaselinePath) {
                Remove-Item -LiteralPath $BaselinePath -Force -ErrorAction Stop
                $removed += 'file'
            }
            if (Get-Seal) {
                Remove-ItemProperty $StateKey -Name BaselineSha256 -ErrorAction Stop
                $removed += 'seal'
            }
            $script:RemovedRecord = $removed
            $Entry.footprint = 'accepted'
        }
        elseif ($dir -and (Test-Path -LiteralPath $dir)) {
            $Entry.footprint = 'changed'
            $Entry.level = 'warn'
            Add-Message $Entry 'Elytra changed: its service is gone but its folder is still there'
        }
        return
    }

    # Accepting checks every signature afresh instead of trusting the old record.
    $new = Get-ElytraFootprint $Service $(if ($AcceptElytraChanges) { $null } else { $old })
    if (-not $old -or $AcceptElytraChanges) {
        Save-Baseline $new $Entry
        $Entry.footprint = if ($old) { 'accepted' } else { 'recorded' }
        return
    }
    # No program files at all, though the record has some: the folder is missing
    # or empty, as while Steam verifies Elytra's files after the folder was
    # deleted. Keep the recorded list rather than save an empty one: the files
    # that come back would all look new, with no known certificate left. The
    # service itself and everything else is still compared, and the missing
    # folder is noted on every run. (Not for a service in the Windows folder,
    # which is never listed; accepting records what is there.)
    $folderMissing = -not (Get-Field $new 'dir_in_windows') -and @(Get-List $new 'files').Count -eq 0 -and @(Get-List $old 'files').Count -gt 0
    if ($folderMissing) { $new.files = @(Get-List $old 'files') }
    $changes = @(Compare-ElytraFootprint $old $new)
    if ($folderMissing) {
        Add-Message $Entry "Elytra's folder is missing or has no program files (a repair in progress, or removed); its recorded file list is kept"
    }
    $warn = @($changes | Where-Object { $_.severity -eq 'warn' } | ForEach-Object { $_.text })
    if ($warn) {
        $Entry.footprint = 'changed'
        $Entry.level = 'warn'
        Add-Message $Entry ('Elytra changed: ' + ($warn -join '; '))
    }
    elseif ($changes) {
        Save-Baseline $new $Entry
        $Entry.footprint = 'updated'
        Add-Message $Entry ('Elytra updated: ' + (@($changes | ForEach-Object { $_.text }) -join '; '))
    }
    else {
        $Entry.footprint = 'same'
    }
}

function Get-GameProcess {
    param($Processes, [string]$GameDir)
    $prefix = if ($GameDir) { $GameDir.TrimEnd('\') + '\' } else { $null }
    $Processes | Where-Object {
        ($KnownGameProcesses -contains [IO.Path]::GetFileNameWithoutExtension($_.Name)) -or
        ($prefix -and $_.ExecutablePath -and
            $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase))
    }
}

# True once the process is gone, false if it still runs after $Milliseconds.
function Wait-ProcessExit {
    param([int]$Id, [int]$Milliseconds)
    try { $p = [Diagnostics.Process]::GetProcessById($Id) } catch { return $true }
    try { return $p.WaitForExit($Milliseconds) }
    catch {
        # No handle to wait on (access denied): poll instead.
        $end = (Get-Date).AddMilliseconds($Milliseconds)
        while ((Get-Date) -lt $end) {
            if (-not (Get-Process -Id $Id -ErrorAction SilentlyContinue)) { return $true }
            Start-Sleep -Seconds 5
        }
        return -not (Get-Process -Id $Id -ErrorAction SilentlyContinue)
    }
}

# Blocks until no game process has run for SettleSeconds and returns when the
# last one exited. The task skips its own runs while this one lasts, so log
# $Entry every HeartbeatMinutes instead.
function Wait-GameExit {
    param([hashtable]$Entry, [string]$GameDir)
    $beat = (Get-Date).AddMinutes($HeartbeatMinutes)
    do {
        foreach ($p in @(Get-GameProcess (Get-CimInstance Win32_Process) $GameDir)) {
            while (-not (Wait-ProcessExit $p.ProcessId ([math]::Max(1000, ($beat - (Get-Date)).TotalMilliseconds)))) {
                Write-GuardLog $Entry
                $beat = (Get-Date).AddMinutes($HeartbeatMinutes)
            }
        }
        $closed = Get-Date
        Start-Sleep -Seconds $SettleSeconds
    } while (Get-GameProcess (Get-CimInstance Win32_Process) $GameDir)
    $closed
}

# How many seconds after the game closed Elytra was stopped, for the log.
function Set-AfterGame {
    param([hashtable]$Entry, $ClosedAt)
    if ($ClosedAt) { $Entry.after_game_s = [int]((Get-Date) - $ClosedAt).TotalSeconds }
}

# Decides what to do, stops the service if it should, and returns the result.
# Everything else worth logging goes into $Entry.
function Invoke-Guard {
    param([hashtable]$Entry, [bool]$GameWasOpen = $false, $GameClosedAt = $null)
    $svc = Get-ElytraService
    # Watching for changes comes second to stopping Elytra, so its failure
    # is a warning and the run carries on.
    try { Update-Footprint $Entry $svc }
    catch {
        $Entry.footprint = 'error'
        $Entry.level = 'warn'
        # When accepting, recording is the whole job: never report it as done.
        # Invoke-GuardMain logs the thrown text, so it is not noted here too.
        if ($AcceptElytraChanges) { throw "Elytra's setup was not recorded: $($_.Exception.Message)" }
        Add-Message $Entry "Checking Elytra for changes failed: $($_.Exception.Message)"
    }
    if (-not $svc) {
        if ($AcceptElytraChanges) {
            # Nothing to record; say so instead of ending without a word.
            $gone = @($script:RemovedRecord) -join ','
            Write-Host $(
                if ($Entry['footprint'] -ne 'accepted') { 'Elytra is not installed, so there is nothing to record.' }
                elseif ($gone -eq 'seal') { "Elytra is not installed; its old seal was removed from the registry: $StateKey" }
                elseif ($gone -eq 'file,seal') { "Elytra is not installed; its old record and seal were removed: $BaselinePath" }
                else { "Elytra is not installed; its old record was removed: $BaselinePath" })
            return 'accepted'
        }
        return 'no_service'
    }
    $Entry.service = $svc.Name
    $Entry.service_state = $svc.State
    if ($AcceptElytraChanges) {
        Write-Host "Recorded Elytra's current setup as the baseline: $BaselinePath"
        return 'accepted'
    }
    if ($svc.State -ne 'Running') { return 'idle' }

    $gameDir = if ($GameDir) { $GameDir } else { Get-WardogsDir }
    $Entry.game_dir_found = [bool]$gameDir
    if (-not $gameDir) {
        # Still safe thanks to the known process names, but detection is weaker.
        $Entry.level = 'warn'
        Add-Message $Entry 'WARDOGS install folder not found; using known process names only'
    }
    $procs = @(Get-CimInstance Win32_Process)
    $Entry.game_running = [bool](Get-GameProcess $procs $gameDir)
    if ($Entry.game_running) {
        # Stay until the game closes, then decide again from scratch.
        $Entry.result = 'game_running'
        Write-GuardLog $Entry
        $closedAt = Wait-GameExit $Entry $gameDir
        $Entry.Clear()
        $Entry.level = 'info'
        return Invoke-Guard $Entry $true $closedAt
    }

    # CreationDate is readable without admin rights, unlike Process.StartTime.
    $svcProc = $procs | Where-Object { $_.ProcessId -eq $svc.ProcessId } | Select-Object -First 1
    if (-not ($svcProc -and $svcProc.CreationDate)) { return 'grace' }
    $uptime = ((Get-Date) - $svcProc.CreationDate).TotalMinutes
    $Entry.uptime_min = [math]::Round($uptime, 1)
    # Grace covers a game that hasn't shown up yet; not needed once it has.
    if ($uptime -lt $GraceMinutes -and -not $GameWasOpen) { return 'grace' }
    if ($DryRun) { Set-AfterGame $Entry $GameClosedAt; return 'would_stop' }

    # Stop-Service waits forever; a hung stop would hit the task's time limit
    # and leave no log line. Time out here instead, so it is logged as an error.
    Stop-Service -Name $svc.Name -Force -NoWait
    (Get-Service -Name $svc.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    $Entry.service_state = 'Stopped'
    Set-AfterGame $Entry $GameClosedAt
    'stopped'
}

# One run: decide, act, log. A failure is logged as an error and ends the
# script with exit code 1. A function so the tests can call it; the script
# calls it at its very end.
function Invoke-GuardMain {
    $entry = @{ level = 'info' }
    $done = $false
    try {
        $entry.result = Invoke-Guard $entry
        $done = $true
        Write-GuardLog $entry
    }
    catch {
        # Past the run itself: it is the log line that failed, and the result it
        # would have carried is about to be replaced by 'error'.
        $ended = if ($done) { "$($entry.result)" }
        $entry.level = 'error'
        $entry.result = 'error'
        # Keep what the run noted before it failed (the missing game folder, say).
        Add-Message $entry $_.Exception.Message
        if ($ended) { Add-Message $entry "the run ended as '$ended' but its log line could not be written" }
        $name = if ($entry.ContainsKey('service')) { $entry.service } else { $ServiceName }
        try { $entry.service_state = [string](Get-Service -Name $name -ErrorAction Stop).Status } catch { }
        try { Write-GuardLog $entry } catch { }
        if ($AcceptElytraChanges) { Write-Host $entry.message -ForegroundColor Red }
        exit 1
    }
}

# Dot-sourced (by the tests): define the functions, run nothing.
if ($MyInvocation.InvocationName -eq '.') { return }

# Accepting by hand writes where only admins can. Without admin rights, ask
# for them (the Windows UAC prompt) and run again in a new window that stays
# open until the result has been read. Tests keep their state in HKCU.
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if ($AcceptElytraChanges -and $StateKey -like 'HKLM:*' -and
    -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argList = foreach ($p in $PSBoundParameters.GetEnumerator()) {
        if ($p.Value -is [switch]) { if ($p.Value) { "-$($p.Key)" } } else { "-$($p.Key) '$("$($p.Value)" -replace "'", "''")'" }
    }
    $self = $PSCommandPath -replace "'", "''"
    $command = "`$failed = `$false; try { & '$self' $($argList -join ' '); `$failed = -not `$? -or `$LASTEXITCODE } catch { Write-Host `$_ -ForegroundColor Red; `$failed = `$true }; " +
        "Read-Host 'Press Enter to close'; if (`$failed) { exit 1 }"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Write-Host 'This needs administrator rights. Accept the Windows prompt to continue in a new window.'
    try {
        $proc = Start-Process powershell.exe -Verb RunAs -Wait -PassThru `
            -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    }
    catch {
        Write-Host 'Cancelled: no administrator rights were given, so nothing was changed.' -ForegroundColor Yellow
        exit 1
    }
    exit $proc.ExitCode
}

Invoke-GuardMain
# A failed run has already exited with 1 above. Ending here keeps the last
# native command's code (sc.exe may fail, harmlessly) from becoming the
# script's under &, which is how the UAC wrapper above reads it.
exit 0
