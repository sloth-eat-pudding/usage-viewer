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
    $bytes = [Text.Encoding]::UTF8.GetBytes(($request | ConvertTo-Json -Compress -Depth 4))
    $r = Invoke-WebRequest -UseBasicParsing $uri -Method Post -Headers @{Origin=$from} -ContentType 'application/json' -Body $bytes
    return @{code=[int]$r.StatusCode;body=($r.Content | ConvertFrom-Json)}
  } catch {
    $response = $_.Exception.Response
    if (!$response) { throw }
    $body = if ($response.ContentType -like 'application/json*' -and $_.ErrorDetails.Message) {
      $_.ErrorDetails.Message | ConvertFrom-Json
    }
    return @{code=[int]$response.StatusCode;body=$body}
  }
}
function Wait-TurnResult {
  for ($i=0;$i -lt 50;$i++) {
    $result = Post $origin
    if ($result.code -ne 202) { return $result }
    Start-Sleep -Milliseconds 150
  }
  throw 'Test turn did not finish.'
}
try {
  Copy-Item (Join-Path $PSScriptRoot 'gemini-desktop-bridge.ps1') $fixture
  $worker = @'
[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$inputData = [Console]::In.ReadToEnd() | ConvertFrom-Json
if ($inputData.message -ceq 'simulate unacknowledged submit') {
  throw 'Gemini did not acknowledge the send action. Check the draft in Gemini Desktop before retrying.'
}
[IO.File]::AppendAllText($inputData.sessionFile,'!')
if ($inputData.model) { "model=$($inputData.model)" }
if ($inputData.files) {
  foreach ($file in $inputData.files) {
    $digest = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file))
    '{0}:{1}' -f [IO.Path]::GetFileName($file),$digest
  }
  return
}
$inputData.message
'@
  [IO.File]::WriteAllText((Join-Path $fixture 'gemini-desktop-turn.ps1'),$worker)
  $server = Start-Bridge
  if ((Post 'http://example.invalid').code -ne 403) { throw 'Unexpected origin accepted' }
  if ((Post $origin).code -ne 202) { throw 'New turn not accepted' }
  $r = Wait-TurnResult
  if ($r.code -ne 200 -or $r.body.text -cne $request.message) { throw 'Unicode or multiline result lost' }
  $server.Kill()
  $server.WaitForExit()
  $server = Start-Bridge
  if ((Post $origin).body.text -cne $request.message) { throw 'Restart lost result' }
  if ([IO.File]::ReadAllText((Join-Path $fixture "session-$($request.sessionId).txt")) -ne '!') { throw 'Duplicate turn submitted' }
  $request.message = 'different'
  if ((Post $origin).code -ne 409) { throw 'Conflicting retry accepted' }

  $request = @{sessionId=[guid]::NewGuid().ToString();requestId=[guid]::NewGuid().ToString();message='simulate unacknowledged submit'}
  if ((Post $origin).code -ne 202) { throw 'Unacknowledged submit test request not accepted' }
  $failure = Wait-TurnResult
  $retry = Post $origin
  if ($failure.code -ne 422 -or $failure.body.status -ne 'error' -or
      $failure.body.error -notlike 'Gemini did not acknowledge the send action.*' -or
      $retry.code -ne 422 -or $retry.body.error -cne $failure.body.error) {
    throw 'Send failure was not reported consistently on polling and retry.'
  }
  $files = @(@{name='note file.txt';base64='dGVzdA=='}, @{name='image.png';base64='AAEC/w=='})
  $request = @{sessionId=[guid]::NewGuid().ToString();requestId=[guid]::NewGuid().ToString();message='read these files';model='carbon';attachments=$files}
  $uploadRequest = $request
  $request = @{sessionId=$uploadRequest.sessionId;requestId=$uploadRequest.requestId;message=$uploadRequest.message;model=$uploadRequest.model;poll=$true}
  if ((Post $origin).code -ne 404) { throw 'Unknown request was accepted as a poll' }
  $pollRequest = $request
  $request = $uploadRequest
  if ((Post $origin).code -ne 202) { throw 'Attachment turn not accepted' }
  $request = $pollRequest
  $attachmentResult = Wait-TurnResult
  $expected = "model=carbon`r`nnote file.txt:dGVzdA==`r`nimage.png:AAEC/w=="
  if ($attachmentResult.code -ne 200 -or $attachmentResult.body.text -cne $expected) { throw 'Model or attachments changed' }
  $request.model = 'neon'
  if ((Post $origin).code -ne 409) { throw 'Poll with a different model was accepted' }
  $request.model = 'Carbon'
  if ((Post $origin).code -ne 422) { throw 'Unsupported model was accepted' }
  if (@(Get-ChildItem -Path $fixture -Directory -Filter 'attachments-*').Count) { throw 'Attachment staging folder was retained' }
  $request = $uploadRequest
  $files[1].base64 = 'AAEC/A=='
  if ((Post $origin).code -ne 409) { throw 'Conflicting attachment bytes accepted' }
  $request.requestId = [guid]::NewGuid().ToString()
  $files[0].name = '../note.txt'
  if ((Post $origin).code -ne 422) { throw 'Attachment path accepted' }
  $files[0].name = 'note.txt'
  $files[0].base64 = 'not valid!'
  if ((Post $origin).code -ne 422) { throw 'Invalid attachment encoding accepted' }
  'Gemini bridge origin, Unicode, idempotency, restart, conflict, model, send failure and attachment checks passed.'
} finally {
  if ($server -and !$server.HasExited) { $server.Kill(); $server.WaitForExit() }
  $resolved = (Resolve-Path -LiteralPath $fixture).Path
  if ([IO.Path]::GetDirectoryName($resolved) -eq $temp.TrimEnd('\') -and [IO.Path]::GetFileName($resolved) -match '^gemini-bridge-test-[0-9a-f]{32}$') {
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }
}
