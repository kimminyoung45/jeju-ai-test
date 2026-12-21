# Helper for the sub-agent: blocks until a pending request exists (or the time is up).
# Prints the full path of the oldest unanswered *.req.json, or the word IDLE.
# While waiting it refreshes agent.alive so the test server knows the sub-agent is online.
param([int]$Seconds = 480)
$q = $PSScriptRoot
$end = (Get-Date).AddSeconds($Seconds)
while ((Get-Date) -lt $end) {
  New-Item (Join-Path $q 'agent.alive') -ItemType File -Force | Out-Null
  $req = Get-ChildItem $q -Filter '*.req.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime |
    Where-Object { -not (Test-Path ($_.FullName -replace '\.req\.json$', '.res.json')) } | Select-Object -First 1
  if ($req) { Write-Output $req.FullName; exit 0 }
  Start-Sleep -Seconds 1
}
Write-Output 'IDLE'
