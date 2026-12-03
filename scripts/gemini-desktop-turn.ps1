param([string]$SessionFile, [string]$Message)
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
if (!$SessionFile) {
  $inputData = [Console]::In.ReadToEnd() | ConvertFrom-Json
  $SessionFile = $inputData.sessionFile
  $Message = $inputData.message
}
$lock = [Threading.Mutex]::new($false, 'Local\UsageViewer.GeminiDesktopTurn')
try { $acquired = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
if (!$acquired) { throw 'Another desktop turn is still active.' }
try {
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$windows = @(Get-Process Gemini -ErrorAction SilentlyContinue | Where-Object MainWindowHandle -ne 0)
if ($windows.Count -ne 1) { throw 'Open one signed-in Gemini desktop window.' }
$root = [Windows.Automation.AutomationElement]::FromHandle($windows[0].MainWindowHandle)
$desc = [Windows.Automation.TreeScope]::Descendants
function Named($parent, $name) {
  $parent.FindFirst($desc, [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name))
}
function Controls($parent, $type) {
  $parent.FindAll($desc, [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, $type))
}
function ValueOf($element) { $element.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value }
function Invoke-Control($element) { $element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function AppDocument {
  foreach ($doc in (Controls $root ([Windows.Automation.ControlType]::Document))) {
    if ($doc.Current.Name -like '*Google Gemini*' -and (ValueOf $doc) -match '^https://gemini\.google\.com/app(?:$|/)') { return $doc }
  }
  throw 'The Gemini conversation is unavailable.'
}
function Wait-Until($test, $seconds, $failure) {
  $until = [DateTime]::UtcNow.AddSeconds($seconds)
  do {
    $result = & $test
    if ($result) { return $result }
    Start-Sleep -Milliseconds 350
  } while ([DateTime]::UtcNow -lt $until)
  throw $failure
}
function Test-BlankValue($value) {
  (($value -replace '\s+', ' ').Trim()) -match '^(?:問問 Gemini(?: encrypted)?|)$'
}
function Ready-Composer($doc, $allowedDraft) {
  $field = Named $doc '請輸入 Gemini 提示詞'
  if (!$field) { throw 'Gemini composer unavailable (Traditional Chinese UI required).' }
  if (Named $doc '停止回覆') { throw 'Gemini is still generating a reply.' }
  $value = (ValueOf $field) -replace '\r\n?', "`n"
  if (!(Test-BlankValue $value)) {
    if (!$allowedDraft -or $value -cne $allowedDraft) { throw 'Gemini has a different unsent draft.' }
  } elseif (Named $doc '傳送訊息') {
    throw 'Gemini already has a draft or attachment.'
  }
  return $field
}
$doc = AppDocument
$url = if (Test-Path -LiteralPath $SessionFile) { [IO.File]::ReadAllText($SessionFile) }
$text = $Message -replace '\r\n?', "`n"
$currentUrl = ValueOf $doc
$atNewChat = $currentUrl.TrimEnd('/') -ceq 'https://gemini.google.com/app' -and [bool](Named $doc '你想從哪裡著手？')
$allowedDraft = if (($url -and $currentUrl -ceq $url) -or (!$url -and $atNewChat)) { $text }
$null = Ready-Composer $doc $allowedDraft
if ($url) {
  if ((ValueOf $doc) -ne $url) {
    $link = Controls $doc ([Windows.Automation.ControlType]::Hyperlink) | Where-Object {
      try { (ValueOf $_) -eq $url } catch { $false }
    } | Select-Object -First 1
    if (!$link) { throw 'The linked Gemini conversation is not visible in the sidebar.' }
    Invoke-Control $link
  }
  $null = Wait-Until { (ValueOf (AppDocument)) -eq $url } 10 'Could not select the linked Gemini conversation.'
} elseif (!$atNewChat) {
  $newChat = Controls $doc ([Windows.Automation.ControlType]::Hyperlink) | Where-Object {
    $_.Current.Name -ceq '新對話' -and (ValueOf $_) -ceq 'https://gemini.google.com/app'
  } | Select-Object -First 1
  if (!$newChat) { throw 'Gemini sidebar new conversation control is unavailable.' }
  Invoke-Control $newChat
  $null = Wait-Until { (ValueOf (AppDocument)).TrimEnd('/') -eq 'https://gemini.google.com/app' -and (Named (AppDocument) '你想從哪裡著手？') } 10 'New Gemini conversation did not open.'
}
$doc = AppDocument
$expectedUrl = ValueOf $doc
if (($url -and $expectedUrl -cne $url) -or (!$url -and $expectedUrl.TrimEnd('/') -cne 'https://gemini.google.com/app')) {
  throw 'Gemini conversation changed before typing.'
}
$field = Ready-Composer $doc $text
$previous = @(Controls $doc ([Windows.Automation.ControlType]::Group) | Where-Object { $_.Current.AutomationId -like 'model-response-message-content*' } | ForEach-Object {$_.Current.AutomationId})
if (Test-BlankValue (ValueOf $field)) {
  $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($text)
}
$send = Wait-Until {
  $currentDoc = AppDocument
  if ((ValueOf $currentDoc) -cne $expectedUrl) { throw 'Gemini conversation changed before send.' }
  $button = Named $currentDoc '傳送訊息'
  if ($button -and $button.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and $button.Current.IsEnabled) {
    return $button
  }
} 12 'Gemini did not expose an enabled send button.'
$doc = AppDocument
$field = Named $doc '請輸入 Gemini 提示詞'
if (!$field -or (ValueOf $doc) -cne $expectedUrl -or ((ValueOf $field) -replace '\r\n?', "`n") -cne $text) {
  throw 'Gemini conversation or draft changed before send.'
}
Invoke-Control $send
$null = Wait-Until {
  try { $currentDoc = AppDocument } catch { return }
  if (Named $currentDoc '停止回覆') { return $true }
  $composer = Named $currentDoc '請輸入 Gemini 提示詞'
  $composer -and (Test-BlankValue (ValueOf $composer)) -and !(Named $currentDoc '傳送訊息')
} 8 'Gemini did not acknowledge the send action. Check the draft in Gemini Desktop before retrying.'
$answer = Wait-Until {
  $doc = AppDocument
  $current = ValueOf $doc
  if ($url -and $current -ne $url) { throw 'Gemini conversation changed during the request.' }
  if ($current -notmatch '^https://gemini\.google\.com/app/[a-zA-Z0-9_-]+$') { return }
  # Fetch the turn markers in one UIA cache operation. Individual provider
  # round trips for every sidebar item can stall a busy Electron window.
  $cache = [Windows.Automation.CacheRequest]::new()
  $cache.Add([Windows.Automation.AutomationElement]::NameProperty)
  $cache.Add([Windows.Automation.AutomationElement]::AutomationIdProperty)
  $cache.Add([Windows.Automation.AutomationElement]::ControlTypeProperty)
  $scope = $cache.Activate()
  try { $items = $doc.FindAll($desc, [Windows.Automation.Condition]::TrueCondition) }
  finally { $scope.Dispose() }
  $turn = $null
  $response = $null
  $finished = $false
  foreach ($item in $items) {
    $name = $item.Cached.Name
    if ($name -like '你說了 *') { $turn = $name.Substring(4); $response = $null; $finished = $false }
    if ($turn -and $item.Cached.AutomationId -like 'model-response-message-content*' -and $previous -notcontains $item.Cached.AutomationId) { $response = $item }
    if ($response -and $name -eq '重做' -and $item.Cached.ControlType -eq [Windows.Automation.ControlType]::Button) { $finished = $true }
  }
  if (!$turn -or ($turn -replace '\s+',' ').Trim() -cne ($Message -replace '\s+',' ').Trim()) { return }
  if (!(Test-Path -LiteralPath $SessionFile)) {
    $tmp = "$SessionFile.tmp"
    [IO.File]::WriteAllText($tmp, $current)
    [IO.File]::Move($tmp, $SessionFile)
  }
  if ([IO.File]::ReadAllText($SessionFile) -ne $current) { throw 'Gemini conversation changed.' }
  if ($finished) {
    $parts = @(Controls $response ([Windows.Automation.ControlType]::Text) | ForEach-Object {$_.Current.Name} | Where-Object {$_})
    if (!$parts.Count) { throw 'Gemini finished without a readable text reply.' }
    return ($parts -join "`n")
  }
} 180 'Gemini timed out; check the desktop conversation before sending again.'
$answer
} finally { $lock.ReleaseMutex(); $lock.Dispose() }
