# Starting and stopping both test copies (12-31: shared by suite.ps1 and stage.ps1; dot-source it after $Root, $W and Say exist).
# Host = game through the runner with the test saves swapped in (the real saves parked and put back), guest = game2 in the Sandboxie
# box CoopGuest. No keyboard or mouse input.
function GameProc($who) { Get-Process CodeVein-Win64-Shipping -ErrorAction SilentlyContinue | Where-Object { $q = $_.Path; $q -and $q.StartsWith($W[$who], 'OrdinalIgnoreCase') } }
function StopGames {
    foreach ($who in 'guest', 'host') { foreach ($p in @(GameProc $who)) { [void]$p.CloseMainWindow() } }
    $t = 0
    while (((GameProc 'host') -or (GameProc 'guest')) -and $t -lt 15) { Start-Sleep -Seconds 2; $t++ }
    foreach ($who in 'guest', 'host') { GameProc $who | Stop-Process -Force -ErrorAction SilentlyContinue }
    # the runner puts the real saves back once the host copy has exited
    $t = 0
    do { Start-Sleep -Seconds 2; $t++; $s = Get-Content "$Root\local\runner-status.txt" -ErrorAction SilentlyContinue } while ($s -notmatch 'done|idle|error' -and $t -lt 40)
    if (Test-Path "$Root\local\REAL-SAVES-STASH") { Say "WARNING: the real saves are still parked (runner status: $s) -> tools\handler.ps1 -Cmd recover" }
}
function StartGames {
    # (12-31) only a join line written after this start counts: start-guest-box.ps1 deletes the guest's old log only once the boxed
    # Steam is up (after a reboot that took ~1.5 min), and the 12-26 log's join line made the suite start the scenarios before the
    # guest had even loaded his world
    $startedAt = Get-Date
    Remove-Item (Join-Path $W.guest 'ue4ss\UE4SS.log') -ErrorAction SilentlyContinue
    Set-Content -Path "$Root\local\trigger.txt" -Value 'run 21600 swap' -Encoding ascii
    Start-Process powershell -WindowStyle Minimized -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$Root\tools\start-guest-box.ps1"
    $t = 0; while ((Test-Path "$Root\local\trigger.txt") -and $t -lt 5) { Start-Sleep -Seconds 2; $t++ }
    if (Test-Path "$Root\local\trigger.txt") {
        Say 'the runner is not polling -> starting it'
        Start-Process powershell -WindowStyle Minimized -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$Root\tools\runner.ps1"
    }
    $log = Join-Path $W.guest 'ue4ss\UE4SS.log'
    Start-Sleep -Seconds 40
    $t = 0; $joined = $null; $again = $false
    do {
        Start-Sleep -Seconds 5; $t++
        # (I-36) the boxed game sometimes closes in its first second: its log is there, the process is not -> started once more
        if (-not $again -and (Test-Path $log) -and -not (GameProc 'guest')) {
            Start-Sleep -Seconds 3
            if (-not (GameProc 'guest')) {
                $again = $true; Say 'the guest game closed right after its start -> started once more'
                Start-Process powershell -WindowStyle Minimized -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$Root\tools\start-guest-box.ps1"
                Start-Sleep -Seconds 20
            }
        }
        $joined = Select-String -Path $log -Pattern 'CoopSeamless\] .*STATE auth=0 .*busy=0 .*multi=1' -ErrorAction SilentlyContinue | Select-Object -Last 1
        if ($joined -and $joined.Line -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') {
            if ([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null) -lt $startedAt) { $joined = $null }
        }
    } while (-not $joined -and $t -lt 40)
    if (-not $joined) { return $false }
    Start-Sleep -Seconds 45   # the guest's world settles (his item copies, the look, the spawn)
    return $true
}
