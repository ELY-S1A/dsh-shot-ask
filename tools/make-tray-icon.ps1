# ============================================================================
# make-tray-icon.ps1 —— 生成托盘用的扫描框图标（与胶囊上的 glyph 同一套比例）
# 输出：assets/tray.ico（32×32，透明底，accent 蓝）
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tools\make-tray-icon.ps1
# ============================================================================
param([string]$Out = (Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\tray.ico'))

Add-Type -AssemblyName System.Drawing

function New-ScanBitmap([int]$size, [System.Drawing.Color]$color, [double]$strokeScale = 1.0) {
  $bmp = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $s = [double]$size
    $inset = $s * 0.10
    $arm = $s * 0.30
    $w = [Math]::Max(1.4, ($s / 12.0) * $strokeScale)
    $pen = New-Object System.Drawing.Pen($color, [single]$w)
    $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
    $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
    $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
    try {
      $r = [double]$inset + [double]$arm
      $e = $s - $inset
      $segments = @(
        @(@($inset, $r), @($inset, $inset), @($r, $inset)),
        @(@(($e - $arm), $inset), @($e, $inset), @($e, $r)),
        @(@($inset, ($e - $arm)), @($inset, $e), @($r, $e)),
        @(@(($e - $arm), $e), @($e, $e), @($e, ($e - $arm)))
      )
      foreach ($seg in $segments) {
        $pts = @(
          (New-Object System.Drawing.PointF([single]$seg[0][0], [single]$seg[0][1])),
          (New-Object System.Drawing.PointF([single]$seg[1][0], [single]$seg[1][1])),
          (New-Object System.Drawing.PointF([single]$seg[2][0], [single]$seg[2][1]))
        )
        $g.DrawLines($pen, [System.Drawing.PointF[]]$pts)
      }
      # 中心点
      $d = $s * 0.14
      $brush = New-Object System.Drawing.SolidBrush($color)
      try { $g.FillEllipse($brush, [single](($s - $d) / 2), [single](($s - $d) / 2), [single]$d, [single]$d) }
      finally { $brush.Dispose() }
    } finally { $pen.Dispose() }
  } finally { $g.Dispose() }
  return $bmp
}

function Save-Ico([System.Drawing.Bitmap]$bmp, [string]$path) {
  $h = $bmp.GetHicon()
  try {
    $icon = [System.Drawing.Icon]::FromHandle($h)
    try {
      $fs = [System.IO.File]::Create($path)
      try { $icon.Save($fs) } finally { $fs.Close() }
    } finally { $icon.Dispose() }
  } finally {
    Add-Type -Namespace W -Name N -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr h);' -ErrorAction SilentlyContinue
    try { [void][W.N]::DestroyIcon($h) } catch {}
  }
}

$color = [System.Drawing.Color]::FromArgb(255, 15, 108, 189)   # Fluent accent #0F6CBD
$dir = Split-Path -Parent $Out
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

$bmp32 = New-ScanBitmap 32 $color
try { Save-Ico $bmp32 $Out } finally { $bmp32.Dispose() }

# 顺便导一张 128 的 PNG 预览，方便肉眼确认形状
$preview = [System.IO.Path]::ChangeExtension($Out, '.preview.png')
$bmp128 = New-ScanBitmap 128 $color
try { $bmp128.Save($preview, [System.Drawing.Imaging.ImageFormat]::Png) } finally { $bmp128.Dispose() }

# 自检：能读回来才算成功
$icon = New-Object System.Drawing.Icon($Out)
try { Write-Output ("OK  {0} ({1} bytes)  {2}x{3}" -f $Out, (Get-Item $Out).Length, $icon.Width, $icon.Height) }
finally { $icon.Dispose() }
Write-Output ("preview: {0}" -f $preview)
