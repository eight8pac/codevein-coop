# (12-31) the F5 debug key: while both test copies run, waits for the host's CoopDebug.restart and starts the current stage again (both
# games closed the normal way, real saves put back, fresh start). Started by stage.ps1 start; ends when the games are closed.
$Root = Split-Path $PSScriptRoot; $f = "$Root\game\CodeVein\Binaries\Win64\plugins\CoopDebug.restart"
Remove-Item $f -ErrorAction SilentlyContinue; $gone = 0
while ($gone -lt 5) {
    Start-Sleep -Seconds 1
    if (Test-Path $f) {
        Remove-Item $f -Force
        Start-Process powershell -WindowStyle Minimized -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$Root\tools\stage.ps1", 'start', (Get-Content "$Root\local\stages\current.txt")
        exit
    }
    if (Get-Process CodeVein-Win64-Shipping -ErrorAction SilentlyContinue) { $gone = 0 } else { $gone++ }
}
