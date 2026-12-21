# Jeju-gyeol AI recommendation TEST server (localhost only).
# Each /api/recommend call starts one claude sub-agent (claude.exe -p) that gets prompts/system-prompt.md
# as its instruction and may only pick from data/jeju.json. Stop with Ctrl+C or by stopping this process.
param([int]$Port = 8787, [string]$Claude = '', [ValidateSet('queue', 'cli')][string]$Mode = 'queue')

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding($false)

if (-not $Claude) {
  $found = Get-ChildItem "$env:LOCALAPPDATA\Claude-Data" -Recurse -Filter 'claude.exe' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($found) { $Claude = $found.FullName }
}
if ($Mode -eq 'cli' -and (-not $Claude -or -not (Test-Path $Claude))) { Write-Host 'claude.exe not found. Pass -Claude <path>.'; exit 1 }

$promptFile = Join-Path $root 'prompts\system-prompt.md'
$dataRaw = [IO.File]::ReadAllText((Join-Path $root 'data\jeju.json'), $utf8)
$data = $dataRaw | ConvertFrom-Json
$byId = @{}
foreach ($it in $data.items) { $byId[$it.id] = $it }
$compact = ($data.items | ConvertTo-Json -Depth 6 -Compress)
$indexHtml = [IO.File]::ReadAllBytes((Join-Path $root 'public\index.html'))
$work = Join-Path $env:TEMP 'jeju-ai-test-work'
New-Item -ItemType Directory -Force $work | Out-Null

function Send($ctx, [int]$status, [byte[]]$bytes, [string]$type) {
  $ctx.Response.StatusCode = $status
  $ctx.Response.ContentType = $type
  $ctx.Response.Headers.Add('Cache-Control', 'no-store')
  $ctx.Response.ContentLength64 = $bytes.Length
  $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
}
function SendJson($ctx, [int]$status, $obj) {
  $json = $obj | ConvertTo-Json -Depth 8 -Compress
  Send $ctx $status ($utf8.GetBytes($json)) 'application/json; charset=utf-8'
}

function Ask-Agent([string]$userPrompt) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Claude
  $psi.Arguments = '-p --system-prompt-file "' + $promptFile + '" --tools "" --no-session-persistence --disable-slash-commands --setting-sources "" --output-format text'
  $psi.WorkingDirectory = $work
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = $utf8
  $psi.StandardErrorEncoding = $utf8
  $p = [System.Diagnostics.Process]::Start($psi)
  $outTask = $p.StandardOutput.ReadToEndAsync()
  $errTask = $p.StandardError.ReadToEndAsync()
  $bytes = $utf8.GetBytes($userPrompt)
  $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
  $p.StandardInput.Close()
  if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch {}; throw 'agent_timeout' }
  $out = $outTask.Result
  if ($p.ExitCode -ne 0) { Write-Host ('agent stderr: ' + $errTask.Result); throw 'agent_failed' }
  return $out
}

$queue = Join-Path $root 'queue'
New-Item -ItemType Directory -Force $queue | Out-Null
Get-ChildItem $queue -Include '*.req.json', '*.res.json' -Recurse -ErrorAction SilentlyContinue | Remove-Item -ErrorAction SilentlyContinue

# queue mode: hand the request to the sub-agent through files in queue\ and wait for its answer
function Ask-Queue([string]$userPrompt) {
  $alive = Join-Path $queue 'agent.alive'
  if (-not (Test-Path $alive) -or ((Get-Date) - (Get-Item $alive).LastWriteTime).TotalSeconds -gt 90) { throw 'agent_offline' }
  $id = [guid]::NewGuid().ToString('N').Substring(0, 10)
  $req = Join-Path $queue "$id.req.json"
  $res = Join-Path $queue "$id.res.json"
  [IO.File]::WriteAllText($req, $userPrompt, $utf8)
  $deadline = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $deadline) {
    if (Test-Path $res) {
      Start-Sleep -Milliseconds 300
      $txt = [IO.File]::ReadAllText($res, $utf8)
      if ($txt.Trim()) { Remove-Item $req, $res -ErrorAction SilentlyContinue; return $txt }
    }
    Start-Sleep -Milliseconds 400
  }
  Remove-Item $req -ErrorAction SilentlyContinue
  throw 'agent_timeout'
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Start()
Write-Host "Test server: http://localhost:$Port/   (Ctrl+C to stop)"
Write-Host "claude: $Claude"

while ($listener.IsListening) {
  $ctx = $listener.GetContext()
  try {
    $path = $ctx.Request.Url.AbsolutePath
    $method = $ctx.Request.HttpMethod
    if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
      # intro (landing) screen; read per request so edits show without a restart
      $landing = Join-Path $root 'public\landing.html'
      if (-not (Test-Path $landing)) { $landing = Join-Path $root 'public\index.html' }
      Send $ctx 200 ([IO.File]::ReadAllBytes($landing)) 'text/html; charset=utf-8'
    }
    elseif ($method -eq 'GET' -and $path -eq '/recommend') {
      Send $ctx 200 ([IO.File]::ReadAllBytes((Join-Path $root 'public\recommend.html'))) 'text/html; charset=utf-8'
    }
    elseif ($method -eq 'GET' -and $path -eq '/sample-result.json') {
      $sp = Join-Path $root 'data\sample-result.json'
      if (Test-Path $sp) { Send $ctx 200 ([IO.File]::ReadAllBytes($sp)) 'application/json; charset=utf-8' }
      else { Send $ctx 404 ($utf8.GetBytes('not found')) 'text/plain; charset=utf-8' }
    }
    elseif ($method -eq 'GET' -and $path -match '^/images/[a-z0-9-]+\.(jpg|png)$') {
      $imgPath = Join-Path $root ('public\' + $path.TrimStart('/').Replace('/', '\'))
      if (Test-Path $imgPath -PathType Leaf) {
        $ctype = 'image/jpeg'; if ($path.EndsWith('.png')) { $ctype = 'image/png' }
        Send $ctx 200 ([IO.File]::ReadAllBytes($imgPath)) $ctype
      } else { Send $ctx 404 ($utf8.GetBytes('not found')) 'text/plain; charset=utf-8' }
    }
    elseif ($method -eq 'POST' -and $path -eq '/api/recommend') {
      $sr = New-Object System.IO.StreamReader($ctx.Request.InputStream, $utf8)
      $body = $sr.ReadToEnd()
      if ($body.Length -gt 4000) { SendJson $ctx 413 @{ error = 'too_long' }; continue }
      $req = $body | ConvertFrom-Json
      $month = [int]$req.month
      if ($month -lt 1 -or $month -gt 12) { SendJson $ctx 400 @{ error = 'bad_month' }; continue }
      $senses = @($req.senses | Where-Object { $_ -in @('향', '맛', '소리', '색') })
      $region = [string]$req.region
      if ($region -and ($region -notin @('구좌', '성산·우도', '안덕', '대정', '한림', '한라산'))) { $region = '' }
      $note = [string]$req.note
      if ($note.Length -gt 200) { $note = $note.Substring(0, 200) }
      $reqObj = [ordered]@{ month = $month; senses = $senses; region = $region; note = $note }
      $userPrompt = "<요청>`n" + ($reqObj | ConvertTo-Json -Compress) + "`n</요청>`n<데이터>`n" + $compact + "`n</데이터>"
      Write-Host ("{0} request month={1} senses={2} region={3}" -f (Get-Date -Format HH:mm:ss), $month, ($senses -join ','), $region)
      $sw = [Diagnostics.Stopwatch]::StartNew()
      if ($Mode -eq 'queue') { $raw = Ask-Queue $userPrompt } else { $raw = Ask-Agent $userPrompt }
      $s = $raw.IndexOf('{'); $e = $raw.LastIndexOf('}')
      if ($s -lt 0 -or $e -le $s) { throw 'bad_agent_output' }
      $parsed = $raw.Substring($s, $e - $s + 1) | ConvertFrom-Json
      $picks = @()
      foreach ($pk in @($parsed.picks)) {
        if ($pk -and $byId.ContainsKey([string]$pk.id) -and $picks.Count -lt 3) {
          $it = $byId[[string]$pk.id]
          $picks += [ordered]@{ id = $it.id; region = $it.region; name = $it.name; type = $it.type; product = $it.product;
                                activity = $it.activity; minutes = $it.minutes; verify = $it.verify; reason = [string]$pk.reason;
                                image = $it.image; ai_image = [bool]$it.ai_image }
        }
      }
      Write-Host ("   done in {0:N1}s, {1} pick(s)" -f $sw.Elapsed.TotalSeconds, $picks.Count)
      SendJson $ctx 200 ([ordered]@{ message = [string]$parsed.message; picks = $picks })
    }
    else { Send $ctx 404 ($utf8.GetBytes('not found')) 'text/plain; charset=utf-8' }
  }
  catch {
    Write-Host ('error: ' + $_.Exception.Message)
    try { SendJson $ctx 500 @{ error = [string]$_.Exception.Message } } catch {}
  }
  finally { try { $ctx.Response.Close() } catch {} }
}
