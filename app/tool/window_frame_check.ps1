# Self-drawn title bar: check on a real window (design.md 7.1 landing note).
#
# Launches our own instance with an isolated profile (so the user's config and
# single-instance lock are not touched), then talks to that window only, through
# window messages (WM_NCHITTEST / WM_CLOSE), SetWindowPos, ShowWindow and
# PrintWindow. It never simulates mouse or keyboard input.
#
# What it checks:
#   * the client area covers the whole window (no system title bar);
#   * the top strip drags, except where Dart reported clickable regions;
#   * resize borders along the edges; the view follows a resize;
#   * the Flutter view (a child window, and the one the mouse is really over)
#     yields the title strip and the resize edges to the window itself and
#     keeps the clickable parts of the strip;
#   * maximize / restore / minimize / restore; WM_CLOSE exits;
#   * the engine's accessibility tree came up healthy: a corrupt one makes the
#     process crash on the next resize (design.md 15.8).
#   * the floating lyrics window (design.md 7.8) comes up with the right
#     window styles (the scratch profile switches it on).
#
# Run from app/ after `flutter build windows --release`:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tool\window_frame_check.ps1
# Optional: -Exe <path to yinxia.exe>  -TitleBar off   (checks the system frame)
param(
  [string]$Exe = '',
  [ValidateSet('on', 'off')][string]$TitleBar = 'on'
)

if ($Exe -eq '') {
  $Exe = Join-Path (Split-Path $PSScriptRoot -Parent) 'build\windows\x64\runner\Release\yinxia.exe'
}
$AppData = Join-Path $env:TEMP 'yx-window-frame-check'
$profileDir = Join-Path $AppData 'Yinxia'
New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
$wantTitleBar = if ($TitleBar -eq 'on') { 'true' } else { 'false' }
# closeToTray off: WM_CLOSE must exit the process, which is one of the checks.
"{`"version`":1,`"desktop`":{`"closeToTray`":false,`"customTitleBar`":$wantTitleBar},`"lyrics`":{`"floating`":true}}" | Set-Content -Encoding ASCII (Join-Path $profileDir 'config.json')

Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class W {
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out UIntPtr result);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [DllImport("user32.dll")] public static extern IntPtr GetWindowLongPtr(IntPtr h, int index);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint command);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc callback, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public static IntPtr FindByClass(uint pid, string name) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      uint owner; GetWindowThreadProcessId(h, out owner);
      if (owner == pid) {
        var name_ = new System.Text.StringBuilder(256); GetClassName(h, name_, 256);
        if (name_.ToString() == name) { found = h; return false; }
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static IntPtr MakeLParam(int x, int y) { return (IntPtr)((y << 16) | (x & 0xFFFF)); }
  [DllImport("user32.dll")] public static extern IntPtr ChildWindowFromPointEx(IntPtr parent, POINT p, uint flags);
  [DllImport("user32.dll")] public static extern bool ScreenToClient(IntPtr h, ref POINT p);
  public static string ClassNameOf(IntPtr h) { if (h == IntPtr.Zero) return "(none)"; var sb = new System.Text.StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString(); }
}
"@
[W]::SetProcessDPIAware() | Out-Null

$errLog = Join-Path $AppData 'stderr.log'
$env:APPDATA = $AppData
$p = Start-Process -FilePath $Exe -PassThru -RedirectStandardError $errLog
$h = [IntPtr]::Zero
for ($i = 0; $i -lt 80; $i++) {
  Start-Sleep -Milliseconds 500
  $p.Refresh()
  # By class name, not MainWindowHandle: the floating lyrics window is an
  # unowned top-level window too and would confuse that property.
  $h = [W]::FindByClass([uint32]$p.Id, 'FLUTTER_RUNNER_WIN32_WINDOW')
  if ($h -ne [IntPtr]::Zero) {
    $r = New-Object W+RECT; [W]::GetWindowRect($h, [ref]$r) | Out-Null
    if ([W]::IsWindowVisible($h) -and $r.Left -gt -30000 -and ($r.Right - $r.Left) -gt 400) { break }
    $h = [IntPtr]::Zero
  }
}
if ($h -eq [IntPtr]::Zero) { Write-Output "RESULT no-window (is another yinxia.exe running? this instance hands off to it and quits)"; try { Stop-Process -Id $p.Id } catch {}; exit 1 }
Start-Sleep -Seconds 6   # first frame, then the caption regions reach native
# Someone working on this desktop may have minimised the test window meanwhile.
if ([W]::IsIconic($h)) { [W]::ShowWindow($h, 9) | Out-Null; Start-Sleep -Milliseconds 800 }

$fail = 0
function Check($name, $ok, $detail) {
  if ($ok) { Write-Output "PASS $name ($detail)" } else { Write-Output "FAIL $name ($detail)"; $script:fail++ }
}
function Hit([int]$x, [int]$y) { return [W]::SendMessage($h, 0x0084, [IntPtr]::Zero, [W]::MakeLParam($x, $y)).ToInt32() }

function Alive { return [W]::IsWindow($h) -and (-not $p.HasExited) }

$scale = [W]::GetDpiForWindow($h) / 96.0
function L($v) { return [int][math]::Round($v * $scale) }
$HTCLIENT = 1; $HTCAPTION = 2; $HTTOP = 12; $HTLEFT = 10; $HTRIGHT = 11; $HTBOTTOM = 15; $HTBOTTOMRIGHT = 17

$wr = New-Object W+RECT; [W]::GetWindowRect($h, [ref]$wr) | Out-Null
$cr = New-Object W+RECT; [W]::GetClientRect($h, [ref]$cr) | Out-Null
$ww = $wr.Right - $wr.Left; $wh = $wr.Bottom - $wr.Top
$cw = $cr.Right - $cr.Left; $ch = $cr.Bottom - $cr.Top
Write-Output ("INFO dpi scale={0} window={1}x{2} client={3}x{4}" -f $scale, $ww, $wh, $cw, $ch)
$x0 = $wr.Left; $y0 = $wr.Top; $right = $wr.Right

if ($TitleBar -eq 'on') {
  Check "frameless: client covers the whole window" ($cw -eq $ww -and $ch -eq $wh) ("window ${ww}x${wh} client ${cw}x${ch}")
  Check "logo area drags" ((Hit ($x0 + (L 100)) ($y0 + (L 28))) -eq $HTCAPTION) ("hit=" + (Hit ($x0 + (L 100)) ($y0 + (L 28))))
  Check "empty strip between search and icons drags" ((Hit ($x0 + (L 700)) ($y0 + (L 28))) -eq $HTCAPTION) ("hit=" + (Hit ($x0 + (L 700)) ($y0 + (L 28))))
  Check "window buttons stay clickable" ((Hit ($right - (L 23)) ($y0 + (L 28))) -eq $HTCLIENT) ("hit=" + (Hit ($right - (L 23)) ($y0 + (L 28))))
  Check "top edge resizes" ((Hit ($x0 + (L 600)) ($y0 + 1)) -eq $HTTOP) ("hit=" + (Hit ($x0 + (L 600)) ($y0 + 1)))
  Check "bottom-right corner resizes" ((Hit ($right - 3) ($wr.Bottom - 3)) -eq $HTBOTTOMRIGHT) ("hit=" + (Hit ($right - 3) ($wr.Bottom - 3)))
} else {
  # With the system title bar the window's top strip belongs to Windows; our
  # own top bar starts below it.
  $sys = $wh - $ch
  Check "system title bar: client is smaller than the window" ($cw -lt $ww -or $sys -gt 0) ("window ${ww}x${wh} client ${cw}x${ch}")
  Check "our top bar is clickable, not a drag region" ((Hit ($x0 + (L 700)) ($y0 + $sys + (L 28))) -eq $HTCLIENT) ("hit=" + (Hit ($x0 + (L 700)) ($y0 + $sys + (L 28))))
  $y0 = $y0 + $sys
}
Check "search box stays clickable" ((Hit ($x0 + (L 300)) ($y0 + (L 28))) -eq $HTCLIENT) ("hit=" + (Hit ($x0 + (L 300)) ($y0 + (L 28))))
# The checks above ask the top-level window directly. A real mouse does not:
# Windows first asks the child window under the cursor, which is the Flutter
# view (it covers the client area). For dragging / resizing to work that view
# has to step aside (HTTRANSPARENT, -1) wherever the top-level would answer
# with a non-client hit. DeepestHit asks the view, the way a mouse click
# would. The child is looked up inside our own window rather than with
# WindowFromPoint, so other windows the person at the desk has on top of the
# test window do not get in the way. (The rest of the routing, falling through
# to the top-level window, is Windows' own behaviour; a real drag confirms it.)
function DeepestHit([int]$x, [int]$y) {
  $pt = New-Object W+POINT; $pt.X = $x; $pt.Y = $y
  [void][W]::ScreenToClient($h, [ref]$pt)
  # CWP_SKIPINVISIBLE (1) | CWP_SKIPDISABLED (2)
  $under = [W]::ChildWindowFromPointEx($h, $pt, 3)
  if ($under -eq [IntPtr]::Zero) { return $HTCLIENT }
  return [W]::SendMessage($under, 0x0084, [IntPtr]::Zero, [W]::MakeLParam($x, $y)).ToInt32()
}
if ($TitleBar -eq 'on') {
  Check "mouse routing: the view yields the empty part of the title strip" ((DeepestHit ($x0 + (L 700)) ($y0 + (L 28))) -eq -1) ("hit=" + (DeepestHit ($x0 + (L 700)) ($y0 + (L 28))))
  Check "mouse routing: the view yields the left resize edge" ((DeepestHit ($x0 + 2) ($y0 + (L 300))) -eq -1) ("hit=" + (DeepestHit ($x0 + 2) ($y0 + (L 300))))
  Check "mouse routing: the search box still reaches Flutter" ((DeepestHit ($x0 + (L 300)) ($y0 + (L 28))) -eq $HTCLIENT) ("hit=" + (DeepestHit ($x0 + (L 300)) ($y0 + (L 28))))

} else {
  Check "mouse routing: with the system frame the view keeps its whole client area" ((DeepestHit ($x0 + (L 700)) ($y0 + (L 28))) -eq $HTCLIENT) ("hit=" + (DeepestHit ($x0 + (L 700)) ($y0 + (L 28))))
}

# The crash this script guards against happens on the first resize after a
# corrupt start-up: the window is simply gone afterwards.
[W]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, (L 1000), (L 640), 0x0002 -bor 0x0004 -bor 0x0010) | Out-Null   # NOMOVE | NOZORDER | NOACTIVATE
Start-Sleep -Milliseconds 1200
# False here is either a crash or the window being closed from outside while the
# check ran; the Windows event log (Application Error, yinxia.exe) tells which.
Check "survives a resize" (Alive) ""
if (-not (Alive)) {
  try { Stop-Process -Id $p.Id } catch {}
} else {
  $cr2 = New-Object W+RECT; [W]::GetClientRect($h, [ref]$cr2) | Out-Null
  # Expected client size: the new window size minus the frame measured above
  # (which is 0 with the custom title bar).
  $expectW = (L 1000) - ($ww - $cw); $expectH = (L 640) - ($wh - $ch)
  Check "resized window: client follows" (($cr2.Right - $cr2.Left) -eq $expectW -and ($cr2.Bottom - $cr2.Top) -eq $expectH) ("client={0}x{1} expected {2}x{3}" -f ($cr2.Right - $cr2.Left), ($cr2.Bottom - $cr2.Top), $expectW, $expectH)

  # A few more resizes, then maximize / restore / minimize / restore.
  [W]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, (L 1240), (L 700), 0x0002 -bor 0x0004 -bor 0x0010) | Out-Null
  Start-Sleep -Milliseconds 600
  [W]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, (L 1000), (L 640), 0x0002 -bor 0x0004 -bor 0x0010) | Out-Null
  Start-Sleep -Milliseconds 600
  Check "survives more resizes" (Alive) ""
}
if (Alive) {
  [W]::GetWindowRect($h, [ref]$wr) | Out-Null
  $ww = $wr.Right - $wr.Left; $wh = $wr.Bottom - $wr.Top
  $shot = Join-Path $AppData 'window.png'
  $bmp = New-Object System.Drawing.Bitmap($ww, $wh)
  $g = [System.Drawing.Graphics]::FromImage($bmp); $hdc = $g.GetHdc()
  [W]::PrintWindow($h, $hdc, 2) | Out-Null     # our own window only
  $g.ReleaseHdc($hdc); $g.Dispose()
  $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
  Write-Output "INFO screenshot $shot"

  [W]::ShowWindow($h, 3) | Out-Null     # SW_MAXIMIZE
  Start-Sleep -Milliseconds 1200
  Check "survives maximize" (Alive) ""
  if ($TitleBar -eq 'on' -and (Alive)) {
    [W]::GetWindowRect($h, [ref]$wr) | Out-Null
    $mx = $wr.Left + (L 100); $my = $wr.Top + (L 28)
    Check "maximized: strip still drags" ((Hit $mx $my) -eq $HTCAPTION) ("hit=" + (Hit $mx $my))
  }
}
if (Alive) {
  [W]::ShowWindow($h, 9) | Out-Null      # SW_RESTORE
  Start-Sleep -Milliseconds 800
  Check "restored from maximized" ((Alive) -and -not [W]::IsZoomed($h)) ""
  [W]::PostMessage($h, 0x0112, [IntPtr]0xF020, [IntPtr]::Zero) | Out-Null # WM_SYSCOMMAND / SC_MINIMIZE
  Start-Sleep -Milliseconds 600
  Check "minimized" ((Alive) -and [W]::IsIconic($h)) ""
  [W]::PostMessage($h, 0x0112, [IntPtr]0xF120, [IntPtr]::Zero) | Out-Null # WM_SYSCOMMAND / SC_RESTORE
  Start-Sleep -Milliseconds 600
  Check "restored from minimized" ((Alive) -and -not [W]::IsIconic($h)) ""
  $ignored = [UIntPtr]::Zero
  $responded = [W]::SendMessageTimeout($h, 0, [IntPtr]::Zero, [IntPtr]::Zero, 2, 2000, [ref]$ignored)
  Check "processes window messages after restore" ($responded -ne [IntPtr]::Zero) ""
  if ($responded -ne [IntPtr]::Zero) {
    $restoredClient = New-Object W+RECT
    $restoredWindow = New-Object W+RECT
    [W]::GetClientRect($h, [ref]$restoredClient) | Out-Null
    [W]::GetWindowRect($h, [ref]$restoredWindow) | Out-Null
    if ($TitleBar -eq 'on') {
      Check "no extra system title bar after restore" (
        $restoredClient.Bottom -eq ($restoredWindow.Bottom - $restoredWindow.Top) -and
        $restoredClient.Right -eq ($restoredWindow.Right - $restoredWindow.Left)
      ) ""
    }
    $center = New-Object W+POINT
    $center.X = [int]($restoredClient.Right / 2)
    $center.Y = [int]($restoredClient.Bottom / 2)
    $restoredView = [W]::ChildWindowFromPointEx($h, $center, 0x0001)
    $viewResponded = if ($restoredView -ne [IntPtr]::Zero -and $restoredView -ne $h) {
      [W]::SendMessageTimeout($restoredView, 0, [IntPtr]::Zero, [IntPtr]::Zero, 2, 2000, [ref]$ignored)
    } else { [IntPtr]::Zero }
    Check "Flutter view processes window messages after restore" ($viewResponded -ne [IntPtr]::Zero) ""
  }
}
if (Alive) {
  # Floating desktop lyrics (design.md 7.8). Nothing is playing in the scratch
  # profile, so the window is up but shows nothing: it must let every click
  # through to whatever is underneath.
  $lyrics = [W]::FindByClass([uint32]$p.Id, 'Yinxia.FloatingLyrics')
  Check "floating lyrics: window exists" ($lyrics -ne [IntPtr]::Zero) ""
  if ($lyrics -ne [IntPtr]::Zero) {
    # WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT
    $lx = [W]::GetWindowLongPtr($lyrics, -20).ToInt64()
    Check "floating lyrics: layered, on top, no taskbar button, no focus, click-through while empty" ((($lx -band 0x80800A8) -eq 0x80800A8) -and (($lx -band 0x40000) -eq 0)) ("ex=0x{0:X}" -f $lx)
    Check "floating lyrics: not owned by the main window (stays up in the tray)" ([W]::GetWindow($lyrics, 4) -eq [IntPtr]::Zero) ""
  }
}
if (Alive) {
  # Same message as the system X; closeToTray is off in the scratch profile.
  [W]::PostMessage($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
  $exited = $p.WaitForExit(20000)
  Check "WM_CLOSE exits (closeToTray off)" $exited ""
  if (-not $exited) { try { Stop-Process -Id $p.Id } catch {} }
}

Start-Sleep -Milliseconds 300
$errors = @()
if (Test-Path $errLog) { $errors = @(Select-String -Path $errLog -Pattern 'Failed to update ui::AXTree' -SimpleMatch) }
Check "engine accessibility tree healthy (no 'Failed to update ui::AXTree' in stderr)" ($errors.Count -eq 0) ("errors=" + $errors.Count)

Write-Output "RESULT failures=$fail"
if ($fail -gt 0) { exit 1 }
