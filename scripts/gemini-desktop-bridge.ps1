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
function Digest([byte[]]$bytes) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { [Convert]::ToBase64String($sha.ComputeHash($bytes)) } finally { $sha.Dispose() }
}
function Read-Attachments($attachments) {
  if ($null -eq $attachments) { return }
  if ($attachments -isnot [array] -or $attachments.Count -gt 10) { throw 'Expected at most 10 attachments.' }
  $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $size = 0
  foreach ($file in $attachments) {
    $name = $file.name
    if ($name -isnot [string] -or [string]::IsNullOrWhiteSpace($name) -or $name.Length -gt 120 -or
        $name -match '[<>:"/\\|?*\x00-\x1f]|[ .]$|^(?:CON(?:IN\$|OUT\$)?|PRN|AUX|NUL|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3])(?:\.|$)' -or
        !$names.Add($name)) { throw 'Expected unique attachment filenames without paths or reserved characters.' }
    if ([IO.Path]::GetExtension($name) -notmatch '^\.(?:bmp|csv|docx?|gif|heic|heif|html?|jpe?g|json|log|md|pdf|png|pptx?|rtf|svg|tiff?|tsv|txt|webp|xlsx?|xml|ya?ml|c|cpp|cs|go|h|java|js|kt|php|ps1|py|rb|rs|sh|sql|ts)$') {
      throw 'Unsupported Gemini attachment file type.'
    }
    if ($file.base64 -isnot [string]) { throw 'Expected base64 attachment content.' }
    try { $bytes = [Convert]::FromBase64String($file.base64) } catch { throw 'Invalid base64 attachment content.' }
    $size += $bytes.Length
    if (!$bytes.Length -or $size -gt 10MB) { throw 'Attachments must be nonempty and total no more than 10 MiB.' }
    @{name=$name; bytes=$bytes; hash=(Digest $bytes)}
  }
}
function Remove-StagedAttachments($folder) {
  if (!$folder -or ![IO.Directory]::Exists($folder)) { return }
  try {
    if ([IO.File]::GetAttributes($folder) -band [IO.FileAttributes]::ReparsePoint) { return }
    foreach ($file in [IO.Directory]::EnumerateFiles($folder)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($folder)
  } catch { Write-Warning 'Gemini attachment temporary files could not be removed.' }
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
        $process.WaitForExit()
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
  } finally {
    $process.Dispose()
    Remove-StagedAttachments $job.folder
    $script:active = $null
  }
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
  if ($req.ContentLength64 -lt 1 -or $req.ContentLength64 -gt 14MB) { Respond 413 $null; return }
  $reader = [IO.StreamReader]::new($req.InputStream,[Text.Encoding]::UTF8)
  try { $data = $reader.ReadToEnd() | ConvertFrom-Json } catch { Respond 400 $null; return } finally { $reader.Dispose() }
  $uuid = '^[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}$'
  if ($data.requestId -notmatch $uuid -or $data.sessionId -notmatch $uuid -or
      $data.requestId -isnot [string] -or $data.sessionId -isnot [string] -or
      $data.message -isnot [string] -or [string]::IsNullOrWhiteSpace($data.message)) { Respond 422 @{status='error';error='Expected UUID requestId, UUID sessionId, and message.'}; return }
  $id = $data.requestId.ToLowerInvariant()
  $session = $data.sessionId.ToLowerInvariant()
  if ($null -ne $data.model -and ($data.model -isnot [string] -or
      $data.model -cnotin @('auto', 'hydrogen', 'neon', 'carbon'))) {
    Respond 422 @{status='error';error='Unsupported Gemini model.'}; return
  }
  $model = [string]$data.model
  $pollOnly = $data.poll -is [bool] -and $data.poll
  if ($pollOnly -and $null -ne $data.attachments) { Respond 422 @{status='error';error='A poll does not include attachments.'}; return }
  try { $attachments = @(Read-Attachments $data.attachments) }
  catch { Respond 422 @{status='error';error=$_.Exception.Message}; return }
  $messageBytes = [Text.Encoding]::UTF8.GetBytes($data.message)
  if ($messageBytes.Length -gt 131072 -or (!$attachments.Count -and $req.ContentLength64 -gt 131072)) { Respond 413 $null; return }
  $messageHash = Digest $messageBytes
  $hash = $messageHash
  if ($attachments.Count) {
    $parts = @($hash) + @($attachments | ForEach-Object { @($_.name, $_.hash) })
    $hash = Digest ([Text.Encoding]::UTF8.GetBytes(($parts -join "`n")))
  }
  $path = Join-Path $directory "request-$id.json"
  if ([IO.File]::Exists($path)) {
    $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    $savedHash = if ($pollOnly -and $record.messageHash) { $record.messageHash } else { $record.hash }
    if ($savedHash -cne $hash -or $record.session -ne $session -or [string]$record.model -cne $model) {
      Respond 409 @{status='error';error='Request ID already used.'}; return
    }
    if ($record.result.status -eq 'pending' -and (!$active -or $active.path -ne $path)) {
      $record.result = @{status='error';error='Bridge restarted during this turn. Check the desktop conversation before resending.'}
      Save-Record $path $record
    }
    $code = switch ($record.result.status) { 'pending' {202} 'completed' {200} default {422} }
    Respond $code $record.result; return
  }
  if ($pollOnly) { Respond 404 @{status='error';error='Request has not been accepted.'}; return }
  if ($active) { Respond 202 @{status='pending'}; return }
  $record = @{session=$session; hash=$hash; messageHash=$messageHash; model=$model; result=@{status='pending'}}
  Save-Record $path $record
  $turnPath = Join-Path $PSScriptRoot 'gemini-desktop-turn.ps1'
  $info = [Diagnostics.ProcessStartInfo]::new('powershell.exe', "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$turnPath`"")
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
  $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.Encoding]::UTF8
  $folder = $null
  $process = $null
  try {
    $files = @()
    if ($attachments.Count) {
      $folder = Join-Path $directory ('attachments-' + [guid]::NewGuid().ToString('N'))
      [void][IO.Directory]::CreateDirectory($folder)
      $files = @(foreach ($attachment in $attachments) {
        $file = Join-Path $folder $attachment.name
        [IO.File]::WriteAllBytes($file,$attachment.bytes)
        $file
      })
    }
    $process = [Diagnostics.Process]::Start($info)
    $job = @{path=$path;record=$record;process=$process;stdout=$process.StandardOutput.ReadToEndAsync()
      stderr=$process.StandardError.ReadToEndAsync();deadline=[DateTime]::UtcNow.AddMinutes(4);folder=$folder}
    $inputJson = @{sessionFile=(Join-Path $directory "session-$session.txt");message=$data.message;files=$files;model=$model} | ConvertTo-Json -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($inputJson)
    $process.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
    $process.StandardInput.Close()
    $script:active = $job
  } catch {
    if ($process) {
      try { if (!$process.HasExited) { $process.Kill(); $process.WaitForExit() } } finally { $process.Dispose() }
    }
    Remove-StagedAttachments $folder
    $record.result = @{status='error';error='Could not start the Gemini desktop turn.'}
    Save-Record $path $record
    Respond 422 $record.result; return
  }
  Respond 202 $record.result
}
try {
  foreach ($folder in [IO.Directory]::EnumerateDirectories($directory, 'attachments-*')) {
    if ([IO.Path]::GetFileName($folder) -cmatch '^attachments-[a-f0-9]{32}$') { Remove-StagedAttachments $folder }
  }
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
    if (!$active.process.HasExited) { $active.process.Kill(); $active.process.WaitForExit() }
    $active.process.Dispose()
    Remove-StagedAttachments $active.folder
  }
}
