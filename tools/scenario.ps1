# Scripted in-game tests (12-26, owner: "go ahead with the scripted in-game tests").
# Drives the two test copies on this PC (host = game, guest = game2 in the Sandboxie box) only through CoopProbe's own command
# files (plugins\CoopProbe.cmd, test_commands=1): no keyboard or mouse input. Each step writes one command to one PC and waits for
# a line in that PC's UE4SS.log (written after the step started). The result of every check is PASS or FAIL, and the whole run is
# written to local\scenario-<name>-<time>.txt next to the log excerpts.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\scenario.ps1 <scenario>      (join | marks | items | ladder | wipe | wipe2 | bosskill | ridge | all)
#
# The games must be running and the guest must have joined (the script checks that first).
param([string]$Scenario = 'all')
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot   # the test folder (this script sits in its tools folder)
$PC = @{
    host  = @{ Win64 = "$Root\game\CodeVein\Binaries\Win64" }
    guest = @{ Win64 = "$Root\game2\CodeVein\Binaries\Win64" }
}
$stamp = Get-Date -Format 'MMdd-HHmmss'
$Out = "$Root\local\scenario-$Scenario-$stamp.txt"
$results = New-Object System.Collections.ArrayList

function Say([string]$s) { $line = (Get-Date -Format 'HH:mm:ss') + ' ' + $s; Write-Host $line; Add-Content -Path $Out -Value $line -Encoding utf8 }
function LogPath($who) { Join-Path $PC[$who].Win64 'ue4ss\UE4SS.log' }
function LogLen($who) { (Get-Item (LogPath $who)).Length }
function NewLines($who, [long]$from) {
    $p = LogPath $who
    $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
    try {
        if ($from -gt $fs.Length) { $from = 0 }
        $fs.Seek($from, 'Begin') | Out-Null
        $sr = New-Object System.IO.StreamReader($fs)
        return $sr.ReadToEnd() -split "`r?`n"
    } finally { $fs.Close() }
}
function Send($who, [string]$cmd) {
    Add-Content -Path (Join-Path $PC[$who].Win64 'plugins\CoopProbe.cmd') -Value $cmd -Encoding ascii
}
# (12-31, owner: "check up after 10 seconds to see if something is stuck ... not only a waste of time but also a waste of
# resources") the guard: every wait looks every 3 s whether the run can still succeed: both games running, and (in scenarios where no
# death is part of the test, $script:GuardDeath) the host not dead. Once it trips, every later step returns at once and the run ends
# with one FAIL naming the reason, instead of sitting out 150 s / 300 s timeouts.
$script:Abort = $null; $script:GuardDeath = $false; $script:GuardAt = Get-Date 0; $script:GuardFrom = 0
function GuardCheck {
    if ($script:Abort) { return $true }
    if (((Get-Date) - $script:GuardAt).TotalSeconds -lt 3) { return $false }
    $script:GuardAt = Get-Date
    $n = @(Get-Process CodeVein-Win64-Shipping -ErrorAction SilentlyContinue).Count
    if ($n -lt 2) { $script:Abort = "a game is gone ($n running)" }
    elseif ($script:GuardDeath) {
        $d = NewLines 'host' $script:GuardFrom | Where-Object { $_ -match 'host death: |lost boss fight: we died' } | Select-Object -First 1
        if ($d) { $script:Abort = 'the host died: ' + ($d -replace '^\[[^\]]*\]\s*\[Lua\]\s*\[CoopProbe\]\s*', '') }
    }
    if ($script:Abort) { Say "STUCK: $($script:Abort) -> the rest of this run is skipped"; return $true }
    return $false
}
function GuardOn([bool]$deaths) { $script:GuardDeath = $deaths; $script:GuardFrom = LogLen 'host' }
# one step: send a command (or none), wait for a line matching $expect on that PC, at most $timeout seconds
function Step($who, [string]$cmd, [string]$expect, [int]$timeout = 20, [string]$label = '') {
    if ($script:Abort) { return $null }
    $from = LogLen $who
    if ($cmd) { Send $who $cmd; Say "[$who] > $cmd" }
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalSeconds -lt $timeout) {
        Start-Sleep -Milliseconds 700
        if (GuardCheck) { if ($cmd) { Send $who 't_stop' }; return $null }
        $hit = NewLines $who $from | Where-Object { $_ -match $expect } | Select-Object -First 1
        if ($hit) {
            $text = $hit -replace '^\[[^\]]*\]\s*', ''
            Say "[$who]   $text"
            return $text
        }
    }
    Say "[$who]   (nothing matching '$expect' within $timeout s)"
    return $null
}
# wait for a line matching $expect written since byte $from of that PC's log (lines already there count), at most $timeout seconds
function Since($who, [long]$from, [string]$expect, [int]$timeout = 20) {
    if ($script:Abort) { return $null }
    $t0 = Get-Date
    do {
        if (GuardCheck) { return $null }
        $hit = NewLines $who $from | Where-Object { $_ -match $expect } | Select-Object -First 1
        if ($hit) {
            $text = $hit -replace '^\[[^\]]*\]\s*', ''
            Say "[$who]   $text"
            return $text
        }
        Start-Sleep -Milliseconds 700
    } while (((Get-Date) - $t0).TotalSeconds -lt $timeout)
    Say "[$who]   (nothing matching '$expect' within $timeout s)"
    return $null
}
# (12-31) any log of a PC (CoopNative.log for the screen watch) from a byte offset
# (2027-01-01) a crashed game can still hold CoopNative.log: the next one then writes CoopNative.log.1 (false FAILs) -> the newer of the two
function NewerLog($who, [string]$file) {
    $p = Join-Path $PC[$who].Win64 $file
    if ((Test-Path "$p.1") -and (-not (Test-Path $p) -or (Get-Item "$p.1").LastWriteTime -gt (Get-Item $p).LastWriteTime)) { "$p.1" } else { $p }
}
function FileLen($who, [string]$file) { $p = NewerLog $who $file; if (Test-Path $p) { (Get-Item $p).Length } else { 0 } }
function FileLines($who, [string]$file, [long]$from) {
    $p = NewerLog $who $file
    if (-not (Test-Path $p)) { return @() }
    $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
    try {
        if ($from -gt $fs.Length) { $from = 0 }
        $fs.Seek($from, 'Begin') | Out-Null
        return (New-Object System.IO.StreamReader($fs)).ReadToEnd() -split "`r?`n"
    } finally { $fs.Close() }
}
# (12-31) the jank watch (CoopProbe "jank:" lines, jank_watch=1) and the screen watch (CoopNative "screen:" lines, screen_watch=1)
# of both PCs since JankFrom: listed in the scenario's file, counted per kind. Report only for now: what is normal is learnt first.
function JankFrom { @{ host = @((LogLen 'host'), (FileLen 'host' 'plugins\CoopNative.log')); guest = @((LogLen 'guest'), (FileLen 'guest' 'plugins\CoopNative.log')) } }
function JankReport([string]$what, $jf) {
    foreach ($who in 'host', 'guest') {
        $j = @(NewLines $who $jf[$who][0] | Where-Object { $_ -match 'CoopProbe\] .*jank: (hover|fall|pop|flash) ' } | ForEach-Object { $_ -replace '^\[[^\]]*\]\s*\[Lua\]\s*\[CoopProbe\]\s*', '' })
        $sc = @(FileLines $who 'plugins\CoopNative.log' $jf[$who][1] | Where-Object { $_ -match '^\S+ screen: ' })
        $kinds = @{}
        foreach ($l in $j) { if ($l -match 'jank: (\w+) ') { $kinds[$Matches[1]] = 1 + [int]$kinds[$Matches[1]] } }
        $cuts = @($sc | Where-Object { $_ -match 'a cut' }).Count
        $sum = (($kinds.Keys | Sort-Object | ForEach-Object { "$_ $($kinds[$_])" }) -join ', ')
        Say "JANK [$who] during ${what}: $(if ($sum) { $sum } else { 'none' }); screen changes $($sc.Count) ($cuts cut(s))"
        $j | Select-Object -First 30 | ForEach-Object { Say "  [$who] $_" }
        $sc | Select-Object -First 30 | ForEach-Object { Say "  [$who] $_" }
    }
}
function Check([string]$name, [bool]$ok, [string]$detail) {
    $r = if ($ok) { 'PASS' } else { 'FAIL' }
    [void]$results.Add("$r  $name  ($detail)")
    Say "$r  $name  ($detail)"
}

# ---- preflight: both games running, the guest in the session ----
$running = @(Get-Process CodeVein-Win64-Shipping -ErrorAction SilentlyContinue)
if ($running.Count -lt 2) { Say "both games must be running ($($running.Count) found)"; exit 1 }
$g = Step 'guest' 't_state' 'test: state:' 15
if (-not $g -or $g -notmatch 'role 1') { Say 'the guest instance is not in the host''s session (role 1) -> stop'; exit 1 }
$h = Step 'host' 't_state' 'test: state:' 15
Say "scenario $Scenario starts"

function AllLines($who, [string]$file = 'ue4ss\UE4SS.log') {
    $p = Join-Path $PC[$who].Win64 $file
    # (2027-01-02) the newer of CoopNative.log and .log.1: a leftover crash reporter held the first, the crash check read an old log
    if ((Test-Path "$p.1") -and (-not (Test-Path $p) -or (Get-Item "$p.1").LastWriteTime -gt (Get-Item $p).LastWriteTime)) { $p = "$p.1" }
    if (-not (Test-Path $p)) { return @() }
    $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
    try { return (New-Object System.IO.StreamReader($fs)).ReadToEnd() -split "`r?`n" } finally { $fs.Close() }
}
function Scenario-Join {
    # what the logs since the games' start say about the join: both PCs see two players, the guest's look went out, his own item
    # copies are placed, the host's lobby is private and its group number is set, no crash lines
    $g = Step 'guest' 't_state' 'test: state:' 15
    $h = Step 'host' 't_state' 'test: state:' 15
    $gs = AllLines 'guest' | Where-Object { $_ -match 'CoopProbe\] .*STATE role=1 ' } | Select-Object -Last 1
    $hs = AllLines 'host' | Where-Object { $_ -match 'CoopProbe\] .*STATE role=3 ' } | Select-Object -Last 1
    Check 'join: the guest is in the session (role 1, two players)' ($gs -match 'players=\[[^\]]*,[^\]]*\]') "$gs"
    Check 'join: the host sees two players' ($hs -match 'players=\[[^\]]*,[^\]]*\]') "$hs"
    $look = AllLines 'guest' | Where-Object { $_ -match 'look: our (first|new) character' } | Select-Object -Last 1
    Check 'join: the guest''s own look was sent' ([bool]$look) "$look"
    $items = AllLines 'guest' | Where-Object { $_ -match 'items \(own save\): .*own copies: [1-9]\d* spawned|own copy\(ies\) handed' } | Select-Object -Last 1
    Check 'join: the guest''s own item copies are placed' ([bool]$items) "$items"
    $lobby = AllLines 'host' 'plugins\CoopNative.log' | Where-Object { $_ -match 'private lobby' } | Select-Object -Last 1
    Check 'join: the host''s lobby carries the group number' ([bool]$lobby) "$lobby"
    foreach ($who in 'host', 'guest') {
        $cr = AllLines $who 'plugins\CoopNative.log' | Where-Object { $_ -cmatch 'CRASH\? exception|ASSERT ctx' } | Select-Object -First 1
        Check "join: no crash lines on the $who" (-not $cr) "$cr"
    }
}
function Scenario-Items {
    GuardOn $true
    # the guest names the nearest item orb of his world, the host goes there and brings him; he presses it
    $loc = Step 'guest' 't_itemloc' 'test: itemloc:' 15
    if ($loc -notmatch 'itemloc: (-?\d+) (-?\d+) (-?\d+)') { Check 'guest item' $false "no item orb in his world: $loc"; return }
    $ix, $iy, $iz = $Matches[1], $Matches[2], $Matches[3]
    Step 'host' ("t_gotoxy {0} {1} {2}" -f $Matches[1], $Matches[2], $Matches[3]) 'test: gotoxy:' 15 | Out-Null
    Start-Sleep -Seconds 2
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 6   # the guest's copies come every 2 s once his world has settled
    # the host's game decides where characters stand: the host puts him onto the orb (his own teleport is taken back)
    $pg = Step 'host' ("t_putguest {0} {1} {2}" -f $ix, $iy, $iz) 'test: putguest: \d+ of' 15
    Start-Sleep -Seconds 2
    $mv = Step 'guest' 't_item' 'test: item: (moving|FAIL)' 15
    $p = Step 'guest' '' 'test: item: .*button' 10
    $res = Step 'guest' '' 'test: item result:' 15
    Say "guest move: $mv"
    Check 'guest item: the game lets him press it' ($p -match 'button true') "$p"
    Check 'guest item: his press picks it up' ($res -match '-> PASS') "$res"
    Check 'host placed him on the orb' ($pg -match ' 1 of 1 placed') "$pg"
    $nat = NewLines 'guest' 0 | Where-Object { $_ -match 'guest buttons:' } | Select-Object -Last 1
    Say "guest native: $nat"
}
function Scenario-Ladder {
    GuardOn $true
    # the host kicks the sliding ladder down from its top (the press from the top binding area), then puts the guest into the
    # ladder's bottom binding area; the guest presses the ladder (the climb: Levarh's greyed prompt on the kicked-down ladder)
    Step 'host' 't_goto SlidingLadderBase' 'test: goto:' 15 | Out-Null
    Start-Sleep -Seconds 1
    $top = Step 'host' 't_ladder top' 'test: ladder top:|test: ladder: FAIL' 15
    $hk = Step 'host' '' 'test: ladder:' 10
    $hr = Step 'host' '' 'test: ladder result:' 15
    Start-Sleep -Seconds 4   # the slide
    $bot = Step 'host' 't_ladderloc bottom' 'test: ladderloc:' 10
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 5
    if ($bot -match 'ladderloc: (-?\d+) (-?\d+) (-?\d+)') {
        $pg = Step 'host' ("t_putguest {0} {1} {2}" -f $Matches[1], $Matches[2], $Matches[3]) 'test: putguest: \d+ of' 15
        Start-Sleep -Seconds 2
    }
    $gp = Step 'guest' 't_ladder' 'test: ladder:' 15
    $gr = Step 'guest' '' 'test: ladder result:' 15
    Say "host at the top: $top / ladder bottom: $bot / guest placed: $pg"
    Check 'host ladder: the game lets him kick it' ($hk -match 'button true') "$hk"
    Check 'host ladder: the kick slides it down' ($hr -match '-> PASS') "$hr"
    Check 'guest ladder: the game lets him press it' ($gp -match '-> PASS') "$gp"
    Check 'guest ladder: his press puts him on it' ($gr -match '-> PASS') "$gr"
}
function Scenario-Wipe {
    # host to the boss mark, guest beside it, the fight starts (walk-in), both die; then: the respawn, the area reset, the guest back
    # the test switch auto_boss_hp1 (boss at 1 health) ends the fight in seconds: off for this scenario (CoopProbe reads the ini at
    # every check), the file put back afterwards
    $hini = Join-Path $PC.host.Win64 'plugins\CoopNative.ini'
    $iniOrig = [System.IO.File]::ReadAllText($hini)
    if ($iniOrig -match 'auto_boss_hp1=1') { [System.IO.File]::WriteAllText($hini, ($iniOrig -replace 'auto_boss_hp1=1', 'auto_boss_hp1=0')); Say 'auto_boss_hp1 off for the wipe' }
    try { Wipe-Steps } finally { [System.IO.File]::WriteAllText($hini, $iniOrig) }
}
function Scenario-Wipe2 {
    # (12-31, I-23 = Levarh #6 point 1) two wipes in a row; in the second the guest's true death comes 0.3 s before the host's death
    # (the order that left the fight on for good: his body was still there when the game chose the host's respawn path)
    $hini = Join-Path $PC.host.Win64 'plugins\CoopNative.ini'
    $iniOrig = [System.IO.File]::ReadAllText($hini)
    if ($iniOrig -match 'auto_boss_hp1=1') { [System.IO.File]::WriteAllText($hini, ($iniOrig -replace 'auto_boss_hp1=1', 'auto_boss_hp1=0')); Say 'auto_boss_hp1 off for the wipes' }
    try {
        Say '---- first wipe ----'
        Wipe-Steps 't_wipe' 'first wipe: '
        Step 'host' 't_mark' 'MARK \S+ \(' 15 | Out-Null
        Start-Sleep -Seconds 8
        Say '---- second wipe (the guest 0.3 s before the host) ----'
        $from = LogLen 'host'
        Wipe-Steps 't_wipe 0.3' 'second wipe: '
        $nr = NewLines 'host' $from | Where-Object { $_ -match 'lost boss fight: NOT reset' } | Select-Object -First 1
        Check 'second wipe: no "NOT reset" warning' (-not $nr) "$nr"
        # a mark on both PCs: the last 15 s of readings and (frame_rec=1) frames, for the review
        Step 'host' 't_mark' 'MARK \S+ \(' 15 | Out-Null
    } finally { [System.IO.File]::WriteAllText($hini, $iniOrig) }
}
# (01-01, owner: "skip cutscenes to save up on time") the arena's story scene, skipped as a player would (the game's own skip) once it
# has played for 4 s; no scene within 10 s (seen before, or the boss beaten) = nothing to do
function SkipArenaScene([long]$from) {
    $s = Since 'host' $from 'story scene: our game started' 10
    if (-not $s) { return }
    Start-Sleep -Seconds 4
    Step 'host' 't_skip' 'test: skip:' 10 | Out-Null
}
# (01-01) the guest's walk through the boss wall. Right after the arena's first story scene the wall lets him through only with a dash
# (owner 12-26), which the test walk cannot do; without the scene walking is enough. So: 12 s, and if he stands at the wall one wipe and
# both walk in again. The host (standing still beside the boss meanwhile) would die alone otherwise
function GuestWalkIn {
    $gw = Step 'guest' 't_walkin 12' 'test: walkin: (done|FAIL)' 20
    if ($gw -match '\((inside the arena|at the arena)') { return $gw }
    Say 'the guest is held at the wall after the scene (a dash would be needed) -> one wipe, then both walk in again'
    $guard = $script:GuardDeath
    GuardOn $false
    $f = LogLen 'host'
    Step 'host' 't_wipe' 'test: wipe:' 15 | Out-Null
    Since 'host' $f 'STATE role=3 .*boss=0 .*players=\[[^\]:]*:ok(,[^\]:]*:ok)+\]' 60 | Out-Null
    Start-Sleep -Seconds 3
    Step 'host' 'tp' 'tp \(' 15 | Out-Null
    Start-Sleep -Seconds 3
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 4
    Step 'host' 't_walkin 40' 'test: walkin: (done|FAIL)' 45 | Out-Null
    if ($guard) { GuardOn $true }
    return (Step 'guest' 't_walkin 40' 'test: walkin: (done|FAIL)' 45)
}
function Scenario-Leave {
    # (01-01, I-24 / I-26) the guest closes his game window (the window's own close, as the X does): his game must save before it goes.
    # Last scenario of a run: his game is closed afterwards
    # (01-01 12:53) after the ladder test he hangs on the ladder, where the game cannot save: first back on the ground beside the host
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 4
    $f0 = GuestSaveFile; $t0 = Get-Date
    Say "guest save before: $(SaveWhere $f0)"
    $n = Join-Path $PC.guest.Win64 'plugins\CoopNative.log'
    $w = Get-Content $n | Where-Object { $_ -match 'guest save: our game window .* watched' } | Select-Object -Last 1
    Check 'leave: the guest game watches its window' ([bool]$w) "$w"
    $p = Get-Process CodeVein-Win64-Shipping | Where-Object { $_.Path -and $_.Path.StartsWith($PC.guest.Win64, 'OrdinalIgnoreCase') }
    $from = FileLen 'guest' 'plugins\CoopNative.log'
    Say "window close sent: $($p.CloseMainWindow())"
    $gone = $p.WaitForExit(30000)
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $l = @(FileLines 'guest' 'plugins\CoopNative.log' $from | Where-Object { $_ -match 'guest save:' })
    $l | ForEach-Object { Say "  guest: $_" }
    Check 'leave: he saves because the window closes' ([bool]($l -match 'window is being closed -> our game saves now')) "$($l | Select-Object -First 1)"
    Check 'leave: the save was on disk before the window closed' ([bool]($l -match 'our save is written')) "$($l | Select-Object -Last 1)"
    $f1 = GuestSaveFile
    Check 'leave: a newer save file' ($f1 -and $f1.LastWriteTime -gt $t0) "$(SaveWhere $f1)"
    Check 'leave: his game closed by itself' $gone "after $secs s"
}
function Scenario-Wipe3 {
    # (01-01) the host goes down for good first and watches, the guest falls 10 s later: nobody respawned before lostfight_spectate
    $hini = Join-Path $PC.host.Win64 'plugins\CoopNative.ini'
    $iniOrig = [System.IO.File]::ReadAllText($hini)
    if ($iniOrig -match 'auto_boss_hp1=1') { [System.IO.File]::WriteAllText($hini, ($iniOrig -replace 'auto_boss_hp1=1', 'auto_boss_hp1=0')) }
    try { Wipe-Steps 't_wipe -20' 'host first: ' } finally { [System.IO.File]::WriteAllText($hini, $iniOrig) }
}
function Scenario-Wipe4 {
    # (01-01, I-35) the guest goes down for good first and watches, the host 6 s later: the guest gets the game's death screen too
    $hini = Join-Path $PC.host.Win64 'plugins\CoopNative.ini'
    $iniOrig = [System.IO.File]::ReadAllText($hini)
    if ($iniOrig -match 'auto_boss_hp1=1') { [System.IO.File]::WriteAllText($hini, ($iniOrig -replace 'auto_boss_hp1=1', 'auto_boss_hp1=0')) }
    $from = FileLen 'guest' 'plugins\CoopNative.log'
    try { Wipe-Steps 't_wipe guest 20' 'guest first: ' } finally { [System.IO.File]::WriteAllText($hini, $iniOrig) }
    Start-Sleep -Seconds 4
    $l = @(FileLines 'guest' 'plugins\CoopNative.log' $from)
    $f = $l | Where-Object { $_ -match 'deathfade: the game' } | Select-Object -Last 1
    Check 'guest first: the guest gets the death screen' ([bool]$f) "$f"
    $u = $l | Where-Object { $_ -match 'unfade: RequestUnfade' } | Select-Object -Last 1
    Check 'guest first: his death screen ends' ([bool]$u) "$u"
    $m = $l | Where-Object { $_ -match 'message MultiplayText_(0[15][1-7]0) shown' -and $_ -notmatch '_0550' } | Select-Object -First 1
    Check 'guest first: no message that co-op ends' (-not $m) "$m"
}
function Wipe-Steps([string]$wipeCmd = 't_wipe', [string]$tag = '') {
    GuardOn $false
    $jf = JankFrom
    Step 'host' 'tp' 'tp \(' 15 | Out-Null
    Start-Sleep -Seconds 3
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 4
    # the game counts a player as inside (EBossAreaState All = 2 once everyone is) when he walks through the boss wall, not when he is
    # teleported past it: t_walkin on each PC walks its own character through it with the game's own movement. Host first: a guest's
    # own wall blocks him until the host's character is inside the arena (12-26: profile GEZ_BossWallAfter on the guest's game while
    # the host's is open; BossWallBase:OnActorHit lets him through after that). Entering plays the area's story scene (about 50 s);
    # the guest keeps walking into the wall meanwhile, as a player following the host would, up to 150 s
    $from = LogLen 'host'
    $gfrom = LogLen 'guest'
    $wk = Step 'host' 't_walkin 40' 'test: walkin: (done|FAIL)' 60
    SkipArenaScene $from
    $gw = GuestWalkIn
    Say "walk-in: host $wk / guest $gw"
    NewLines 'guest' $gfrom | Where-Object { $_ -match 'test: walkin: (blocked|moving again|our character is now)' } |
        ForEach-Object { Say ("  guest walk: " + ($_ -replace '^\[[^\]]*\]\s*', '')) }
    Check ($tag + 'host walked into the arena') ($wk -match '\((inside the arena|at the arena)') "$wk"
    Check ($tag + 'guest walked into the arena after the host') ($gw -match '\((inside the arena|at the arena)') "$gw"
    # then the fight (lines since the walk-in count: it may have started while the guest walked); with the wall watch on, the fight
    # is the arena's phase 1+, else BossAreaState All; up to 5 minutes, the story scenes met on the way are logged
    $wallWatch = (Get-Content (Join-Path $PC['host'].Win64 'plugins\CoopNative.ini') -Raw) -match '(?m)^boss_wall_watch=1'
    $fightRe = if ($wallWatch) { 'boss wall: .*enable true \| arena \S+ active true phase [1-9]' } else { 'STATE role=3 .*boss=2' }
    $fight = Since 'host' $from $fightRe 300
    $scenes = NewLines 'host' $from | Where-Object { $_ -match 'story scene: our game started (\S+)' } | ForEach-Object { $Matches[1] }
    Say "story scenes on the way: $($scenes -join ', ')"
    if (-not $fight) {
        $st = NewLines 'host' $from | Where-Object { $_ -match 'CoopProbe\] .*STATE role=3' } | Select-Object -Last 1
        Check ($tag + 'boss fight started') $false "no boss=2 within 5 minutes; last: $st"; return
    }
    Check ($tag + 'boss fight started') $true "$fight"
    # EBossAreaState: None 0 / Partial 1 (some players inside) / All 2 (all inside). A guest brought in by a teleport is not
    # counted; one who walked in through the wall should be
    $all = Since 'host' $from 'CoopProbe\] .*STATE role=3 .*boss=2' 20
    Check ($tag + 'both players count as inside the arena (BossAreaState All)') ([bool]$all) "$all"
    $from = LogLen 'host'
    $w = Step 'host' $wipeCmd 'test: wipe:' 15
    Say "wipe: $w"
    # counted from the wipe (the death screen takes about 33 s before the lost fight is noticed, 12-26); "alive" needs boss=0 so a
    # line from before the deaths cannot count
    if ($all) {
        $lost = Since 'host' $from 'lost boss fight: we died and nobody else is alive' 90
        Check ($tag + 'wipe noticed as a lost fight') ([bool]$lost) "$lost"
    }
    $reset = Since 'host' $from 'lost boss fight: the boss area is reset|STATE role=3 .*boss=0' 120
    $alive = Since 'host' $from 'STATE role=3 .*boss=0 .*players=\[[^\]:]*:ok(,[^\]:]*:ok)+\]' 150
    $back = NewLines 'host' $from | Where-Object { $_ -match 'revive: after the lost boss fight|group respawn for .* done|spawn queue: .* done' } | Select-Object -Last 1
    Check ($tag + 'boss area reset after the respawn') ([bool]$reset) "$reset"
    Check ($tag + 'both players alive again (no softlock)') ([bool]$alive) "$alive"
    Say "the guest came back through: $back"
    Step 'host' 't_state' 'test: state:' 15 | Out-Null
    Step 'guest' 't_state' 'test: state:' 15 | Out-Null
    JankReport 'the wipe' $jf
}

function Scenario-Marks {
    # (12-31) the mark (mark_key on a player's PC; t_mark here): a MARK line with the same tag on both PCs, and on each PC its mark file
    # (the last seconds of the jank watch's readings) and its screen file (CoopNative's screen samples)
    foreach ($who in 'host', 'guest') {
        $other = if ($who -eq 'host') { 'guest' } else { 'host' }
        $of = LogLen $other
        $m = Step $who 't_mark' 'MARK \S+ \(' 15
        $tag = if ($m -match 'MARK (\S+) \(') { $Matches[1] } else { '' }
        $o = if ($tag) { Since $other $of ('MARK ' + [regex]::Escape($tag) + ' ') 15 } else { $null }
        Check "mark from the ${who}: logged there" ([bool]$tag) "$m"
        Check "mark from the ${who}: the same mark on the $other" ([bool]$o) "$o"
        Start-Sleep -Seconds 2
        foreach ($onPc in $who, $other) {
            $f = Join-Path $PC[$onPc].Win64 "plugins\mark-$tag.txt"; $sf = Join-Path $PC[$onPc].Win64 "plugins\mark-$tag-screen.txt"
            $n = if ($tag -and (Test-Path $f)) { @(Get-Content $f).Count } else { 0 }
            $sn = if ($tag -and (Test-Path $sf)) { @(Get-Content $sf).Count } else { 0 }
            Check "mark from the ${who}: files on the $onPc" ($n -gt 10 -and $sn -gt 10) "mark file $n lines, screen file $sn lines"
        }
    }
    $jr = Step 'host' 't_jank' 'test: jank:' 10
    $jg = Step 'guest' 't_jank' 'test: jank:' 10
    Check 'jank watch on, on both PCs' ($jr -match 'watch on' -and $jg -match 'watch on') "host: $jr / guest: $jg"
    foreach ($who in 'host', 'guest') {
        $sw = FileLines $who 'plugins\CoopNative.log' 0 | Where-Object { $_ -match 'screen watch: (our window|a copy|no copy)' } | Select-Object -First 3
        $sw | ForEach-Object { Say "[$who] $_" }
        Check "screen watch reads the $who's window" ([bool]($sw | Where-Object { $_ -match 'our window \d+x\d+' })) (($sw | Select-Object -First 1) -as [string])
    }
}
function Scenario-Ridge {
    # (12-31, the cutscene benchmark; start from the stage ridge-preboss) the Ridge boss with the guest: the boss intro, the fight (the
    # boss at 1 health once the guest is inside; the partner finishes it), the post-boss scene, the memory (skipped twice as the owner
    # did: first to Mia seeing Nicola, then out), the scene after it. During each scene the guest tries to walk (t_move), as the owner
    # did in the Ridge tests. The scene watch (who is in the shot, who moves) and the frames of both PCs (frame_rec=1) show whether his
    # character shows or moves in the host's scenes; every other jank line is listed too. Contact sheets of every recorded scene at the end.
    $hini = Join-Path $PC.host.Win64 'plugins\CoopNative.ini'
    $iniOrig = [System.IO.File]::ReadAllText($hini)
    if ($iniOrig -match 'auto_boss_hp1=1') { [System.IO.File]::WriteAllText($hini, ($iniOrig -replace 'auto_boss_hp1=1', 'auto_boss_hp1=0')) }
    try { Ridge-Steps $hini $iniOrig } finally { [System.IO.File]::WriteAllText($hini, $iniOrig) }
}
function GuestWalksInScene([string]$label, [long]$hfrom, [int]$wait = 60) {
    # the next scene on the host's PC (its scene watch line), then the guest walks for 6 s
    $sc = Since 'host' $hfrom 'scene watch: a scene took our camera' $wait
    if (-not $sc) { Say "  (${label}: no scene on the host within $wait s)"; return $false }
    Start-Sleep -Seconds 2
    Step 'guest' 't_move 6' 'test: move: done' 15 | Out-Null
    return $true
}
function Ridge-Steps([string]$hini, [string]$iniOrig) {
    GuardOn $true
    $jf = JankFrom
    $hstart = LogLen 'host'; $gstart = LogLen 'guest'
    Step 'host' 'tp' 'tp \(' 15 | Out-Null
    Start-Sleep -Seconds 3
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 4
    $hf = LogLen 'host'
    $wk = Step 'host' 't_walkin 40' 'test: walkin: (done|FAIL)' 60
    $intro = GuestWalksInScene 'boss intro' $hf 30
    $gw = Step 'guest' 't_walkin 150' 'test: walkin: (done|FAIL)' 170
    Check 'Ridge: host walked into the arena' ($wk -match '\((inside the arena|at the arena)') "$wk"
    Check 'Ridge: the boss intro played on the host' $intro ''
    Check 'Ridge: guest walked into the arena after the host' ($gw -match '\((inside the arena|at the arena)') "$gw"
    [System.IO.File]::WriteAllText($hini, $iniOrig)
    Say 'auto_boss_hp1 on again: the boss goes to 1 health'
    $hf = LogLen 'host'
    $post = GuestWalksInScene 'post-boss scene' $hf 240
    Check 'Ridge: the boss died and the post-boss scene played' $post ''
    $mem = Since 'guest' $gstart 'scene relay: host says CoopMemoryStart' 240
    Check 'Ridge: the memory started for both' ([bool]$mem) "$mem"
    if ($mem) {
        Start-Sleep -Seconds 15
        Step 'guest' 't_move 5' 'test: move: done' 15 | Out-Null
        $hf = LogLen 'host'
        Step 'host' 't_skipmem' 'test: skipmem:' 15 | Out-Null
        $mia = GuestWalksInScene 'memory scene (Mia sees Nicola)' $hf 40
        Check 'Ridge: the first memory skip played the Mia scene' $mia ''
        # (12-31 10:05: SkipCurrentMuseum while the Mia scene still played crashed the host's game: the memory level went while its
        # sequence ran. A player can only skip the scene there.) The scene's own skip first, as a player's press, then the memory's
        $end = Since 'host' $hf 'scene watch: .* ended after' 20
        if (-not $end) {
            Step 'host' 't_skip' 'test: skip:' 15 | Out-Null
            $end = Since 'host' $hf 'scene watch: .* ended after' 40
        }
        Check 'Ridge: the Mia scene ended (by itself or by its skip)' ([bool]$end) "$end"
        Start-Sleep -Seconds 3
        $hf = LogLen 'host'
        Step 'host' 't_skipmem' 'test: skipmem:' 15 | Out-Null
        $after = GuestWalksInScene 'scene after the memory' $hf 90
        Check 'Ridge: the second skip left the memory and the next scene played' $after ''
        Since 'host' $hf 'scene watch: .* ended after' 120 | Out-Null
    }
    Start-Sleep -Seconds 5
    Step 'host' 't_state' 'test: state:' 15 | Out-Null
    Step 'guest' 't_state' 'test: state:' 15 | Out-Null
    foreach ($who in 'host', 'guest') {
        NewLines $who $(if ($who -eq 'host') { $hstart } else { $gstart }) | Where-Object { $_ -match 'scene watch: |test: move: done|test: skip' } |
            ForEach-Object { Say ("[$who] " + ($_ -replace '^\[[^\]]*\]\s*\[Lua\]\s*\[CoopProbe\]\s*', '')) }
    }
    JankReport 'the Ridge run' $jf
    # contact sheets of every scene recorded in this run, both PCs
    foreach ($who in 'host', 'guest') {
        $fd = Join-Path $PC[$who].Win64 'plugins\frames'
        $tags = NewLines $who $(if ($who -eq 'host') { $hstart } else { $gstart }) | Where-Object { $_ -match 'frames -> plugins\\frames\\(scene-\S+)' } | ForEach-Object { $Matches[1] }
        foreach ($t in ($tags | Select-Object -Unique)) {
            $dir = Join-Path $fd $t
            if (Test-Path $dir) { & python -I "$Root\tools\frames.py" $dir --every 2 | ForEach-Object { Say "[$who] sheet $_" } }
        }
    }
}
# the guest's newest game save in the Sandboxie box (his slot), and where it puts him (savediff --where: the spot, the last Mistle)
function GuestSaveFile {
    $ld = [Environment]::GetFolderPath('LocalApplicationData'); $pd = [Environment]::GetFolderPath('UserProfile')
    $d = 'C:\Sandbox\' + $env:USERNAME + '\CoopGuest\user\current' + $ld.Substring($pd.Length) + '\CodeVein\Saved\SaveGames'
    Get-ChildItem $d -Recurse -Filter 'GameData_Slot*.sav' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
}
function SaveWhere($f) {
    if (-not $f) { return '(no save file)' }
    "$($f.Name) written $($f.LastWriteTime.ToString('MM-dd HH:mm:ss')): " + ((& python -I "$Root\tools\savediff.py" $f.FullName --where) -join ' ')
}
function Scenario-BossKill {
    # (12-31, PR #5 test + release priority 3) host and guest walk into the arena; the test switch auto_boss_hp1 (test inis) kills the
    # boss 5 s into the fight. Then: what the guest's CoopProgress wrote (boss reward, story position, flags), whether his game saved
    # after those writes (PR #5: CoopProgress asks CoopProbe's guest save) and where his save puts him (the spot and the last Mistle)
    $hini = Join-Path $PC.host.Win64 'plugins\CoopNative.ini'
    $iniOrig = [System.IO.File]::ReadAllText($hini)
    if ($iniOrig -notmatch '(?m)^auto_boss_hp1=1') { Check 'boss kill' $false 'auto_boss_hp1=1 is not set in the host ini'; return }
    # (12-31) the boss at 1 health only once the guest is inside (12-31 08:10: it died 8 s into the fight, the guest still outside his wall)
    [System.IO.File]::WriteAllText($hini, ($iniOrig -replace 'auto_boss_hp1=1', 'auto_boss_hp1=0'))
    try { BossKill-Steps $hini $iniOrig } finally { [System.IO.File]::WriteAllText($hini, $iniOrig) }
}
function BossKill-Steps([string]$hini, [string]$iniOrig) {
    GuardOn $true
    $jf = JankFrom
    $f0 = GuestSaveFile
    Say "guest save before: $(SaveWhere $f0)"
    $from = LogLen 'host'; $gfrom = LogLen 'guest'
    Step 'host' 'tp' 'tp \(' 15 | Out-Null
    Start-Sleep -Seconds 3
    Step 'host' 'bringspawn' 'spawn queue: bringspawn for .* done' 25 | Out-Null
    Start-Sleep -Seconds 4
    $wk = Step 'host' 't_walkin 40' 'test: walkin: (done|FAIL)' 60
    SkipArenaScene $from
    $gw = GuestWalkIn
    Check 'host walked into the arena' ($wk -match '\((inside the arena|at the arena)') "$wk"
    Check 'guest walked into the arena after the host' ($gw -match '\((inside the arena|at the arena)') "$gw"
    [System.IO.File]::WriteAllText($hini, $iniOrig)
    Say 'auto_boss_hp1 on again: the boss goes to 1 health'
    # the guest's own copy of the arena gives the rewards on its last phase (CoopProgress step 2), and moves his story to the kill
    $rw = Since 'guest' $gfrom 'CoopProgress\] .*GUEST (give |already given)' 300
    Check 'guest: CoopProgress handled the boss reward' ([bool]$rw) "$rw"
    $pg = Since 'guest' $gfrom 'CoopProgress\] .*GUEST progress \d+ -> Boss_' 30
    Check 'guest: his story position moved to the boss kill' ([bool]$pg) "$pg"
    # the save after the kill: story scenes after it may hold it (CoopProbe waits up to 120 s for a settled world)
    # (requests within 3 s share one save: its reason lists them all, "CoopProgress: progress e01700, reward ..., progress Boss_St02")
    $sv = Since 'guest' $gfrom 'guest save: (our game saves now .*CoopProgress: .*(reward|progress Boss_)|given up)' 200
    Check 'guest: his game saved after the boss reward' ($sv -match 'saves now') "$sv"
    Start-Sleep -Seconds 4
    NewLines 'guest' $gfrom | Where-Object { $_ -match 'guest save:|CoopProgress\] .*GUEST (give|progress|flag|save)' } |
        ForEach-Object { Say ("  guest: " + ($_ -replace '^\[[^\]]*\]\s*', '')) }
    $f1 = GuestSaveFile
    $w1 = SaveWhere $f1
    Say "guest save after: $w1"
    Check 'guest: the save file was written after the kill' ($f1 -and (-not $f0 -or $f1.LastWriteTime -gt $f0.LastWriteTime)) "$w1"
    if ($f1) { $keep = "$Root\local\bosskill-$stamp-guest.sav"; Copy-Item $f1.FullName $keep -Force; Say "copy: $keep" }
    Step 'guest' 't_state' 'test: state:' 15 | Out-Null
    Step 'host' 't_state' 'test: state:' 15 | Out-Null
    JankReport 'the boss kill' $jf
}

switch ($Scenario) {
    'join'   { Scenario-Join }
    'items'  { Scenario-Items }
    'ladder' { Scenario-Ladder }
    'wipe'   { Scenario-Wipe }
    'wipe2'  { Scenario-Wipe2 }
    'wipe3'  { Scenario-Wipe3 }
    'wipe4'  { Scenario-Wipe4 }
    'bosskill' { Scenario-BossKill }
    'marks'  { Scenario-Marks }
    'leave'  { Scenario-Leave }
    'ridge'  { Scenario-Ridge }
    'all'    { Scenario-Join; Scenario-Marks; Scenario-Items; Scenario-Ladder; Scenario-Wipe; Scenario-BossKill }
    default  { Say "unknown scenario $Scenario"; exit 1 }
}
if ($script:Abort) { Check 'the run was not stuck' $false $script:Abort }
Say '---- results ----'
$results | ForEach-Object { Say $_ }
Say "written to $Out"
