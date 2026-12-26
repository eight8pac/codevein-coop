# One-time full Ghidra analysis of the game exe (12-26, owner: "go ahead with ... the other two").
# A fresh project (ghidra-full\, separate from ghidra-proj\ that the quick lookups use) gets the test copy's exe imported and
# auto-analysed with the costly-but-useless analyzers off (PrepFull.java); afterwards ExportCalls.java writes every function and
# every call reference into local\callgraph\*.tsv, which tools\callgraph.py reads without Ghidra.
# Runs at below-normal priority with a 14 GB heap; expected to take hours. Log: local\callgraph\ghidra.log.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\ghidra-full.ps1
$Root = Split-Path $PSScriptRoot   # the test folder (this script sits in its tools folder)
$gh = Join-Path $Root 'tools\ghidra\ghidra_12.1.4_PUBLIC\support\analyzeHeadless.bat'
$exe = Join-Path $Root 'game\CodeVein\Binaries\Win64\CodeVein-Win64-Shipping.exe'
$out = Join-Path $Root 'local\callgraph'
$proj = Join-Path $Root 'ghidra-full'
New-Item -ItemType Directory -Force $out, $proj | Out-Null
$env:GHIDRA_HEADLESS_MAXMEM = '14G'
$env:JAVA_HOME = (Get-ChildItem (Join-Path $Root 'tools\jdk') -Directory | Select-Object -First 1).FullName
# the Ghidra scripts: tools\ghidra_scripts in the repo, native\ghidra_scripts in the test folder
$scripts = @((Join-Path $PSScriptRoot 'ghidra_scripts'), (Join-Path $Root 'native\ghidra_scripts')) | Where-Object { Test-Path (Join-Path $_ 'ExportCalls.java') } | Select-Object -First 1
$ghArgs = @($proj, 'CodeVeinFull', '-import', $exe, '-overwrite', '-scriptPath', $scripts,
    '-preScript', 'PrepFull.java', '-postScript', 'ExportCalls.java', $out, '-analysisTimeoutPerFile', '86400',
    '-log', (Join-Path $out 'ghidra.log'), '-scriptlog', (Join-Path $out 'scripts.log'))
"started $(Get-Date -Format s)" | Set-Content (Join-Path $out 'status.txt')
$p = Start-Process -FilePath $gh -ArgumentList $ghArgs -WindowStyle Minimized -PassThru
Start-Sleep -Seconds 20
# the analysis runs in the java child: below-normal priority so the games keep the CPU when they run
Get-CimInstance Win32_Process -Filter "Name='java.exe'" | Where-Object { $_.CommandLine -match 'AnalyzeHeadless' -and $_.CommandLine -match 'CodeVeinFull|ghidra-full' } |
    ForEach-Object { (Get-Process -Id $_.ProcessId).PriorityClass = 'BelowNormal'; "java pid $($_.ProcessId) at below-normal priority" }
"launcher pid $($p.Id)"
