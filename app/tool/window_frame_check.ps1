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
#   * maximize / restore / minimize / restore; WM_CLOSE exits;
#   * the engine's accessibility tree came up healthy: a corrupt one makes the
#     process crash on the next resize (design.md 15.8).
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
"{`"version`":1,`"desktop`":{`"closeToTray`":false,`"customTitleBar`":$wantTitleBar}}" | Set-Content -Encoding ASCII (Join-Path $profileDir 'config.json')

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
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  public static IntPtr MakeLParam(int x, int y) { return (IntPtr)((y << 16) | (x & 0xFFFF)); }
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
  $h = $p.MainWindowHandle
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
  [W]::ShowWindow($h, 6) | Out-Null      # SW_MINIMIZE
  Start-Sleep -Milliseconds 600
  Check "minimized" ((Alive) -and [W]::IsIconic($h)) ""
  [W]::ShowWindow($h, 9) | Out-Null
  Start-Sleep -Milliseconds 600
  Check "restored from minimized" ((Alive) -and -not [W]::IsIconic($h)) ""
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
