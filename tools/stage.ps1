# Stages (12-31, owner: "create functions that automatically set the parameters and variables so that when you boot up the game,
# everything is already in place for a try out (position, story flags, etc.)"). A stage = a pair of starting saves (host + guest) at a
# known moment, plus the steps run once the guest has joined (positions, story flags, test switches), so both games start right in
# front of the thing to test. Each stage is a folder local\stages\<name>\ with stage.ini; its saves are either named there (existing
# snapshot folders) or copied into host\ and guest\ by "capture". No keyboard or mouse input: the steps are CoopProbe commands.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\stage.ps1 list
#   ... stage.ps1 use <name>                  the next start (runner swap, guest box) begins from this stage's saves; its mark too
#   ... stage.ps1 start <name>                use + start both games + wait for the join + run the stage's steps ("ready" at the end)
#   ... stage.ps1 steps <name>                only the steps (both games already running in that stage)
#   ... stage.ps1 capture <name> "<what>"     a new stage from the last run's saves (host: testsaves\SaveGames, guest: the box's own)
#   ... stage.ps1 current                     which stage the next start uses
#
# stage.ini:  what = <one line>  |  host = <SaveGames folder, relative to the test folder>  |  guest = <same for the guest box>
#             mark = x,y,z (the host's "tp" target; optional)  |  step = <host|guest> | <command> | <log line regex> | <seconds>
# Only the test copies' own saves and settings are touched: never the real install or the real saves (the runner parks those).
param([Parameter(Position = 0)][string]$Cmd = 'list', [Parameter(Position = 1)][string]$Name = '', [Parameter(Position = 2)][string]$What = '')
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot
$Stages = Join-Path $Root 'local\stages'
$W = @{ host = "$Root\game\CodeVein\Binaries\Win64"; guest = "$Root\game2\CodeVein\Binaries\Win64" }
function Say([string]$s) { Write-Host ((Get-Date -Format 'HH:mm:ss') + ' ' + $s) }

function ReadStage([string]$n) {
    $f = Join-Path $Stages "$n\stage.ini"
    if (-not (Test-Path $f)) { throw "no stage '$n' (local\stages\$n\stage.ini)" }
    $st = @{ name = $n; what = ''; host = ''; guest = ''; mark = ''; steps = @() }
    foreach ($l in Get-Content $f) {
        if ($l -match '^\s*(;|#|$)') { continue }
        if ($l -match '^\s*(what|host|guest|mark)\s*=\s*(.*?)\s*$') { $st[$Matches[1]] = $Matches[2] }
        elseif ($l -match '^\s*step\s*=\s*(host|guest)\s*\|\s*(.*?)\s*\|\s*(.*?)\s*\|\s*(\d+)\s*$') {
            $st.steps += , @($Matches[1], $Matches[2], $Matches[3], [int]$Matches[4])
        }
    }
    foreach ($k in 'host', 'guest') {
        $p = $st[$k]
        if (-not $p) { $p = "local\stages\$n\$k\SaveGames" }
        if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $Root $p }
        $st[$k] = $p
    }
    return $st
}
function Where-Save([string]$dir) {
    $f = Get-ChildItem $dir -Recurse -Filter 'GameData_Slot*.sav' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $f) { return '(no save)' }
    ((& python -I "$Root\tools\savediff.py" $f.FullName --where) -join ' ')
}
function UseStage($st) {
    foreach ($k in 'host', 'guest') { if (-not (Test-Path (Join-Path $st[$k] '*'))) { throw "stage $($st.name): no $k saves in $($st[$k])" } }
    $stamp = Get-Date -Format 'MMdd-HHmmss'
    foreach ($pair in @(@('testsave-base.txt', $st.host), @('guestbox-base.txt', $st.guest))) {
        $pf = Join-Path $Root "local\$($pair[0])"
        if (Test-Path $pf) { Copy-Item $pf "$pf.bak-$stamp" -Force }
        $rel = $pair[1]; if ($rel.StartsWith($Root + '\')) { $rel = $rel.Substring($Root.Length + 1) }
        Set-Content -Path $pf -Value $rel -Encoding ascii -NoNewline
    }
    if ($st.mark) {
        foreach ($k in 'host', 'guest') {
            $ini = Join-Path $W[$k] 'plugins\CoopNative.ini'
            $txt = [System.IO.File]::ReadAllText($ini)
            if ($txt -match '(?m)^test_mark=.*$') { $txt = [regex]::Replace($txt, '(?m)^test_mark=[^\r\n]*', "test_mark=$($st.mark)") } else { $txt += "`r`ntest_mark=$($st.mark)`r`n" }
            [System.IO.File]::WriteAllText($ini, $txt)
        }
    }
    Set-Content -Path (Join-Path $Stages 'current.txt') -Value $st.name -Encoding ascii -NoNewline
    Say "stage $($st.name): the next start begins from host $($st.host) / guest $($st.guest)$(if ($st.mark) { ", mark $($st.mark)" })"
}
function LogLen($who) { $p = Join-Path $W[$who] 'ue4ss\UE4SS.log'; if (Test-Path $p) { (Get-Item $p).Length } else { 0 } }
function NewLines($who, [long]$from) {
    $p = Join-Path $W[$who] 'ue4ss\UE4SS.log'
    if (-not (Test-Path $p)) { return @() }
    $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
    try { if ($from -gt $fs.Length) { $from = 0 }; $fs.Seek($from, 'Begin') | Out-Null; return (New-Object System.IO.StreamReader($fs)).ReadToEnd() -split "`r?`n" } finally { $fs.Close() }
}
function RunSteps($st) {
    $bad = 0
    foreach ($s in $st.steps) {
        $who, $c, $expect, $secs = $s
        $from = LogLen $who
        Add-Content -Path (Join-Path $W[$who] 'plugins\CoopProbe.cmd') -Value $c -Encoding ascii
        Say "[$who] > $c"
        $t0 = Get-Date; $hit = $null
        while (-not $hit -and ((Get-Date) - $t0).TotalSeconds -lt $secs) {
            Start-Sleep -Milliseconds 700
            $hit = NewLines $who $from | Where-Object { $_ -match $expect } | Select-Object -First 1
        }
        if ($hit) { Say ("[$who]   " + ($hit -replace '^\[[^\]]*\]\s*', '')) } else { Say "[$who]   (nothing matching '$expect' within $secs s)"; $bad++ }
    }
    return $bad
}

switch ($Cmd) {
    'list' {
        $cur = Get-Content (Join-Path $Stages 'current.txt') -ErrorAction SilentlyContinue
        foreach ($d in Get-ChildItem $Stages -Directory -ErrorAction SilentlyContinue | Sort-Object Name) {
            $st = ReadStage $d.Name
            Say ("{0}{1}: {2} ({3} step(s){4})" -f $(if ($d.Name -eq $cur) { '* ' } else { '  ' }), $d.Name, $st.what, $st.steps.Count, $(if ($st.mark) { ", mark $($st.mark)" } else { '' }))
        }
    }
    'current' { Say "next start: stage $(Get-Content (Join-Path $Stages 'current.txt') -ErrorAction SilentlyContinue) | host base $(Get-Content (Join-Path $Root 'local\testsave-base.txt')) | guest base $(Get-Content (Join-Path $Root 'local\guestbox-base.txt'))" }
    'use' { UseStage (ReadStage $Name) }
    'steps' { $st = ReadStage $Name; $b = RunSteps $st; Say "stage $Name steps done ($b without their log line)" }
    'start' {
        $st = ReadStage $Name
        UseStage $st
        . (Join-Path $PSScriptRoot 'games.ps1')
        StopGames
        if (-not (StartGames)) { Say "stage ${Name}: the guest did not join within 4 minutes"; exit 1 }
        Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$PSScriptRoot\debugwatch.ps1"   # the F5 key
        $b = RunSteps $st
        Say "stage $Name ready: $($st.what)$(if ($b) { " ($b step(s) without their log line)" })"
    }
    'capture' {
        if (-not $Name) { throw 'capture needs a name' }
        if (Get-Process CodeVein-Win64-Shipping -ErrorAction SilentlyContinue) { throw 'close both games first (the saves are written when a game quits)' }
        $dir = Join-Path $Stages $Name
        if (Test-Path $dir) { throw "stage '$Name' exists already" }
        $ld = [Environment]::GetFolderPath('LocalApplicationData'); $pd = [Environment]::GetFolderPath('UserProfile')
        $box = 'C:\Sandbox\' + $env:USERNAME + '\CoopGuest\user\current' + $ld.Substring($pd.Length) + '\CodeVein\Saved\SaveGames'
        $src = @{ host = (Join-Path $Root 'testsaves\SaveGames'); guest = $box }
        foreach ($k in 'host', 'guest') {
            New-Item -ItemType Directory -Force (Join-Path $dir $k) | Out-Null
            Copy-Item $src[$k] (Join-Path $dir $k) -Recurse
        }
        $lines = @("; captured $(Get-Date -Format 'yyyy-MM-dd HH:mm') from the last run's saves", "what = $What",
            "; host: $(Where-Save (Join-Path $dir 'host\SaveGames'))", "; guest: $(Where-Save (Join-Path $dir 'guest\SaveGames'))")
        Set-Content -Path (Join-Path $dir 'stage.ini') -Value $lines -Encoding ascii
        Say "stage $Name captured: $What"; $lines | Select-Object -Skip 2 | ForEach-Object { Say "  $_" }
    }
    default { Say "unknown: $Cmd (list | current | use | start | steps | capture)"; exit 1 }
}
