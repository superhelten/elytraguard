# ElytraGuard

Stops the **Elytra anti-cheat** service when **WARDOGS** is not running.
Website: <https://superhelten.github.io/elytraguard/>

In September 2026 WARDOGS replaced Easy Anti-Cheat with Elytra (by VAIIYA).
Elytra installs a Windows service, `Elytra.Service`, that runs as
LocalSystem, the most privileged account on your PC. The game starts the
service when it launches, but the service can keep running after the game
has closed. ElytraGuard stops it again once the game is gone, so the
anti-cheat only runs while you play.

![WARDOGS runs from start to quit. Without ElytraGuard, Elytra keeps running after you quit. With ElytraGuard, it is stopped less than a minute later.](docs/img/timeline.svg)

It does **not** block, modify or uninstall Elytra, and it never touches game
files. The next time you start WARDOGS, the game starts the service again as
usual.

> Not affiliated with Bulkhead, Team17, VAIIYA or Embark. Use at your own
> risk. ElytraGuard only acts while the game is closed, but read the game's
> terms if you are unsure.

## Quick start

1. Download `elytraguard-setup.exe` from the
   [latest release](https://github.com/superhelten/elytraguard/releases/latest).
2. Run it and accept the admin prompt.
3. Play as usual. Less than a minute after you quit WARDOGS, Elytra is stopped.

You need Windows 10 or 11 and an administrator account. Nothing else: it
uses the PowerShell that ships with Windows.

## Install

### With the setup program

The setup program isn't code-signed, so SmartScreen may say *Windows
protected your PC*. Choose **More info**, then **Run anyway**.

To check the download before running it, paste this into PowerShell. It
looks for the file's hash in `SHA256SUMS.txt` from the release and prints `OK`
or `NOT LISTED`. The file name doesn't matter, so a download that Windows
renamed to `elytraguard-setup (1).exe` still checks out. It catches a damaged
download or a copy from somewhere else; it can't help if the GitHub release
itself were tampered with. For the zip, change the file name on the first line.

```powershell
$file = "$HOME\Downloads\elytraguard-setup.exe"
$sums = "$env:TEMP\elytraguard-SHA256SUMS.txt"
Invoke-WebRequest https://github.com/superhelten/elytraguard/releases/latest/download/SHA256SUMS.txt -OutFile $sums -UseBasicParsing
$hash = (Get-FileHash $file -Algorithm SHA256).Hash
if (Select-String -Path $sums -Pattern "^$hash\s") { 'OK' } else { 'NOT LISTED in SHA256SUMS.txt: do not run this file (if you only renamed it, the hash would still match, so it is a different file)' }
```

Setup only unpacks the scripts and runs the same `install.ps1` as the zip
below, so both ways end in the same state. It also adds ElytraGuard to
*Settings > Apps > Installed apps*, where you can uninstall it.

<img src="docs/img/setup.png" alt="The ElytraGuard setup program, showing its MIT license" width="480">

### From the zip

If you'd rather read every script before running it, download
`elytraguard.zip` from the same release, extract it, and run in PowerShell:

```powershell
cd "$HOME\Downloads\elytraguard"
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Without admin rights it asks for them through the Windows prompt and carries
on in a new window. If you have downloaded ElytraGuard before, Windows may
have extracted the new zip to `elytraguard (1)`; use that folder, or you'll
install the old version. Options: `-IntervalMinutes 5 -GraceMinutes 10`.

Either way, the installer:

- copies the guard and `status.ps1` to `C:\Program Files\ElytraGuard`.
  Normal users can't write there, which matters because the task runs as
  SYSTEM;
- creates the log folder `C:\ProgramData\ElytraGuard`. Users can read it,
  but only SYSTEM and Administrators can write to it;
- registers the `ElytraGuard` scheduled task;
- registers the `ElytraGuard` event log source, so warnings and errors reach
  the Application log.

On its first run (the installer starts it) the guard creates `elytraguard.log`.
If Elytra's service exists, it also adds the record of Elytra's setup and a
registry key; without the service it adds neither.
[What ElytraGuard leaves on your PC](#what-elytraguard-leaves-on-your-pc)
lists everything and how to remove each part.

## Is it working?

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramFiles\ElytraGuard\status.ps1"
```

This prints a verdict, whether Elytra is running right now, and what the
guard did recently, with identical runs merged into one line:

```
ElytraGuard: OK
  Elytra anti-cheat is stopped right now.
  Last check 1 min ago (checks run every 5 min).

What happened:
  13:41-14:31  WARDOGS open, Elytra left running (11 checks)
  14:36        WARDOGS closed, Elytra stopped by ElytraGuard 47 s later
  14:41-14:46  Nothing to do, Elytra already stopped (2 checks)

Scheduled task 'ElytraGuard' was not found. Is ElytraGuard installed? An admin prompt shows it if it is.
Version 1.2.7. New versions: https://github.com/superhelten/elytraguard/releases
```

It shows `NOT OK` and exits with code 1 for:

- a task that is disabled or has stopped running;
- a missing or empty log, a log that cannot be read, or a log with no line the guard wrote;
- a task that is running but has not logged for a long time (it may be hung);
- warnings or errors in the log, or a log that could not be rotated;
- Elytra still running without the game after several runs.

The line about the scheduled task is what an ordinary prompt shows: it may not see the task, which
runs as SYSTEM, even when it is installed. Run it in an admin PowerShell to see
the task details too.

### Staying up to date

ElytraGuard never goes online, so it can't tell you about new versions.
To get an email when one is out, open the
[repository](https://github.com/superhelten/elytraguard), choose **Watch**,
then **Custom**, and tick **Releases**. `status.ps1` shows the version you
have. To update, run the new setup program or `install.ps1` from the new
zip; your log and the record of Elytra's setup are kept. A new install resets
the interval and grace period to 5 and 10 minutes, so give `-IntervalMinutes`
and `-GraceMinutes` again if you had set other values (the setup program
always uses 5 and 10).

## Uninstall

If you used the setup program, uninstall ElytraGuard from *Settings > Apps >
Installed apps*. It asks whether to delete the log and the record of
Elytra's setup as well; a silent uninstall keeps them.

Otherwise, from the unzipped folder in PowerShell (it asks for admin rights
the same way):

```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1               # keeps the log
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -RemoveLogs   # also removes the log, the record of Elytra's setup and its registry key
```

The uninstall removes the event log source too; events already written stay in
the Application log. Elytra and WARDOGS are not touched.

Run `uninstall.ps1` by hand only for a zip install. On a setup program install
it leaves the *Installed apps* entry (and setup's `unins000` files) behind,
because the script does not touch them: uninstall from *Installed apps*
instead.

## What ElytraGuard leaves on your PC

Everything it creates or changes, and how to remove each part. Elytra's own
service, files and settings are not on this list: ElytraGuard reads them (to
record them) and never changes them. The only change it makes to the service
is to stop it, with `Stop-Service -Force`, which also stops any services that
depend on Elytra. It never deletes, disables or reconfigures it, and nothing
needs undoing there. To start it again, see the
[FAQ](#faq).

| What | Where | `uninstall.ps1` | `uninstall.ps1 -RemoveLogs` |
|---|---|---|---|
| Scheduled task | `ElytraGuard`, runs as SYSTEM at startup and every 5 minutes (or your `-IntervalMinutes`) | removed | removed |
| Install folder | `C:\Program Files\ElytraGuard`: `elytraguard.ps1`, `status.ps1`. Setup also puts `uninstall.ps1`, `LICENSE.txt`, `elytraguard.ico` and its own `unins000.*` files here | removed | removed |
| Event log source | `ElytraGuard`, under `HKLM\SYSTEM\CurrentControlSet\Services\EventLog\Application`. Events already written stay in the Application log | removed | removed |
| Log | `C:\ProgramData\ElytraGuard\elytraguard.log`, and `elytraguard.log.1` after it has rotated | kept | removed |
| Record of Elytra's setup | `C:\ProgramData\ElytraGuard\elytra-baseline.json` | kept | removed |
| Unsaved copy of that record | `C:\ProgramData\ElytraGuard\elytra-baseline.json.tmp`: only there while the record is saved, but it can be left behind if a save fails | kept | removed |
| Seal of that record | value `BaselineSha256` in the registry key `HKLM\SOFTWARE\ElytraGuard` | kept | removed |
| Setup program only | the `ElytraGuard` entry in *Settings > Apps > Installed apps* | removed when you uninstall from there | same |

By hand, in an admin PowerShell. Remove the record and its seal together:
if only one of them is left, the guard warns that the record was deleted or
has no seal, until an admin runs `-AcceptElytraChanges`. The function below
deletes only the files ElytraGuard made and removes a link as a link: it never
follows one, which `Remove-Item -Recurse` can do in Windows PowerShell 5.1. A
folder with anything else in it is left in place, and the last line of the
function then reports an error.

```powershell
Stop-ScheduledTask -TaskName ElytraGuard -ErrorAction SilentlyContinue   # a run that waits for the game
Unregister-ScheduledTask -TaskName ElytraGuard -Confirm:$false
function Remove-GuardFolder($Path, $Files) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($f in $Files) { Remove-Item -LiteralPath (Join-Path $Path $f) -Force -ErrorAction SilentlyContinue }
    }
    [IO.Directory]::Delete($Path)   # a link goes alone; a folder only if it is empty
}
Remove-GuardFolder "$env:ProgramFiles\ElytraGuard" 'elytraguard.ps1', 'status.ps1'
[Diagnostics.EventLog]::DeleteEventSource('ElytraGuard')
# log, record of Elytra's setup, and its seal (skip these to keep them):
Remove-GuardFolder "$env:ProgramData\ElytraGuard" 'elytraguard.log', 'elytraguard.log.1', 'elytra-baseline.json', 'elytra-baseline.json.tmp'
Remove-Item 'HKLM:\SOFTWARE\ElytraGuard' -Recurse
```

If you used the setup program, uninstall from *Installed apps* instead: that
also removes its own entry and files.

### Trying it without changing anything

`install.ps1` and `uninstall.ps1` have no `-DryRun` or `-WhatIf`, so there is
no dry run for installing or removing: the table above is the list of what
they do. `status.ps1` writes nothing; it only reads the task, the log and the
service state. The guard itself has a `-DryRun`, which logs `would_stop`
instead of stopping Elytra. In an admin PowerShell, with WARDOGS closed:

```powershell
$log = "$env:TEMP\elytraguard-dryrun.log"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramFiles\ElytraGuard\elytraguard.ps1" -DryRun -GraceMinutes 0 -LogPath $log
Get-Content $log -Tail 1
```

The result is only in that log line, not on screen. `-GraceMinutes 0` skips the
10-minute wait for a freshly started service, so Elytra must be running to see
`would_stop`. If Elytra is not installed you get `no_service`; if it is
installed but stopped, `idle`; if it is running but the guard cannot read when
it started, `grace`. A dry run is not fully read-only: it
still compares Elytra with the record and, as a normal run does, updates the
record after an ordinary update or writes it the first time. It writes no
Event Log entries. If WARDOGS is open, it waits until you quit, like a normal
run.

## FAQ

**Can this get me banned?** ElytraGuard never acts while the game is
running. It only stops the service after you have quit, and the game starts
it again on the next launch. It doesn't modify, block or hide from Elytra.
It is not affiliated with or approved by the game's makers, though, so there
is no guarantee.

**Does it send any data anywhere?** No. ElytraGuard makes no network
connections. When Elytra's program files change, it asks Windows to verify
their signature, and Windows may then download a missing certificate as it
does for any signed program.

**Why does it need administrator rights?** Setting up a task that runs as
SYSTEM takes an administrator. Running as SYSTEM lets the guard see which
programs run from the game folder, and keep its log and records where normal
programs can't change them.

**What if WARDOGS or Elytra updates?** The game is found by its install
folder, not only by process names, so renamed executables are still
recognized. Changes to Elytra itself are watched too; see
[Watching Elytra for changes](#watching-elytra-for-changes).

**Linux or Steam Deck?** No. The service it manages is a Windows service.

**The game does not start, or `Elytra.Service` shows `0x00000424`.** `0x00000424` is
Windows error 1060: the service does not exist. ElytraGuard's code has no way
to delete, create or change a service; the only change it makes to Elytra's
service is `Stop-Service -Force` (it also reads the service, for example with
`Get-Service`), and only when no process from the WARDOGS folder
and none of the known game names (`WardogsLauncher-Shipping`,
`WardogsClient-Win64-Shipping`) is running. It does not start the service,
repair it or touch game files. Safe steps:

1. Run `status.ps1` (see [Is it working?](#is-it-working)). *Elytra anti-cheat
   is not installed* means no such service exists, which the guard did not
   cause. *Stopped right now* is normal after you quit. A `NOT OK` line says
   what the guard itself has trouble with.
2. Start the service by hand, in an admin PowerShell, with the name the guard
   uses: `Start-Service -Name 'Elytra.Service'`. If Windows says there is no
   such service, the game has to install it again; ElytraGuard cannot. A
   service you start this way is stopped again by the guard, at its next run
   after the grace time (10 minutes by default) has passed, if WARDOGS is not
   open; step 3 switches the guard off while you test.
   Players report that deleting the Elytra folder and the WARDOGS app data,
   then verifying the game files in Steam, does that; ElytraGuard does none of
   it. Afterwards `status.ps1` can warn that Elytra changed, because the guard
   compares it with its record. If you made that change, accept it with
   `-AcceptElytraChanges` (see [Watching Elytra for changes](#watching-elytra-for-changes)).
3. To rule the guard out, disable it in an admin PowerShell:
   `Disable-ScheduledTask -TaskName ElytraGuard`. `status.ps1` then shows
   `NOT OK` because the task is disabled; `Enable-ScheduledTask -TaskName
   ElytraGuard` turns it back on. To remove it altogether, see
   [Uninstall](#uninstall) and the list above.
4. `Get-Content "$env:ProgramData\ElytraGuard\elytraguard.log" -Tail 5` shows
   what the guard last did and when.

## How it works

`elytraguard.ps1` runs as SYSTEM at startup and every 5 minutes by default (`-IntervalMinutes`
changes it). On each run:

1. If Elytra isn't running, do nothing.
2. If any process from the WARDOGS install folder is running, or a process
   with a known game name (`WardogsLauncher-Shipping`,
   `WardogsClient-Win64-Shipping`), leave Elytra alone. The install folder is
   found through your Steam libraries.

   The run then waits for the game to close, without using any CPU. Once the
   game has been closed for 45 seconds, it carries on with the steps below,
   so Elytra stops less than a minute after you quit (about 45 seconds)
   instead of at the next run.
   The 45 seconds cover the switch from launcher to game client.
3. If the service started less than 10 minutes ago, or its start time can't
   be read, leave it alone, so a game that is still starting up is never cut
   off. After waiting for the game, the 10-minute check is skipped, since the
   game has then clearly come and gone, but a start time that can't be read
   still leaves the service alone.
4. Otherwise, stop the service.

Every run appends one JSON line to
`C:\ProgramData\ElytraGuard\elytraguard.log`, which rotates at 1 MB. If the
rotation fails (a log shipper holds the file open), the guard tries again on
the next run, and the line says so in its `log_rotate` field; `status.ps1`
then reports that the log could not be rotated. A run that is waiting for the
game adds a `game_running` line every 5 minutes.

Warnings and errors also appear in Event Viewer > Windows Logs > Application,
source `ElytraGuard` (event ID 1001 for a warning, 1002 for an error).

## Watching Elytra for changes

A game update can change what Elytra installs, for example by adding a
driver. ElytraGuard records how Elytra is set up and compares every run
against that record. Ordinary updates, signed by the same company
certificate as before, are simply noted. Anything else is a warning in the
log and in `status.ps1`, on every run, until you have looked at it and
accept it:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramFiles\ElytraGuard\elytraguard.ps1" -AcceptElytraChanges
```

Without admin rights, this asks for them through the Windows prompt and
continues in a new window.

<details>
<summary>What is recorded, and what counts as a warning</summary>

The record covers:

- the service: program, start type, account, type, dependencies,
  permissions and recovery actions;
- the program files (`.exe`, `.dll`, `.sys`) in Elytra's folder, with their
  SHA-256 hash and signing certificate: its name, thumbprint and chain. A
  file only counts as signed if Windows finds the signature valid, meaning
  intact and chained to a root it trusts. The `Content` folder holds data
  packages that change all the time and is left out;
- any other service, driver or scheduled task named after Elytra or VAIIYA,
  or running a program from Elytra's folder.

An update where program files change but are validly signed with a
certificate already in the record is logged as `"footprint": "updated"`, and
the record moves along. Certificates are matched by thumbprint, not by name,
so another certificate issued to the same company name is a warning. So is a
changed service setting, an unsigned file, any driver file, a new related
service, driver or task, or Elytra's folder left behind without its service.

The record is `C:\ProgramData\ElytraGuard\elytra-baseline.json`. Like the
log, only SYSTEM and Administrators can change it, so a program running
without admin rights can't rewrite it to hide a change. (That holds for a
folder the installer or the guard made: a folder that was already there is
left as it is, and if the guard can't lock a new one down, the log line says
`Could not lock down` as a warning.) Each time the guard
saves it, it also stores its SHA-256 in the registry under
`HKLM\SOFTWARE\ElytraGuard`. A record that has been deleted, edited, or has
no matching hash is a warning (`"footprint": "unverified"`), never a quiet
fresh start, until you accept Elytra's current setup. The very first record
trusts Elytra as it is at that moment, so install ElytraGuard on a PC you
trust. ElytraGuard never changes Elytra's settings or files; it only watches
them.

Not covered: a driver or service with an unrelated name, installed somewhere
else.

</details>

## Log reference

The `result` field of each log line is one of:

| result | meaning |
|---|---|
| `idle` | Elytra not running, nothing to do |
| `game_running` | the game is running, Elytra left alone |
| `grace` | Elytra started recently, or the guard could not read when it started (no `uptime_min`): left alone |
| `stopped` | Elytra stopped |
| `would_stop` | dry run (`-DryRun`), nothing stopped |
| `no_service` | Elytra not installed |
| `accepted` | an admin ran `-AcceptElytraChanges` |
| `error` | something failed, see `message` |

A `stopped` or `would_stop` line after a match also has `after_game_s`: how
many seconds after the game closed Elytra was stopped (or would have been). It
is usually about 46 for `stopped`, the 45 seconds of waiting plus the stop
itself, and about 45 for `would_stop`.

The `footprint` field is `recorded`, `same`, `updated`, `changed`,
`unverified`, `accepted` or `error`. A `no_service` line has no `footprint`
when there is neither a record of Elytra's setup nor a seal to check against, and
also when the record and its seal are intact but the Elytra folder they name is
gone. An `accepted` line has none when Elytra isn't installed and there was no record
or seal to remove. A line with
`"level": "warn"` has a `message` saying why: a change to Elytra; a record of
Elytra's setup that is missing, edited or unsealed (`unverified`); a check of
Elytra that failed ("Checking Elytra for changes failed", `error`); a log or record folder the
guard couldn't lock down ("Could not lock down <path>: ..."); or a
WARDOGS install folder that couldn't be found, in which case the guard falls
back to the known process names.

### Push alerts (optional, for Grafana Loki users)

Skip this unless you already collect logs with Grafana Loki. The lines below
are not PowerShell commands: they are LogQL queries to paste into Grafana
alert rules, with the log shipped to Loki under the label
`job="elytraguard"`. The log is JSON lines, so any log shipper can pick it
up. Together the three rules cover most of the ways the guard can fail silently:

```logql
# Guard not running (task disabled/deleted): alert when this is < 1, and on "no data"
sum(count_over_time({job="elytraguard"} [15m]))

# Elytra running without the game on 4+ runs in 20 min: alert when > 3
sum(count_over_time({job="elytraguard"} | json | service_state="Running" | game_running="false" [20m]))

# Guard reported a problem: alert when > 0
sum(count_over_time({job="elytraguard"} | json | level=~"warn|error" [10m]))
```

The `[15m]` window in the first rule suits the default 5-minute task interval.
If you installed with a longer `-IntervalMinutes`, make that window at least 3
times the interval (90m for 30 minutes), the same rule of thumb `status.ps1`
uses, or the rule will fire falsely between runs.
The second rule needs 4 runs inside its `[20m]` window, so with a longer interval
make that window at least 4 times the interval (120m for 30 minutes), or it can
never fire.

The second rule also counts the planned `grace` lines, written while Elytra has
been up for less than `-GraceMinutes`. That is up to `-GraceMinutes` divided by
`-IntervalMinutes` lines per start, rounded up, plus one more when the start is
a boot (the task also runs at startup, on its own clock): 2 with the defaults,
3 at boot. If `-GraceMinutes` is more than 2 times `-IntervalMinutes`, a normal
boot can fire the rule: raise the threshold above that count and widen the
`[20m]` window to match. `status.ps1` leaves these lines out.

A failed log rotation is logged at level `info`, in the `log_rotate` field, so
none of these rules catch it. `status.ps1` reports it.

## Development

The tests run under Windows PowerShell 5.1 and PowerShell 7. Most need no
admin rights, but the install and uninstall checks do (in `guard.tests.ps1`
and `footprint.tests.ps1`), as does registering the scheduled task in
`status.tests.ps1`. Without admin rights those cases are skipped with a note.
In `footprint.tests.ps1` and `status.tests.ps1` a missing right is a failure
when `CI` is set; the uninstall cases in `guard.tests.ps1` are only skipped.
The tests run only on Windows.

- `tests\status.tests.ps1` checks the status output against sample logs. A few
  cases register a short-lived scheduled task of their own, which needs admin
  rights.
- `tests\guard.tests.ps1` runs the guard with `-DryRun` against real
  services and a stand-in game process, so nothing is ever stopped. It
  refuses to run while WARDOGS is open. It also covers the stop and error
  paths (`Invoke-GuardMain`, with the service cmdlets replaced by stand-ins),
  how the guard finds the WARDOGS folder through Steam, and `uninstall.ps1`
  (admin rights needed).
- `tests\footprint.tests.ps1` checks which changes to Elytra's setup count
  as an update and which as a warning. It also runs `install.ps1` and
  `uninstall.ps1` with the task, the folders and the registry key faked
  (admin rights needed).

The setup program is built from `installer\elytraguard.iss` with
[Inno Setup](https://jrsoftware.org/isinfo.php) 6. Run
`installer\build.ps1`; it reads the version from `elytraguard.ps1` and writes
`dist\elytraguard-setup.exe`. The icon is drawn in `installer\icon.svg`;
`installer\make-icon.ps1` turns it into `elytraguard.ico` and the wizard's
corner image when it changes.

## License

MIT
