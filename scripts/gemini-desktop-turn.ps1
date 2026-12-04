param([string]$SessionFile, [string]$Message)
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$files = @()
$model = $null
if (!$SessionFile) {
  $inputData = [Console]::In.ReadToEnd() | ConvertFrom-Json
  $SessionFile = $inputData.sessionFile
  $Message = $inputData.message
  $model = $inputData.model
  if ($inputData.files) { $files = @($inputData.files) }
}
$lock = [Threading.Mutex]::new($false, 'Local\UsageViewer.GeminiDesktopTurn')
try { $acquired = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
if (!$acquired) { throw 'Another desktop turn is still active.' }
try {
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,WindowsBase
$windows = @(Get-Process Gemini -ErrorAction SilentlyContinue | Where-Object MainWindowHandle -ne 0)
if ($windows.Count -ne 1) { throw 'Open one signed-in Gemini desktop window.' }
$window = $windows[0].MainWindowHandle
$root = [Windows.Automation.AutomationElement]::FromHandle($window)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class GeminiDesktopWindow {
    [StructLayout(LayoutKind.Sequential)]
    struct Point {
        public int X, Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MouseInput {
        public int X, Y;
        public uint Data, Flags, Time;
        public UIntPtr ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Input {
        public uint Type;
        public MouseInput Mouse;
    }

    static readonly int[] HeldKeys = { 0x01, 0x02, 0x10, 0x11, 0x12, 0x5B, 0x5C };
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr window, int command);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y,
        int width, int height, uint flags);
    [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr window, uint command);
    [DllImport("user32.dll")] static extern bool IsChild(IntPtr parent, IntPtr child);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern uint SendInput(uint count, Input[] events, int size);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr window, uint flags);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SendMessageTimeout(IntPtr window, uint message, IntPtr param, string text,
        uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool PostMessage(IntPtr window, uint message, IntPtr param, IntPtr value);

    public static bool IsForeground(IntPtr window) {
        return window != IntPtr.Zero && GetForegroundWindow() == window;
    }

    public static void RequestForeground(IntPtr window) {
        if (IsForeground(window)) return;
        if (IsIconic(window)) ShowWindowAsync(window, 9); // SW_RESTORE
        SetForegroundWindow(window);
    }

    public static bool RaiseForClick(IntPtr window) {
        const uint NoSize = 0x0001, NoMove = 0x0002, NoActivate = 0x0010, NoOwnerZOrder = 0x0200;
        return SetWindowPos(window, IntPtr.Zero, 0, 0, 0, 0, NoSize | NoMove | NoActivate | NoOwnerZOrder);
    }

    public static bool OwnsDialog(IntPtr owner, IntPtr dialog) {
        const uint GwOwner = 4;
        return dialog != IntPtr.Zero && GetWindow(dialog, GwOwner) == owner;
    }

    public static void Click(IntPtr window, int x, int y, bool activate) {
        const uint Root = 2, Move = 0x0001, LeftDown = 0x0002, LeftUp = 0x0004,
            RightDown = 0x0008, RightUp = 0x0010, VirtualDesktop = 0x4000, Absolute = 0x8000;
        const int SwapButtons = 23, VirtualLeft = 76, VirtualTop = 77, VirtualWidth = 78, VirtualHeight = 79;
        // UI Automation supplies physical screen coordinates.
        IntPtr dpi = SetThreadDpiAwarenessContext(new IntPtr(-4)); // Per-monitor aware v2
        try {
            int left = GetSystemMetrics(VirtualLeft), top = GetSystemMetrics(VirtualTop);
            int width = GetSystemMetrics(VirtualWidth), height = GetSystemMetrics(VirtualHeight);
            bool swap = GetSystemMetrics(SwapButtons) != 0;
            var point = new Point { X = x, Y = y };
            if (window == IntPtr.Zero || x < left || y < top || x - left >= width || y - top >= height ||
                GetAncestor(WindowFromPoint(point), Root) != window)
                throw new InvalidOperationException("The Gemini click target is no longer unobstructed.");
            var move = new MouseInput {
                X = (int)((2L * (x - left) + 1) * 32768 / width),
                Y = (int)((2L * (y - top) + 1) * 32768 / height),
                Flags = Move | VirtualDesktop | Absolute
            };
            Send(window, new[] {
                new Input { Mouse = move },
                new Input { Mouse = new MouseInput { Flags = swap ? RightDown : LeftDown } },
                new Input { Mouse = new MouseInput { Flags = swap ? RightUp : LeftUp } }
            }, !activate);
        } finally {
            if (dpi != IntPtr.Zero) SetThreadDpiAwarenessContext(dpi);
        }
    }

    static void Send(IntPtr window, Input[] events, bool requireForeground) {
        foreach (int key in HeldKeys) {
            if (GetAsyncKeyState(key) < 0)
                throw new InvalidOperationException("Release mouse buttons and modifier keys before using Gemini Desktop.");
        }
        if (requireForeground && !IsForeground(window))
            throw new InvalidOperationException("Gemini Desktop lost the foreground. Check the draft before retrying.");
        if (SendInput((uint)events.Length, events, Marshal.SizeOf(typeof(Input))) != events.Length)
            throw new InvalidOperationException("Windows did not accept all Gemini input. Check the draft before retrying.");
    }

    public static void OpenFiles(IntPtr owner, IntPtr dialog, IntPtr edit, IntPtr button, string selection) {
        const uint WmSetText = 0x000C, AbortIfHung = 2, BmClick = 0x00F5;
        if (!IsForeground(dialog) || !OwnsDialog(owner, dialog) ||
            !IsChild(dialog, edit) || !IsChild(dialog, button))
            throw new InvalidOperationException("The Gemini file picker is no longer active.");
        IntPtr result;
        if (SendMessageTimeout(edit, WmSetText, IntPtr.Zero, selection, AbortIfHung, 2000, out result) == IntPtr.Zero ||
            result == IntPtr.Zero)
            throw new InvalidOperationException("Could not enter files in the Gemini file picker.");
        if (!IsForeground(dialog) || !PostMessage(button, BmClick, IntPtr.Zero, IntPtr.Zero))
            throw new InvalidOperationException("Could not confirm files in the Gemini file picker.");
    }
}
'@
$desc = [Windows.Automation.TreeScope]::Descendants
function Named($parent, $name) {
  $parent.FindFirst($desc, [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name))
}
function Controls($parent, $type) {
  $parent.FindAll($desc, [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, $type))
}
function ValueOf($element) { $element.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value }
function Invoke-Control($element) { $element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click-GeminiControl($doc, $control, [switch]$activate) {
  $point = [Windows.Point]::new(0, 0)
  if (!$control.TryGetClickablePoint([ref]$point)) { throw 'The Gemini control is not clickable.' }
  $point = [Windows.Point]::new([Math]::Floor($point.X), [Math]::Floor($point.Y))
  $target = [Windows.Automation.AutomationElement]::FromPoint($point)
  $walker = [Windows.Automation.TreeWalker]::RawViewWalker
  while ($target -and !$target.Equals($control) -and !$target.Equals($doc)) {
    $target = $walker.GetParent($target)
  }
  if (!$target -or !$target.Equals($control)) { throw 'The Gemini control moved or is covered. Check the window before retrying.' }
  [GeminiDesktopWindow]::Click($window,[int]$point.X,[int]$point.Y,$activate.IsPresent)
}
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
function Focus-Composer($doc, $field) {
  $activate = ![GeminiDesktopWindow]::IsForeground($window)
  if ($activate -and ![GeminiDesktopWindow]::RaiseForClick($window)) {
    throw 'Windows did not raise the Gemini window.'
  }
  Click-GeminiControl $doc $field -Activate:$activate
  $null = Wait-Until {
    [GeminiDesktopWindow]::IsForeground($window) -and $field.Current.HasKeyboardFocus
  } 4 'Gemini did not focus its typing area. Check the window before retrying.'
}
function Gemini-ModelPicker($doc) {
  Controls $doc ([Windows.Automation.ControlType]::Button) | Where-Object {
    $_.Current.Name -match '^開啟模式挑選器，目前為「[^」]+」模式$' -and !$_.Current.IsOffscreen
  } | Select-Object -First 1
}
function Select-GeminiModel($doc, $expectedUrl, $label, $choiceName) {
  $picker = Gemini-ModelPicker $doc
  if (!$picker -or !$picker.Current.IsEnabled) { throw 'The Gemini model picker is unavailable.' }
  if ($picker.Current.Name -ceq "開啟模式挑選器，目前為「$label」模式") { return }
  Click-GeminiControl $doc $picker
  $option = Wait-Until {
    $currentDoc = AppDocument
    if ((ValueOf $currentDoc) -cne $expectedUrl) { throw 'Gemini conversation changed while selecting a model.' }
    Controls $currentDoc ([Windows.Automation.ControlType]::RadioButton) | Where-Object {
      $_.Current.Name -match $choiceName -and $_.Current.IsEnabled -and !$_.Current.IsOffscreen
    } | Select-Object -First 1
  } 5 "Gemini did not offer the requested model ($label)."
  $currentDoc = AppDocument
  if ((ValueOf $currentDoc) -cne $expectedUrl) { throw 'Gemini conversation changed while selecting a model.' }
  Click-GeminiControl $currentDoc $option
  $null = Wait-Until {
    $currentDoc = AppDocument
    if ((ValueOf $currentDoc) -cne $expectedUrl) { throw 'Gemini conversation changed after selecting a model.' }
    $currentPicker = Gemini-ModelPicker $currentDoc
    $currentPicker -and $currentPicker.Current.Name -ceq "開啟模式挑選器，目前為「$label」模式"
  } 5 "Gemini did not confirm the requested model ($label)."
}
function Test-BlankValue($value) {
  (($value -replace '\s+', ' ').Trim()) -match '^(?:問問 Gemini(?: encrypted)?|)$'
}
function Query-Text($label) {
  $walker = [Windows.Automation.TreeWalker]::RawViewWalker
  $query = $walker.GetParent($label)
  if (!$query -or $query.Current.ClassName -notmatch '(?:^|\s)query-text(?:\s|$)') { return '' }
  $lines = [Collections.Generic.List[string]]::new()
  $previous = $null
  foreach ($part in (Controls $query ([Windows.Automation.ControlType]::Text))) {
    $line = $walker.GetParent($part)
    if (!$line -or $line.Current.ClassName -notmatch '(?:^|\s)query-text-line(?:\s|$)') { continue }
    if ($previous -and $previous.Equals($line)) { $lines[$lines.Count-1] += $part.Current.Name }
    else { $lines.Add($part.Current.Name) }
    $previous = $line
  }
  $lines -join "`n"
}
function Format-GeminiInline($node, [switch]$plain) {
  $element = $node.Cached
  if ($element.ControlType -in @([Windows.Automation.ControlType]::Button, [Windows.Automation.ControlType]::List)) { return }
  $children = $node.CachedChildren
  $text = if ($children.Count) {
    ($children | ForEach-Object { Format-GeminiInline $_ -Plain:$plain }) -join ''
  } else { [string]$element.Name }
  if (!$plain -and $element.LocalizedControlType -eq '程式碼' -and $text -and $text -notmatch '[`\r\n]') {
    return ('`' + $text + '`')
  }
  $text
}
function Format-GeminiCodeBlock([string]$text) {
  $fence = if ($text -match '(?m)^\s*```') { '~~~' } else { '```' }
  "$fence`n$($text.TrimEnd("`r", "`n"))`n$fence"
}
function Format-GeminiTable($node) {
  $rows = @($node.CachedChildren | Where-Object { $_.Cached.LocalizedControlType -eq '列' })
  if (!$rows.Count -or !$rows[0].CachedChildren.Count) { return (Format-GeminiInline $node) }
  $width = $rows[0].CachedChildren.Count
  $needsPlainTable = $false
  $lines = @(foreach ($row in $rows) {
    $cells = @($row.CachedChildren | ForEach-Object { ([string](Format-GeminiInline $_) -replace '\r?\n', ' ').Trim() })
    if ($cells.Count -ne $width -or ($cells | Where-Object { $_.Contains('|') })) { $needsPlainTable = $true }
    '| ' + ($cells -join ' | ') + ' |'
  })
  if ($needsPlainTable) { return (Format-GeminiCodeBlock ($lines -join "`n")) }
  $separator = '| ' + ((@('---') * $width) -join ' | ') + ' |'
  (@($lines[0], $separator) + @($lines | Select-Object -Skip 1)) -join "`n"
}
function Format-GeminiBlocks($node, [int]$depth = 0) {
  $element = $node.Cached
  $children = $node.CachedChildren
  if ($element.ClassName -match '(?:^|\s)elicitation\S*(?:\s|$)') { return }
  if ($element.ClassName -match '(?:^|\s)code-block(?:-component)?(?:\s|$)') {
    $code = $children | Where-Object { $_.Cached.LocalizedControlType -eq '程式碼' } | Select-Object -First 1
    if ($code) { return (Format-GeminiCodeBlock (Format-GeminiInline $code -Plain)) }
  }
  switch ($element.ControlType.ProgrammaticName) {
    'ControlType.Button' { return }
    'ControlType.Table' { return (Format-GeminiTable $node) }
    'ControlType.List' {
      $items = foreach ($item in $children) {
        if ($item.Cached.ControlType -ne [Windows.Automation.ControlType]::ListItem) { continue }
        $text = ([string](Format-GeminiInline $item) -replace '\s*\r?\n\s*', ' ').Trim()
        if ($text) { ('  ' * $depth) + '- ' + $text }
        foreach ($nested in $item.CachedChildren) {
          if ($nested.Cached.ControlType -eq [Windows.Automation.ControlType]::List) {
            Format-GeminiBlocks $nested ($depth + 1)
          }
        }
      }
      return ($items -join "`n")
    }
  }
  if ($element.LocalizedControlType -eq '標題') { return ('### ' + $element.Name.Trim()) }
  if ($element.ClassName -match '(?:^|\s)(?:markdown-main-panel|table-block(?:-component)?)(?:\s|$)') {
    foreach ($child in $children) { Format-GeminiBlocks $child $depth }
    return
  }
  Format-GeminiInline $node
}
function Read-GeminiReply($response) {
  $cache = [Windows.Automation.CacheRequest]::new()
  $cache.TreeScope = [Windows.Automation.TreeScope]::Subtree
  $cache.TreeFilter = [Windows.Automation.Automation]::RawViewCondition
  $cache.Add([Windows.Automation.AutomationElement]::NameProperty)
  $cache.Add([Windows.Automation.AutomationElement]::ControlTypeProperty)
  $cache.Add([Windows.Automation.AutomationElement]::LocalizedControlTypeProperty)
  $cache.Add([Windows.Automation.AutomationElement]::ClassNameProperty)
  $tree = $response.GetUpdatedCache($cache)
  $markdown = (Format-GeminiBlocks $tree | Where-Object { ![string]::IsNullOrWhiteSpace($_) }) -join "`n`n"
  if (!$markdown) { throw 'Gemini finished without a readable text reply.' }
  $markdown
}
function Attachment-Buttons($doc) {
  Controls $doc ([Windows.Automation.ControlType]::Button) | Where-Object {
    $name = $_.Current.Name
    $name -clike 'close *' -or $name -ceq '移除附件'
  }
}
function Find-File-Picker {
  $dialogFilter = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ClassNameProperty,'#32770')
  $dialogs = @($root.FindAll([Windows.Automation.TreeScope]::Children,$dialogFilter) | Where-Object { !$_.Current.IsOffscreen })
  if ($dialogs.Count -gt 1) { throw 'More than one Gemini dialog is open.' }
  if ($dialogs.Count -eq 1) { $dialogs[0] }
}
function Picker-Control($dialog, $id, $class) {
  $filter = [Windows.Automation.AndCondition]::new(
    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,$id),
    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ClassNameProperty,$class))
  $dialog.FindFirst($desc,$filter)
}
function Add-Turn-Attachments($paths) {
  if (Find-File-Picker) { throw 'Close the existing Gemini dialog before uploading attachments.' }
  $upload = Named (AppDocument) '上傳與工具'
  $menu = $null
  if (!$upload -or !$upload.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern,[ref]$menu)) {
    throw 'The Gemini attachment menu is unavailable.'
  }
  if ($menu.Current.ExpandCollapseState -ne [Windows.Automation.ExpandCollapseState]::Expanded) { $menu.Expand() }
  $local = Wait-Until {
    $item = Named (AppDocument) '上傳檔案. 文件、資料、程式碼檔案'
    if ($item -and $item.Current.ControlType -eq [Windows.Automation.ControlType]::MenuItem) { return $item }
  } 5 'The Gemini local file upload option is unavailable.'
  $action = $null
  if (!$local.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern,[ref]$action)) {
    throw 'The Gemini local file upload option cannot be activated.'
  }
  $action.Invoke()
  $dialog = Wait-Until { Find-File-Picker } 8 'The Gemini file picker did not open.'
  $name = Picker-Control $dialog '1148' 'Edit'
  $open = Picker-Control $dialog '1' 'Button'
  if (!$name -or !$open) { throw 'The Gemini file picker controls are unavailable.' }
  $selection = if ($paths.Count -eq 1) { $paths[0] } else { ($paths | ForEach-Object { '"' + $_ + '"' }) -join ' ' }
  $dialogWindow = $dialog.Current.NativeWindowHandle
  if (![GeminiDesktopWindow]::OwnsDialog($window,$dialogWindow)) {
    throw 'The file picker no longer belongs to Gemini Desktop.'
  }
  [GeminiDesktopWindow]::RequestForeground($dialogWindow)
  $null = Wait-Until {
    [GeminiDesktopWindow]::IsForeground($dialogWindow)
  } 4 'Windows did not activate the Gemini file picker. Check the open dialog before retrying.'
  # The native picker exposes these controls through UIA without action patterns.
  [GeminiDesktopWindow]::OpenFiles($window,$dialogWindow,
    $name.Current.NativeWindowHandle,$open.Current.NativeWindowHandle,$selection)
  $null = Wait-Until {
    if (Find-File-Picker) { return }
    $currentDoc = AppDocument
    $count = @(Attachment-Buttons $currentDoc).Count
    if ($count -gt $paths.Count) { throw 'Gemini shows more attachments than requested.' }
    $count -eq $paths.Count
  } 25 'Gemini did not attach every requested file. Check the desktop draft before retrying.'
}
function Ready-Composer($doc, $allowedDraft, [int]$attachmentCount = 0) {
  $field = Named $doc '請輸入 Gemini 提示詞'
  if (!$field) { throw 'Gemini composer unavailable (Traditional Chinese UI required).' }
  if (Named $doc '停止回覆') { throw 'Gemini is still generating a reply.' }
  if (@(Attachment-Buttons $doc).Count -ne $attachmentCount) {
    throw 'The Gemini draft has unexpected attachments.'
  }
  $value = (ValueOf $field) -replace '\r\n?', "`n"
  if (!(Test-BlankValue $value)) {
    if (!$allowedDraft -or $value -cne $allowedDraft) { throw 'Gemini has a different unsent draft.' }
  } elseif (!$attachmentCount -and (Named $doc '傳送訊息')) {
    throw 'Gemini already has a draft or attachment.'
  }
  return $field
}
[GeminiDesktopWindow]::RequestForeground($window)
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
  $null = Wait-Until {
    $currentDoc = AppDocument
    if ((ValueOf $currentDoc) -cne $expectedUrl) { throw 'Gemini conversation changed while filling the draft.' }
    $currentField = Named $currentDoc '請輸入 Gemini 提示詞'
    $currentField -and ((ValueOf $currentField) -replace '\r\n?', "`n") -ceq $text
  } 10 'Gemini did not show the complete draft. Check the draft before retrying.'
}
if ($files.Count) { Add-Turn-Attachments $files }
if (![GeminiDesktopWindow]::IsForeground($window)) {
  $doc = AppDocument
  if ((ValueOf $doc) -cne $expectedUrl) { throw 'Gemini conversation changed before activation.' }
  $field = Ready-Composer $doc $text $files.Count
  Focus-Composer $doc $field
}
if ($model) {
  $modelLabel, $modelChoice = switch -CaseSensitive ($model) {
    'auto' { '自動'; '^自動(?:\s|$)' }
    'hydrogen' { 'Hydrogen'; '\bHydrogen$' }
    'neon' { 'Neon'; '\bNeon$' }
    'carbon' { 'Carbon'; '\bCarbon$' }
    default { throw 'Unsupported Gemini model.' }
  }
  $doc = AppDocument
  if ((ValueOf $doc) -cne $expectedUrl) { throw 'Gemini conversation changed before model selection.' }
  Select-GeminiModel $doc $expectedUrl $modelLabel $modelChoice
}
$doc = Wait-Until {
  $currentDoc = AppDocument
  if ((ValueOf $currentDoc) -cne $expectedUrl) { throw 'Gemini conversation changed before send.' }
  $button = Named $currentDoc '傳送訊息'
  if ($button -and $button.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
      $button.Current.IsEnabled -and !$button.Current.IsOffscreen) {
    return $currentDoc
  }
} 12 'Gemini did not expose an enabled send button.'
$field = Named $doc '請輸入 Gemini 提示詞'
if ((ValueOf $doc) -cne $expectedUrl) { throw 'Gemini conversation changed before send.' }
if (!$field -or ((ValueOf $field) -replace '\r\n?', "`n") -cne $text) {
  throw 'Gemini draft changed before send.'
}
if (@(Attachment-Buttons $doc).Count -ne $files.Count) {
  throw 'Gemini draft attachments changed before send.'
}
$send = Named $doc '傳送訊息'
if (!$send -or !$send.Current.IsEnabled -or $send.Current.IsOffscreen) { throw 'Gemini send button changed before send.' }
if ($model) {
  $picker = Gemini-ModelPicker $doc
  if (!$picker -or $picker.Current.Name -cne "開啟模式挑選器，目前為「$modelLabel」模式") {
    throw "Gemini model changed before send ($modelLabel expected)."
  }
}
Click-GeminiControl $doc $send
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
  $turnLabel = $null
  $response = $null
  $finished = $false
  foreach ($item in $items) {
    $name = $item.Cached.Name
    if ($name -like '你說了 *') {
      $turn = $name.Substring(4)
      $turnLabel = $item
      $response = $null
      $finished = $false
    }
    if ($turn -and $item.Cached.AutomationId -like 'model-response-message-content*' -and $previous -notcontains $item.Cached.AutomationId) { $response = $item }
    if ($response -and $name -eq '重做' -and $item.Cached.ControlType -eq [Windows.Automation.ControlType]::Button) { $finished = $true }
  }
  if (!$turn) { return }
  $expectedText = ($Message -replace '\s+',' ').Trim()
  if (($turn -replace '\s+',' ').Trim() -cne $expectedText) {
    # Gemini shortens the screen-reader label for long prompts. Compare the
    # visible query text exactly before accepting the answer for this request.
    if (((Query-Text $turnLabel) -replace '\s+',' ').Trim() -cne $expectedText) { return }
  }
  if (!(Test-Path -LiteralPath $SessionFile)) {
    $tmp = "$SessionFile.tmp"
    [IO.File]::WriteAllText($tmp, $current)
    [IO.File]::Move($tmp, $SessionFile)
  }
  if ([IO.File]::ReadAllText($SessionFile) -ne $current) { throw 'Gemini conversation changed.' }
  if ($finished) {
    return (Read-GeminiReply $response)
  }
} 180 'Gemini timed out; check the desktop conversation before sending again.'
$answer
} finally { $lock.ReleaseMutex(); $lock.Dispose() }
