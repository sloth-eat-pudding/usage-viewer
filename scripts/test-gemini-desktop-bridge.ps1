# Exercise retries and restarts with a deterministic desktop worker.
$ErrorActionPreference = 'Stop'
$temp = [IO.Path]::GetTempPath()
$fixture = Join-Path $temp ('gemini-bridge-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$probe.Start()
$port = $probe.LocalEndpoint.Port
$probe.Stop()
$uri = "http://127.0.0.1:$port/gemini/chat"
$origin = 'http://localhost:24000'
$request = @{sessionId=[guid]::NewGuid().ToString();requestId=[guid]::NewGuid().ToString();message='two lines' + "`n" + [char]0x5929}
function Start-Bridge {
  $proc = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$fixture\gemini-desktop-bridge.ps1`" -Port $port -Directory `"$fixture`"" -WindowStyle Hidden -PassThru
  for ($i=0;$i -lt 80;$i++) {
    if ($proc.HasExited) { throw 'Test bridge exited during startup' }
    try { $null = Invoke-WebRequest -UseBasicParsing $uri -Method Options -Headers @{Origin=$origin}; return $proc } catch { Start-Sleep -Milliseconds 100 }
  }
  $proc.Kill()
  throw 'Test bridge failed to start'
}
function Post($from) {
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($request | ConvertTo-Json -Compress))
    $r = Invoke-WebRequest -UseBasicParsing $uri -Method Post -Headers @{Origin=$from} -ContentType 'application/json' -Body $bytes
    return @{code=[int]$r.StatusCode;body=($r.Content | ConvertFrom-Json)}
  } catch { if ($_.Exception.Response) { return @{code=[int]$_.Exception.Response.StatusCode} }; throw }
}
try {
  Copy-Item (Join-Path $PSScriptRoot 'gemini-desktop-bridge.ps1') $fixture
  $worker = @'
[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$inputData = [Console]::In.ReadToEnd() | ConvertFrom-Json
[IO.File]::AppendAllText($inputData.sessionFile,'!')
$inputData.message
'@
  [IO.File]::WriteAllText((Join-Path $fixture 'gemini-desktop-turn.ps1'),$worker)
  $server = Start-Bridge
  if ((Post 'http://example.invalid').code -ne 403) { throw 'Unexpected origin accepted' }
  if ((Post $origin).code -ne 202) { throw 'New turn not accepted' }
  for ($i=0;$i -lt 50;$i++) {
    $r = Post $origin
    if ($r.code -ne 202) { break }
    Start-Sleep -Milliseconds 150
  }
  if ($r.code -ne 200 -or $r.body.text -cne $request.message) { throw 'Unicode or multiline result lost' }
  $server.Kill()
  $server.WaitForExit()
  $server = Start-Bridge
  if ((Post $origin).body.text -cne $request.message) { throw 'Restart lost result' }
  if ([IO.File]::ReadAllText((Join-Path $fixture "session-$($request.sessionId).txt")) -ne '!') { throw 'Duplicate turn submitted' }
  $request.message = 'different'
  if ((Post $origin).code -ne 409) { throw 'Conflicting retry accepted' }
  'Gemini bridge origin, Unicode, idempotency, restart and conflict checks passed.'
} finally {
  if ($server -and !$server.HasExited) { $server.Kill(); $server.WaitForExit() }
  $resolved = (Resolve-Path -LiteralPath $fixture).Path
  if ([IO.Path]::GetDirectoryName($resolved) -eq $temp.TrimEnd('\') -and [IO.Path]::GetFileName($resolved) -match '^gemini-bridge-test-[0-9a-f]{32}$') {
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }
}
