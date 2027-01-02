# Regression suite (12-26, owner: "go ahead with the index and the regression suite").
# One run = start both test copies (host through the runner with the test saves swapped in, guest in the Sandboxie box), wait for
# the automatic join, then every scenario of tools\scenario.ps1 in order, with a crash check after each; a crashed game is noted
# (FAIL + the crash lines of its CoopNative.log) and both games are started fresh for the next scenario. At the end both games
# are closed (the runner puts the real saves back) and one summary is written to local\suite-<time>.txt.
# No keyboard or mouse input anywhere: everything goes through CoopProbe.cmd (test_commands=1).
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\suite.ps1                 (test settings: the test copies' own inis)
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\suite.ps1 -Kit            (the players' settings: the kit's ini plus
#                                                                                         only test_commands/test_mark/auto_continue)
#   ... -Scenarios join,items                                                            (a part of the list)
#
# -Kit is the run before a kit goes out: the 12-12 scene_trace case (a kit feature that only worked with a trace switch on) shows
# only there. The test copies' inis are put back afterwards in every case.
param([switch]$Kit, [string]$Scenarios = 'join,marks,items,ladder,wipe,bosskill', [string]$KitIni = '', [string]$Stage = '')
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot   # the test folder (this script sits in its tools folder)
$W = @{ host = "$Root\game\CodeVein\Binaries\Win64"; guest = "$Root\game2\CodeVein\Binaries\Win64" }
$stamp = Get-Date -Format 'MMdd-HHmmss'
$Out = "$Root\local\suite-$stamp.txt"
$summary = New-Object System.Collections.ArrayList
function Say([string]$s) { $line = (Get-Date -Format 'HH:mm:ss') + ' ' + $s; Write-Host $line; Add-Content -Path $Out -Value $line -Encoding utf8 }
function Note([string]$r) { [void]$summary.Add($r); Say $r }

# starting and stopping both copies (12-31: shared with stage.ps1)
. (Join-Path $PSScriptRoot 'games.ps1')
function CrashLines($who) {
    $n = Join-Path $W[$who] 'plugins\CoopNative.log'
    # the first one can be held by a leftover crash reporter: then the newer .log.1 counts
    if ((Test-Path "$n.1") -and (-not (Test-Path $n) -or (Get-Item "$n.1").LastWriteTime -gt (Get-Item $n).LastWriteTime)) { $n = "$n.1" }
    if (-not (Test-Path $n)) { return '' }
    (Select-String -Path $n -Pattern 'CRASH\? exception|ASSERT ctx' -CaseSensitive -ErrorAction SilentlyContinue | Select-Object -First 4 | ForEach-Object { $_.Line.Substring(0, [Math]::Min(200, $_.Line.Length)) }) -join ' / '
}

# ---- the settings for this run ----
$iniBak = @{}
if ($Kit) {
    if (-not $KitIni) { $KitIni = Get-ChildItem "$Root\share" -Directory | Where-Object { $_.Name -match '^seamless-coop-v0\.(\d+)-friend$' } |
            Sort-Object { [int]($_.Name -replace '^seamless-coop-v0\.(\d+)-friend$', '$1') } | Select-Object -Last 1 | ForEach-Object { Join-Path $_.FullName 'Win64\plugins\CoopNative.ini' } }
    if (-not (Test-Path $KitIni)) { Write-Host "no kit ini found ($KitIni)"; exit 1 }
    foreach ($who in 'host', 'guest') {
        $ini = Join-Path $W[$who] 'plugins\CoopNative.ini'
        $bak = "$Root\local\suite-ini-$who-$stamp.bak"
        Copy-Item $ini $bak -Force; $iniBak[$who] = $bak
        # the kit's ini, plus only what a test run cannot do without; the role lines stay the test copy's own
        $own = Get-Content $ini | Where-Object { $_ -match '^(test_mark|auto_continue|role|auto_host|auto_join)\b' }
        $lines = @(Get-Content $KitIni | Where-Object { $_ -notmatch '^(test_commands|test_mark|auto_continue|role|auto_host|auto_join)\b' }) + @('', '; suite -Kit additions', 'test_commands=1') + $own
        Set-Content -Path $ini -Value $lines -Encoding ascii
    }
    Say "settings: the kit's ini ($KitIni) + test_commands; the test inis are kept in local\suite-ini-*-$stamp.bak"
} else { Say 'settings: the test copies'' own inis' }

try {
    # (12-31) -Stage <name>: the starting saves (and mark) of that stage, tools\stage.ps1 use
    if ($Stage) { & powershell -NoProfile -ExecutionPolicy Bypass -File "$Root\tools\stage.ps1" use $Stage | ForEach-Object { Say $_ } }
    $list = $Scenarios -split ','
    StopGames
    if (-not (StartGames)) { Note 'FAIL  start: the guest did not join within 4 minutes'; throw 'no join' }
    foreach ($sc in $list) {
        if (-not ((GameProc 'host') -and (GameProc 'guest'))) {
            Say 'a game is not running -> both started fresh'
            StopGames
            if (-not (StartGames)) { Note "FAIL  $sc  (the guest did not join after the restart)"; continue }
        }
        Say "==== $sc ===="
        $before = Get-ChildItem "$Root\local\scenario-$sc-*.txt" -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }
        & powershell -NoProfile -ExecutionPolicy Bypass -File "$Root\tools\scenario.ps1" $sc | Out-Null
        $file = Get-ChildItem "$Root\local\scenario-$sc-*.txt" -ErrorAction SilentlyContinue | Where-Object { $before -notcontains $_.FullName } | Select-Object -Last 1
        if ($file) {
            $res = Get-Content $file.FullName | Where-Object { $_ -match '^\S+ (PASS|FAIL)  ' } | Select-Object -Unique
            # the results block repeats every check: keep each once
            $seen = @{}
            foreach ($r in $res) { $k = $r.Substring(9); if (-not $seen[$k]) { $seen[$k] = 1; Note "$sc | $k" } }
            if (-not $res) { Note "FAIL  $sc  (no checks ran: see $($file.Name))" }
        } else { Note "FAIL  $sc  (the scenario wrote no file)" }
        Start-Sleep -Seconds 5
        foreach ($who in 'host', 'guest') {
            if (-not (GameProc $who) -and -not ($sc -eq 'leave' -and $who -eq 'guest')) { Note "FAIL  $sc | the $who game is gone after it  (crash lines: $(CrashLines $who))" }
        }
    }
} finally {
    StopGames
    foreach ($who in $iniBak.Keys) { Copy-Item $iniBak[$who] (Join-Path $W[$who] 'plugins\CoopNative.ini') -Force; Say "the $who copy's own ini is back" }
    $p = @($summary | Where-Object { $_ -match 'PASS  ' }).Count; $f = @($summary | Where-Object { $_ -match 'FAIL  ' }).Count
    Say "==== summary: $p PASS, $f FAIL ($(if ($Kit) { 'kit settings' } else { 'test settings' })) ===="
    $summary | ForEach-Object { Say "  $_" }
    Say "written to $Out"
}
