# ============================================================================
# install.ps1 -- 把本包装进当前 DSH profile（备用路径，优先用 plugin_manager install_bundle）
# ----------------------------------------------------------------------------
# 做三件事（改之前自动备份 package.json，且不写 BOM）：
#   ① 在 profile 的 node_modules 下建目录联接指向本包
#   ② profile\package.json 的 dependencies 加一条 file:<本包路径>
#   ③ profile\package.json 的 dsh.profile.bundles 加一条 dsh-shot-ask
#
# 装完必须**重启 DSH**（bundle 只在启动时组装）。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tools\install.ps1
# ============================================================================
param(
  [string]$Profile = $(if ($env:DSH_PROFILE -and $env:DSH_PROFILE -ne '') { $env:DSH_PROFILE } else { 'desktop' }),
  [string]$Dir = (Split-Path -Parent $PSScriptRoot)
)
$ErrorActionPreference = 'Stop'

if ($env:OS -notlike '*Windows*') { throw '这个插件只支持 Windows' }
$pkg = Join-Path $Dir 'package.json'
if (-not (Test-Path $pkg)) { throw "找不到 package.json：$pkg" }
$meta = Get-Content $pkg -Raw -Encoding UTF8 | ConvertFrom-Json
if ($meta.name -ne 'dsh-shot-ask') { throw "package.json 的 name 不是 dsh-shot-ask（实际 $($meta.name)）" }

$dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
$profDir = Join-Path $dshHome "profiles\$Profile"
if (-not (Test-Path $profDir)) { throw "找不到 profile 目录：$profDir（先确认 DSH 装过并启动过一次）" }
$profPkgPath = Join-Path $profDir 'package.json'
$modDir = Join-Path $profDir 'node_modules'
$linkPath = Join-Path $modDir 'dsh-shot-ask'
New-Item -ItemType Directory -Force -Path $modDir | Out-Null

if (Test-Path $linkPath) {
  Write-Output "已存在 $linkPath，先移除"
  # PS 5.1 的 Remove-Item 删联接会抛 NullReferenceException，用 .NET
  [System.IO.Directory]::Delete($linkPath, $false)
}
& cmd /c mklink /J "$linkPath" "$Dir" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "创建目录联接失败（cmd mklink /J 返回 $LASTEXITCODE）" }
Write-Output "① 目录联接已建：$linkPath -> $Dir"

if (Test-Path $profPkgPath) {
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  Copy-Item $profPkgPath "$profPkgPath.bak-$stamp" -Force
  $prof = Get-Content $profPkgPath -Raw -Encoding UTF8 | ConvertFrom-Json
} else {
  $prof = [pscustomobject]@{ name = "dsh-profile-$Profile"; private = $true }
}

$fileSpec = 'file:' + ($Dir -replace '\\', '/')
if (-not $prof.dependencies) { $prof | Add-Member -NotePropertyName dependencies -NotePropertyValue ([pscustomobject]@{}) -Force }
$prof.dependencies | Add-Member -NotePropertyName 'dsh-shot-ask' -NotePropertyValue $fileSpec -Force

if (-not $prof.dsh) { $prof | Add-Member -NotePropertyName dsh -NotePropertyValue ([pscustomobject]@{}) -Force }
if (-not $prof.dsh.profile) { $prof.dsh | Add-Member -NotePropertyName profile -NotePropertyValue ([pscustomobject]@{}) -Force }
$bundles = @()
if ($prof.dsh.profile.bundles) { $bundles = @($prof.dsh.profile.bundles) }
if ($bundles -notcontains 'dsh-shot-ask') { $bundles += 'dsh-shot-ask' }
$prof.dsh.profile | Add-Member -NotePropertyName bundles -NotePropertyValue $bundles -Force

# 不要用 Set-Content -Encoding UTF8：PS 5.1 会写 BOM，而 profile 的 package.json 原本无 BOM
[System.IO.File]::WriteAllText($profPkgPath, ($prof | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
Write-Output "② ③ profile\package.json 已更新（备份：$profPkgPath.bak-$stamp）"

Write-Output ''
Write-Output '装完了。现在请**重启 DSH**（bundle 只在启动时加载）。'
Write-Output '重启后：右下角出现胶囊 → **右键胶囊选一段会话** → 之后才能用 Alt+S。'
Write-Output "日志：$dshHome\shot-ask\shot-host.log 与 shot-hud.log"
