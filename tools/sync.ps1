# ============================================================================
# sync.ps1 -- 把本包（工作副本）同步进已安装的 profile 拷贝
# ----------------------------------------------------------------------------
# 为什么需要它：plugin_manager / install.ps1 装的是**拷贝或联接**，改源码不一定自动生效。
# 这个脚本把会被加载的文件覆盖过去，并顺手检查最要命的两件事：
#   ① 含中文的 .ps1 必须 UTF-8 with BOM（否则 PowerShell 5.1 按 GBK 解 → 语法崩）
#   ② shot-hud.ps1 能过一遍语法解析
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync.ps1
# 改完记得重启 DSH。
# ============================================================================
param(
  [string]$Source = (Split-Path -Parent $PSScriptRoot),
  [string]$Target = $(if ($env:DSH_PROFILE -and $env:DSH_PROFILE -ne '') {
      Join-Path $env:USERPROFILE ".dsh\profiles\$env:DSH_PROFILE\node_modules\dsh-shot-ask"
    } else {
      Join-Path $env:USERPROFILE ".dsh\profiles\desktop\node_modules\dsh-shot-ask"
    })
)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Target)) {
  throw "目标不存在：$Target（先用 plugin_manager install_bundle 或 tools\install.ps1 装一次）"
}

$items = @('lib', 'assets', 'cordis.patch.yml', 'package.json', 'README.md', 'AGENTS.md', 'LICENSE', 'NOTICE')
foreach ($it in $items) {
  $src = Join-Path $Source $it
  if (-not (Test-Path -LiteralPath $src)) { continue }
  $dst = Join-Path $Target $it
  if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
  if ((Get-Item $src).PSIsContainer) {
    Copy-Item -LiteralPath $src -Destination $dst -Recurse -Force
  } else {
    Copy-Item -LiteralPath $src -Destination $dst -Force
  }
  Write-Output ("synced  {0}" -f $it)
}

# 所有 .ps1 补 BOM
foreach ($f in (Get-ChildItem (Join-Path $Target 'assets') -Filter *.ps1 -ErrorAction SilentlyContinue)) {
  $b = [System.IO.File]::ReadAllBytes($f.FullName)
  if (-not ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)) {
    [System.IO.File]::WriteAllText($f.FullName, [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8), (New-Object System.Text.UTF8Encoding($true)))
    Write-Output ("fixed   BOM {0}" -f $f.Name)
  }
}

$hud = Join-Path $Target 'assets\shot-hud.ps1'
if (Test-Path -LiteralPath $hud) {
  $tokens = $null; $errors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($hud, [ref]$tokens, [ref]$errors)
  if ($errors.Count -gt 0) {
    $errors | Select-Object -First 5 | ForEach-Object { Write-Output ("PARSE ERROR line {0}: {1}" -f $_.Extent.StartLineNumber, $_.Message) }
    throw 'shot-hud.ps1 语法检查没过'
  }
  Write-Output 'check   shot-hud.ps1 parse OK'
}

Write-Output 'done. 重启 DSH 后生效。'
