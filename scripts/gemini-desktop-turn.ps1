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
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,WindowsBase
function Initialize-GeminiKeyboard {
  $references = @('System.dll', 'System.Core.dll',
    [Windows.Automation.AutomationElement].Assembly.Location,
    [Windows.Automation.AutomationPattern].Assembly.Location,
    [Windows.DependencyObject].Assembly.Location)
  Add-Type -ReferencedAssemblies $references @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Windows.Automation;

public static class GeminiDesktopKeyboard
{
    private const ushort LeftShiftScanCode = 0x2A;
    private const ushort EnterScanCode = 0x1C;
    private const uint KeyUp = 0x0002;
    private const uint Unicode = 0x0004;
    private const uint ScanCode = 0x0008;
    private static readonly int[] Modifiers = { 0x10, 0x11, 0x12, 0x5B, 0x5C };

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput
    {
        public ushort VirtualKey, ScanCode;
        public uint Flags, Time;
        public UIntPtr ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int X, Y;
        public uint Data, Flags, Time;
        public UIntPtr ExtraInfo;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputData
    {
        // The native INPUT union must also accommodate MOUSEINPUT.
        [FieldOffset(0)] public KeyboardInput Keyboard;
        [FieldOffset(0)] public MouseInput Mouse;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Input
    {
        public uint Type;
        public InputData Data;
    }

    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr window);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr processId);
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint thread, uint other, bool attach);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] private static extern bool ShowWindowAsync(IntPtr window, int command);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] inputs, int size);

    public static void Activate(IntPtr window)
    {
        if (IsForeground(window)) return;
        if (IsIconic(window)) ShowWindowAsync(window, 9); // SW_RESTORE
        if (SetForegroundWindow(window)) return;

        var currentThread = GetCurrentThreadId();
        var foregroundThread = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero);
        if (foregroundThread == 0 || foregroundThread == currentThread ||
            !AttachThreadInput(currentThread, foregroundThread, true)) return;
        try
        {
            BringWindowToTop(window);
            SetForegroundWindow(window);
        }
        finally
        {
            AttachThreadInput(currentThread, foregroundThread, false);
        }
    }

    public static bool IsForeground(IntPtr window)
    {
        return window != IntPtr.Zero && GetForegroundWindow() == window;
    }

    public static void TypeText(IntPtr window, AutomationElement field, string text)
    {
        var inputs = new List<Input>(516);
        foreach (char character in text)
        {
            if (character == '\n')
            {
                // In the chat composer, Shift+Enter inserts a line break.
                inputs.Add(Key(LeftShiftScanCode, ScanCode));
                inputs.Add(Key(EnterScanCode, ScanCode));
                inputs.Add(Key(EnterScanCode, ScanCode | KeyUp));
                inputs.Add(Key(LeftShiftScanCode, ScanCode | KeyUp));
            }
            else
            {
                inputs.Add(Key(character, Unicode));
                inputs.Add(Key(character, Unicode | KeyUp));
            }

            if (inputs.Count >= 512 && !char.IsHighSurrogate(character))
            {
                Send(window, field, inputs.ToArray());
                inputs.Clear();
            }
        }

        if (inputs.Count != 0) Send(window, field, inputs.ToArray());
    }

    public static void PressEnter(IntPtr window, AutomationElement control)
    {
        Send(window, control, new[] { Key(EnterScanCode, ScanCode), Key(EnterScanCode, ScanCode | KeyUp) });
    }

    private static Input Key(ushort scanCode, uint flags)
    {
        return new Input {
            Type = 1, // INPUT_KEYBOARD
            Data = new InputData {
                Keyboard = new KeyboardInput { ScanCode = scanCode, Flags = flags }
            }
        };
    }

    private static void Send(IntPtr window, AutomationElement control, Input[] inputs)
    {
        if (!control.Current.HasKeyboardFocus || !IsForeground(window))
            throw new InvalidOperationException("Gemini lost keyboard focus. Check the draft before retrying.");
        foreach (int modifier in Modifiers)
        {
            if (GetAsyncKeyState(modifier) < 0)
                throw new InvalidOperationException("Release modifier keys before using Gemini Desktop.");
        }
        if (SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(Input))) != inputs.Length)
            throw new InvalidOperationException("Windows did not accept all keyboard input. Check the draft before retrying.");
    }
}
'@
}
$windows = @(Get-Process Gemini -ErrorAction SilentlyContinue | Where-Object MainWindowHandle -ne 0)
if ($windows.Count -ne 1) { throw 'Open one signed-in Gemini desktop window.' }
$window = $windows[0].MainWindowHandle
$root = [Windows.Automation.AutomationElement]::FromHandle($window)
$desc = [Windows.Automation.TreeScope]::Descendants
function Named($parent, $name) {
  $parent.FindFirst($desc, [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name))
}
function Controls($parent, $type) {
  $parent.FindAll($desc, [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, $type))
}
function Visible-Control($parent, $name, $type) {
  $condition = [Windows.Automation.AndCondition]::new(
    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name),
    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, $type),
    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsOffscreenProperty, $false))
  $controls = $parent.FindAll($desc, $condition)
  if ($controls.Count -gt 1) { throw "Gemini exposed more than one visible '$name' control." }
  if ($controls.Count -eq 1) { return $controls.Item(0) }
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
function Test-BlankComposerValue($field) {
  $value = ((ValueOf $field) -replace '\s+', ' ').Trim()
  $value -match '^(?:問問 Gemini(?: encrypted)?|)$'
}
function Blank-Composer($doc) {
  $field = Visible-Control $doc '請輸入 Gemini 提示詞' ([Windows.Automation.ControlType]::Edit)
  if (!$field -or !$field.Current.IsEnabled -or !$field.Current.IsKeyboardFocusable) {
    throw 'Gemini composer is not ready for keyboard input (Traditional Chinese UI required).'
  }
  if (!(Test-BlankComposerValue $field)) { throw 'Gemini has an unsent draft.' }
  if (Visible-Control $doc '傳送訊息' ([Windows.Automation.ControlType]::Button)) { throw 'Gemini already has a draft or attachment.' }
  if (Visible-Control $doc '停止回覆' ([Windows.Automation.ControlType]::Button)) { throw 'Gemini is still generating a reply.' }
  return $field
}
function Send-ComposerMessage($window, $doc, $expectedUrl, $message) {
  $field = Blank-Composer $doc
  $field.SetFocus()
  $null = Wait-Until {
    $field.Current.HasKeyboardFocus -and [GeminiDesktopKeyboard]::IsForeground($window)
  } 5 'Gemini composer did not gain keyboard focus.'
  if ((ValueOf $doc) -cne $expectedUrl) { throw 'Gemini conversation changed before typing.' }
  $null = Blank-Composer $doc

  $text = $message -replace '\r\n?', "`n"
  [GeminiDesktopKeyboard]::TypeText($window, $field, $text)
  $send = Wait-Until {
    if ((ValueOf $doc) -cne $expectedUrl -or !$field.Current.HasKeyboardFocus -or
        ![GeminiDesktopKeyboard]::IsForeground($window)) {
      throw 'Gemini conversation or focus changed before send. Check the draft before retrying.'
    }
    $button = Visible-Control $doc '傳送訊息' ([Windows.Automation.ControlType]::Button)
    if ($button -and $button.Current.IsEnabled -and $button.Current.IsKeyboardFocusable -and
        ((ValueOf $field) -replace '\r\n?', "`n") -ceq $text) { return $button }
  } 5 'Gemini draft did not match the prompt or the send button was unavailable.'
  $send.SetFocus()
  $null = Wait-Until {
    if ((ValueOf $doc) -cne $expectedUrl -or ![GeminiDesktopKeyboard]::IsForeground($window)) {
      throw 'Gemini conversation or focus changed before send. Check the draft before retrying.'
    }
    if (!$send.Current.HasKeyboardFocus -or !$send.Current.IsEnabled -or $send.Current.IsOffscreen) { return }
    if (((ValueOf $field) -replace '\r\n?', "`n") -cne $text) {
      throw 'Gemini conversation or draft changed before send. Check the draft before retrying.'
    }
    return $true
  } 5 'Gemini send button did not gain keyboard focus.'
  [GeminiDesktopKeyboard]::PressEnter($window, $send)
  $null = Wait-Until {
    try { $currentDoc = AppDocument } catch { return }
    if (Visible-Control $currentDoc '停止回覆' ([Windows.Automation.ControlType]::Button)) { return $true }
    $composer = Visible-Control $currentDoc '請輸入 Gemini 提示詞' ([Windows.Automation.ControlType]::Edit)
    $composer -and (Test-BlankComposerValue $composer) -and
      !(Visible-Control $currentDoc '傳送訊息' ([Windows.Automation.ControlType]::Button))
  } 8 'Gemini did not submit after Enter. Check the draft in Gemini Desktop before retrying.'
}
Initialize-GeminiKeyboard
[GeminiDesktopKeyboard]::Activate($window)
$null = Wait-Until { [GeminiDesktopKeyboard]::IsForeground($window) } 5 'Bring Gemini Desktop to the foreground and retry.'
$doc = AppDocument
$null = Blank-Composer $doc
$url = if (Test-Path -LiteralPath $SessionFile) { [IO.File]::ReadAllText($SessionFile) }
if ($url) {
  if ((ValueOf $doc) -ne $url) {
    $link = Controls $doc ([Windows.Automation.ControlType]::Hyperlink) | Where-Object {
      try { (ValueOf $_) -eq $url } catch { $false }
    } | Select-Object -First 1
    if (!$link) { throw 'The linked Gemini conversation is not visible in the sidebar.' }
    Invoke-Control $link
  }
  $null = Wait-Until { (ValueOf (AppDocument)) -eq $url } 10 'Could not select the linked Gemini conversation.'
} else {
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
$previous = @(Controls $doc ([Windows.Automation.ControlType]::Group) | Where-Object { $_.Current.AutomationId -like 'model-response-message-content*' } | ForEach-Object {$_.Current.AutomationId})
Send-ComposerMessage $window $doc $expectedUrl $Message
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
