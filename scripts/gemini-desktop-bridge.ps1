param([int]$Port = 8766, [string]$Directory = (Join-Path $env:USERPROFILE '.usage-viewer\gemini-chat'))
$ErrorActionPreference = 'Stop'
[void][IO.Directory]::CreateDirectory($directory)
$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
$active = $null

function Save-Record($path, $record) {
  $tmp = "$path.tmp"
  [IO.File]::WriteAllText($tmp, ($record | ConvertTo-Json -Compress))
  if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, "$path.bak"); [IO.File]::Delete("$path.bak") }
  else { [IO.File]::Move($tmp, $path) }
}
function Respond($code, $body) {
  $res.StatusCode = $code
  if ($null -ne $body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Compress))
    $res.ContentType = 'application/json; charset=utf-8'
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
  }
}
function Finish-Turn {
  if (!$script:active) { return }
  $job = $script:active
  $process = $job.process
  if (!$process.HasExited -and [DateTime]::UtcNow -lt $job.deadline) { return }
  try {
    try {
      if (!$process.HasExited) {
        $process.Kill()
        throw 'Gemini desktop stopped responding. Check the conversation before sending again.'
      }
      if ($process.ExitCode -ne 0) {
        $reason = ($job.stderr.Result -split '\r?\n')[0]
        if (!$reason) { $reason = 'Gemini desktop could not complete the turn.' }
        throw $reason
      }
      $output = $job.stdout.Result.TrimEnd([char[]]"`r`n")
      if (!$output) { throw 'No complete Gemini reply was returned.' }
      $job.record.result = @{status='completed'; text=$output}
    } catch { $job.record.result = @{status='error'; error=$_.Exception.GetBaseException().Message} }
    Save-Record $job.path $job.record
  } finally { $process.Dispose(); $script:active = $null }
}
function Serve-Chat {
  $origin = $req.Headers['Origin']
  if ($origin -cnotin @('http://localhost:24000','http://127.0.0.1:24000')) { Respond 403 $null; return }
  $res.Headers['Access-Control-Allow-Origin'] = $origin
  $res.Headers['Vary'] = 'Origin'
  $res.Headers['Cache-Control'] = 'no-store'
  if ($req.Url.AbsolutePath -cne '/gemini/chat') { Respond 404 $null; return }
  if ($req.HttpMethod -eq 'OPTIONS') {
    $res.Headers['Access-Control-Allow-Methods'] = 'POST'
    $res.Headers['Access-Control-Allow-Headers'] = 'Content-Type'
    Respond 204 $null; return
  }
  if ($req.HttpMethod -ne 'POST' -or $req.ContentType -notmatch '^application/json(?:;|$)') { Respond 415 $null; return }
  if ($req.ContentLength64 -lt 1 -or $req.ContentLength64 -gt 131072) { Respond 413 $null; return }
  $reader = [IO.StreamReader]::new($req.InputStream,[Text.Encoding]::UTF8)
  try { $data = $reader.ReadToEnd() | ConvertFrom-Json } catch { Respond 400 $null; return } finally { $reader.Dispose() }
  $uuid = '^[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}$'
  if ($data.requestId -notmatch $uuid -or $data.sessionId -notmatch $uuid -or
      $data.requestId -isnot [string] -or $data.sessionId -isnot [string] -or
      $data.message -isnot [string] -or [string]::IsNullOrWhiteSpace($data.message)) { Respond 422 @{status='error';error='Expected UUID requestId, UUID sessionId, and message.'}; return }
  $id = $data.requestId.ToLowerInvariant()
  $session = $data.sessionId.ToLowerInvariant()
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $hash = [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($data.message))) } finally { $sha.Dispose() }
  $path = Join-Path $directory "request-$id.json"
  if ([IO.File]::Exists($path)) {
    $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    if ($record.hash -cne $hash -or $record.session -ne $session) { Respond 409 @{status='error';error='Request ID already used.'}; return }
    if ($record.result.status -eq 'pending' -and (!$active -or $active.path -ne $path)) {
      $record.result = @{status='error';error='Bridge restarted during this turn. Check the desktop conversation before resending.'}
      Save-Record $path $record
    }
    $code = switch ($record.result.status) { 'pending' {202} 'completed' {200} default {422} }
    Respond $code $record.result; return
  }
  if ($active) { Respond 202 @{status='pending'}; return }
  $record = @{session=$session; hash=$hash; result=@{status='pending'}}
  Save-Record $path $record
  $turnPath = Join-Path $PSScriptRoot 'gemini-desktop-turn.ps1'
  $info = [Diagnostics.ProcessStartInfo]::new('powershell.exe', "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$turnPath`"")
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
  $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.Encoding]::UTF8
  $process = [Diagnostics.Process]::Start($info)
  $script:active = @{path=$path;record=$record;process=$process;stdout=$process.StandardOutput.ReadToEndAsync()
    stderr=$process.StandardError.ReadToEndAsync();deadline=[DateTime]::UtcNow.AddMinutes(4)}
  $inputJson = @{sessionFile=(Join-Path $directory "session-$session.txt");message=$data.message} | ConvertTo-Json -Compress
  $bytes = [Text.Encoding]::UTF8.GetBytes($inputJson)
  $process.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
  $process.StandardInput.Close()
  Respond 202 $record.result
}
try {
  $next = $listener.GetContextAsync()
  while ($listener.IsListening) {
    Finish-Turn
    if (!$next.Wait(500)) { continue }
    $context = $next.Result
    $next = $listener.GetContextAsync()
    $req = $context.Request
    $res = $context.Response
    try { Serve-Chat } catch { try { Respond 503 @{status='error';error='Gemini desktop bridge unavailable.'} } catch {} }
    finally { $res.Close() }
  }
} finally {
  $listener.Close()
  if ($active) {
    if (!$active.process.HasExited) { $active.process.Kill() }
    $active.process.Dispose()
  }
}
