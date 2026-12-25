# ============================================================================
# shot-full.ps1 - full-screen fallback screenshot for dsh-shot-ask
# ----------------------------------------------------------------------------
# This file is intentionally ASCII-only: Windows PowerShell 5.1 decodes a
# BOM-less .ps1 as the system ANSI code page (GBK on Chinese Windows), so any
# non-ASCII byte here could break parsing.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File shot-full.ps1 -Out <path> [-AllScreens]
#
# Output (one line):
#   OK:<Out>:<bytes>:<W>x<H>      exit 0
#   ERROR:<one-line message>      exit 2
#
# Both modes capture the whole virtual screen (all monitors); -AllScreens is
# accepted for compatibility with older callers.
# ============================================================================
param(
  [Parameter(Mandatory = $true)]
  [string]$Out,
  [switch]$AllScreens
)

$ErrorActionPreference = 'Stop'

$nativeCode = @'
using System;
using System.Runtime.InteropServices;

public static class ShotFullNative {
  [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
  [DllImport("shcore.dll")] static extern int SetProcessDpiAwareness(int value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

  public static void EnableDpiAwareness() {
    try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch {}
    try { if (SetProcessDpiAwareness(2) == 0) return; } catch {}
    try { SetProcessDPIAware(); } catch {}
  }
}
'@

# DPI awareness must be set before any screen metrics are queried.
try {
  if (-not ('ShotFullNative' -as [type])) {
    Add-Type -TypeDefinition $nativeCode -ErrorAction Stop
  }
  [ShotFullNative]::EnableDpiAwareness()
} catch {
  # Best effort only; keep going so the script can still try to capture.
}

$bmp = $null
$g = $null
$ok = $false
$errText = ''
$bytes = 0
$width = 0
$height = 0

try {
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing

  $outFull = $Out
  if (-not [System.IO.Path]::IsPathRooted($outFull)) {
    $outFull = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $outFull))
  }

  $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
  $width = [int]$vs.Width
  $height = [int]$vs.Height
  if ($width -le 0 -or $height -le 0) {
    throw "virtual screen has invalid size ${width}x${height}"
  }

  $bmp = New-Object System.Drawing.Bitmap($width, $height, [System.Drawing.Imaging.PixelFormat]::Format32bppPArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($vs.X, $vs.Y, 0, 0, $bmp.Size)

  $dir = [System.IO.Path]::GetDirectoryName($outFull)
  if ($dir -and -not [System.IO.Directory]::Exists($dir)) {
    [void][System.IO.Directory]::CreateDirectory($dir)
  }

  $bmp.Save($outFull, [System.Drawing.Imaging.ImageFormat]::Png)
  $bytes = [int64](Get-Item -LiteralPath $outFull).Length
  $ok = $true
} catch {
  try {
    $m = [string]$_.Exception.Message
    if (-not $m) { $m = [string]$_.Exception.GetType().Name }
    $errText = ($m -replace '\s+', ' ').Trim()
    if (-not $errText) { $errText = 'unknown error' }
  } catch {
    $errText = 'unknown error'
  }
} finally {
  if ($g -ne $null) { try { $g.Dispose() } catch {} }
  if ($bmp -ne $null) { try { $bmp.Dispose() } catch {} }
}

if ($ok) {
  Write-Output ("OK:{0}:{1}:{2}x{3}" -f $Out, $bytes, $width, $height)
  exit 0
}
Write-Output ("ERROR:{0}" -f $errText)
exit 2
