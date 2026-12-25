# ============================================================================
# uninstall.ps1 -- 从当前 DSH profile 卸掉本包（改之前自动备份 package.json）
# 不动 %USERPROFILE%\.dsh\shot-ask\；要一起清加 -PurgeData
# ============================================================================
param(
  [string]$Profile = $(if ($env:DSH_PROFILE -and $env:DSH_PROFILE -ne '') { $env:DSH_PROFILE } else { 'desktop' }),
  [switch]$PurgeData
)
$ErrorActionPreference = 'Stop'

$dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
$profDir = Join-Path $dshHome "profiles\$Profile"
$profPkgPath = Join-Path $profDir 'package.json'
$linkPath = Join-Path $profDir 'node_modules\dsh-shot-ask'

if (Test-Path $linkPath) {
  [System.IO.Directory]::Delete($linkPath, $false)
  Write-Output "目录联接已移除：$linkPath"
}

if (Test-Path $profPkgPath) {
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  Copy-Item $profPkgPath "$profPkgPath.bak-$stamp" -Force
  $prof = Get-Content $profPkgPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($prof.dependencies -and $prof.dependencies.PSObject.Properties['dsh-shot-ask']) {
    $prof.dependencies.PSObject.Properties.Remove('dsh-shot-ask')
  }
  if ($prof.dsh -and $prof.dsh.profile -and $prof.dsh.profile.bundles) {
    $kept = @($prof.dsh.profile.bundles | Where-Object { $_ -ne 'dsh-shot-ask' })
    $prof.dsh.profile | Add-Member -NotePropertyName bundles -NotePropertyValue $kept -Force
  }
  [System.IO.File]::WriteAllText($profPkgPath, ($prof | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
  Write-Output "profile\package.json 已清理（备份：$profPkgPath.bak-$stamp）"
}

if ($PurgeData) {
  $data = Join-Path $dshHome 'shot-ask'
  if (Test-Path $data) { Remove-Item $data -Recurse -Force; Write-Output "数据目录已删：$data" }
}

Write-Output ''
Write-Output '卸完了。重启 DSH 之后胶囊就不再出现。'
Write-Output '如果胶囊进程还活着（托盘里还有图标），先从托盘「退出」，或者杀掉 powershell 里的 shot-hud.ps1。'
