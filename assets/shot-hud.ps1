# ============================================================================
# shot-hud.ps1 — dsh-shot-ask 桌面半边（PowerShell 5.1 + WPF）
# ----------------------------------------------------------------------------
# 职责：
#   · 常驻桌面右下角的“截图提问”胶囊；全局热键 Alt+S / Alt+Shift+S。
#   · 冻结一帧屏幕 → 不透明全屏遮罩 → 拖框选区 → 裁 PNG → 写 ask.request。
#   · 每 700ms 轮询 answer-path / shot-state.json，在置顶浮窗里显示答案。
#   · 多张模式（最多 8 张）与批发送；会话选择器；托盘；位置记忆（hud.json v2）。
#   · P1：可配置热键；设置窗口；历史记录；胶囊/面板外观（主题、强调色、胶囊文字、面板字号）。
#
# 协议文件全部在 $DataDir 下（UTF-8 无 BOM；hud.log 例外说明见下）：
#   shot-hud.pid   HUD 写     自己的 PID
#   hud.json       HUD 读写   x/y/w/h（物理像素）+ px/py（DIP）+ mode
#   ask.request    HUD 写     'region' 或 {"mode":"batch","shots":[...]}
#   ask.text       HUD 写     空串
#   ask.target     HUD 读写   选中会话 id
#   sessions.want  HUD 写     ticks（让宿主立刻重 dump sessions.json）
#   sessions.json  宿主写     {at, items:[{id,title,ws,...}]}
#   answer-path    宿主写     本轮答案文件绝对路径
#   shot-state.json 宿主写    {text, kind, at}；HUD 只看 kind=ask-failed
#   stop.flag      宿主写     存在 → 优雅关闭
#   config.json    宿主读/HUD 读写   HUD 的 UI 字段：hotkeyAsk / hotkeySend / theme / accent / capsuleText / panelFontSize / historyMax
#   history.json   HUD 写     最近答案记录（最多 historyMax 条）
#   history\*.png  HUD 写     历史记录里的截图副本
#   _ask.png / _ask-batch-<HHmmssfff>-<n>.png  HUD 写
#   shot-hud.log   HUD 写     只有 -Log 时写：HH:mm:ss.fff<空格>消息\r\n
#
# 注意：本脚本必须保存为 UTF-8 **with BOM**，否则 PowerShell 5.1 会按 ANSI
# 解析中文注释并报语法错误。主循环必须是 $hud.Show() + Dispatcher.Run()，
# 绝不能用 ShowDialog() 当主循环。
# ============================================================================

param(
    [string]$DataDir = $null,
    [switch]$Log,
    [switch]$NoPidFile,
    [string]$SelfTestShot = '',
    [switch]$SelfTestOverlay,
    [switch]$SelfTestPanel,
    [switch]$SelfTestPanelShort,
    [switch]$SelfTestPill,
    [switch]$SelfTestAsk,
    [switch]$SelfTestPicker,
    [switch]$SelfTestMenu,
    [switch]$SelfTestSettings,
    [switch]$SelfTestHistory,
    [switch]$SelfTestClearCache,
    [switch]$SelfTestBatch,
    [switch]$SelfTestMulti,
    [int]$SelfTestAskSecs = 8
)

$ErrorActionPreference = 'Stop'
$script:HereDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ----------------------------------------------------------------------------
# 0) 数据目录 / 编码 / 文件路径（文件名一个都不能改）
# ----------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($DataDir)) {
    $dshHome = $env:DSH_HOME
    if ([string]::IsNullOrWhiteSpace($dshHome)) {
        $dshHome = Join-Path $env:USERPROFILE '.dsh'
    }
    $DataDir = Join-Path $dshHome 'shot-ask'
}
$DataDir = [System.IO.Path]::GetFullPath($DataDir)
$script:DataDir = $DataDir

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:EnableLog = [bool]$Log
$script:LogFile = Join-Path $DataDir 'shot-hud.log'

try {
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
} catch {
    Write-Output ("shot-hud: cannot create data dir: " + $_.Exception.Message)
    exit 1
}

$script:PidFile = Join-Path $DataDir 'shot-hud.pid'
$script:HudJsonFile = Join-Path $DataDir 'hud.json'
$script:AskRequestFile = Join-Path $DataDir 'ask.request'
$script:AskTextFile = Join-Path $DataDir 'ask.text'
$script:AskTargetFile = Join-Path $DataDir 'ask.target'
$script:SessionsFile = Join-Path $DataDir 'sessions.json'
$script:SessionsWantFile = Join-Path $DataDir 'sessions.want'
$script:AnswerPathFile = Join-Path $DataDir 'answer-path'
$script:ShotStateFile = Join-Path $DataDir 'shot-state.json'
$script:StopFile = Join-Path $DataDir 'stop.flag'
$script:ConfigFile = Join-Path $DataDir 'config.json'
$script:HistoryFile = Join-Path $DataDir 'history.json'
$script:HistoryDir = Join-Path $DataDir 'history'

# ----------------------------------------------------------------------------
# 日志（只在 -Log 打开；追加；任何日志失败都吞掉，绝不影响主流程）
# ----------------------------------------------------------------------------
function Log {
    param([string]$Message)
    if (-not $script:EnableLog) { return }
    try {
        $line = (Get-Date).ToString('HH:mm:ss.fff') + ' ' + [string]$Message + "`r`n"
        [System.IO.File]::AppendAllText($script:LogFile, $line, $script:Utf8NoBom)
    } catch {
        # 日志失败绝不影响主流程
    }
}

function Remove-PidFile {
    if (-not $script:wrotePid) { return }
    try {
        if ([System.IO.File]::Exists($script:PidFile)) {
            $cur = [System.IO.File]::ReadAllText($script:PidFile).Trim()
            if ($cur -eq [string]$PID) {
                [System.IO.File]::Delete($script:PidFile)
            }
        }
    } catch {
        # 忽略
    }
}

# ----------------------------------------------------------------------------
# 1) 单实例：pid 文件里是一个活着的 powershell 进程 → 直接退出
# ----------------------------------------------------------------------------
$script:wrotePid = $false
if (-not $NoPidFile) {
    $existingPid = 0
    try {
        if ([System.IO.File]::Exists($script:PidFile)) {
            $rawPid = [System.IO.File]::ReadAllText($script:PidFile).Trim()
            if ($rawPid -match '^\d+$') { $existingPid = [int]$rawPid }
        }
    } catch {
        $existingPid = 0
    }

    $alreadyRunning = $false
    if ($existingPid -gt 0) {
        try {
            $proc = Get-Process -Id $existingPid -ErrorAction SilentlyContinue
            if ($null -ne $proc -and ($proc.ProcessName -match '^(powershell|pwsh)$')) {
                $alreadyRunning = $true
            }
        } catch {
            $alreadyRunning = $false
        }
    }

    if ($alreadyRunning) {
        Write-Output "shot-hud already running (pid=$existingPid)"
        exit 0
    }

    [System.IO.File]::WriteAllText($script:PidFile, [string]$PID, $script:Utf8NoBom)
    $script:wrotePid = $true
}

Log 'show enter'

# ----------------------------------------------------------------------------
# 2) DPI 感知 + 原生 Win32 辅助（必须早于任何窗口创建）
# ----------------------------------------------------------------------------
$script:dpiMode = 'unknown'
try {
    $nativeCode = @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential)]
public struct ShotHudPoint {
    public int X;
    public int Y;
}

[StructLayout(LayoutKind.Sequential)]
public struct ShotHudRect {
    public int Left;
    public int Top;
    public int Right;
    public int Bottom;
}

[StructLayout(LayoutKind.Sequential)]
public struct ShotHudMonitorInfo {
    public int cbSize;
    public ShotHudRect rcMonitor;
    public ShotHudRect rcWork;
    public uint dwFlags;
}

public static class ShotHudNative {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("shcore.dll")]
    public static extern int SetProcessDpiAwareness(int value);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetWindowRect(IntPtr hWnd, out ShotHudRect lpRect);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr MonitorFromPoint(ShotHudPoint pt, uint dwFlags);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern bool GetMonitorInfo(IntPtr hMonitor, ref ShotHudMonitorInfo lpmi);

    [DllImport("gdi32.dll")]
    public static extern bool DeleteObject(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, uint dwFlags);

    public static int[] GetWindowRectArray(IntPtr hwnd) {
        ShotHudRect r;
        if (!GetWindowRect(hwnd, out r)) return null;
        return new int[] { r.Left, r.Top, r.Right, r.Bottom };
    }

    public static int[] GetMonitorWorkArea(int x, int y, uint flags) {
        ShotHudPoint pt;
        pt.X = x;
        pt.Y = y;
        IntPtr h = MonitorFromPoint(pt, flags);
        if (h == IntPtr.Zero) return null;
        ShotHudMonitorInfo mi = new ShotHudMonitorInfo();
        mi.cbSize = Marshal.SizeOf(typeof(ShotHudMonitorInfo));
        if (!GetMonitorInfo(h, ref mi)) return null;
        return new int[] { mi.rcWork.Left, mi.rcWork.Top, mi.rcWork.Right, mi.rcWork.Bottom };
    }

    public static int GetDpiForHwnd(IntPtr hwnd) {
        try {
            return (int)GetDpiForWindow(hwnd);
        } catch {
            return 0;
        }
    }
}
'@
    Add-Type -TypeDefinition $nativeCode -Language CSharp

    # per-monitor-v2（-4）；失败退 per-monitor(2)；再退 system-aware。
    try {
        if ([ShotHudNative]::SetProcessDpiAwarenessContext([IntPtr](-4))) {
            $script:dpiMode = 'per-monitor-v2'
        }
    } catch {
        $script:dpiMode = 'unknown'
    }
    if ($script:dpiMode -eq 'unknown') {
        try {
            if ([ShotHudNative]::SetProcessDpiAwareness(2) -eq 0) {
                $script:dpiMode = 'per-monitor'
            }
        } catch {
            $script:dpiMode = 'unknown'
        }
    }
    if ($script:dpiMode -eq 'unknown') {
        try {
            if ([ShotHudNative]::SetProcessDPIAware()) {
                $script:dpiMode = 'system'
            }
        } catch {
            $script:dpiMode = 'unknown'
        }
    }

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Xaml
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch { }
    try { [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch { }

    Log ("dpiMode=$($script:dpiMode)")
} catch {
    Log ("FATAL init: " + $_.Exception.Message)
    Remove-PidFile
    try { [Console]::Error.WriteLine("shot-hud init failed: " + $_.Exception.Message) } catch { }
    exit 1
}

# ----------------------------------------------------------------------------
# 3) 全局状态（所有事件回调里只碰 $script: 状态）
# ----------------------------------------------------------------------------
$script:hud = $null
$script:hwnd = [IntPtr]::Zero
$script:hwndSource = $null
$script:hudHook = $null
$script:initialized = $false
$script:closing = $false

$script:answerWin = $null
$script:pickerWin = $null
$script:tray = $null
$script:trayIcon = $null
$script:trayIconOwned = $false
$script:trayMenu = $null
$script:pollTimer = $null
$script:pendingPickerTimer = $null

$script:mode = 'single'
$script:batch = New-Object System.Collections.ArrayList
$script:BATCH_MAX = 8
$script:pickBusy = $false
$script:autoRect = $null
$script:askStartedAt = [DateTime]::MinValue
$script:lastAskAt = [DateTime]::MinValue
$script:askingSince = [DateTime]::MinValue
$script:AnswerFile = $null
$script:tick = 0
$script:lastTooltip = ''

# --- P1：UI 配置 / 外观 / 历史 / 设置窗口 -----------------------------------
$script:ui = $null
$script:palette = $null
$script:UIConfigDefaults = @{
    hotkeyAsk = 'Alt+S'
    hotkeySend = 'Alt+Shift+S'
    theme = 'light'
    accent = '#0F6CBD'
    capsuleText = '截图提问'
    panelFontSize = 13
    historyMax = 30
}
$script:hotkeyAskLabel = 'Alt+S'
$script:hotkeySendLabel = 'Alt+Shift+S'
$script:hotkeyAskOk = $false
$script:hotkeySendOk = $false
$script:lastAskShots = @()
$script:lastAskTitle = ''
$script:settingsWin = $null
$script:historyWin = $null
$script:historyItems = @()
$script:historyList = $null
$script:historyText = $null
$script:historyShotBtn = $null
$script:historyCount = $null
$script:settingsHkAsk = $null
$script:settingsHkSend = $null
$script:settingsCbTheme = $null
$script:settingsAccent = $null
$script:settingsCapsuleText = $null
$script:settingsCbFont = $null
$script:settingsCbHistory = $null
$script:settingsStatus = $null
$script:settingsSaveBtn = $null

$script:panelX = $null
$script:panelY = $null
$script:panelPosUser = $false
$script:panelDisplayText = ''
$script:savedCapsuleRect = $null
$script:lastCapsuleRect = $null

$script:frozenHudVisible = $null
$script:frozenPanelVisible = $null

$script:miSingle = $null
$script:miBatch = $null
$script:miSend = $null
$script:miCancel = $null
$script:miPicker = $null
$script:miReset = $null
$script:miSettings = $null
$script:miHistory = $null
$script:miClearCache = $null
$script:miHide = $null
$script:contextMenu = $null
$script:capsuleRoot = $null
$script:capsuleCard = $null
$script:capsuleLabelText = $null
$script:capsuleHotkeyText = $null
$script:capsuleHotkeyChip = $null
$script:capsuleIconStroke = $null
$script:capsuleIconFill = $null

$script:answerRoot = $null
$script:panelTitleText = $null
$script:panelHeader = $null
$script:panelTextBox = $null
$script:panelScroll = $null
$script:panelSendBtn = $null
$script:panelCopyBtn = $null
$script:panelCloseBtn = $null
$script:panelBg = $null
$script:panelShadowBg = $null

$script:pickerRoot = $null
$script:pickerList = $null
$script:pickerScroll = $null

$script:ovWin = $null
$script:ovRoot = $null
$script:ovSel = $null
$script:ovMask = $null
$script:ovHintText = $null
$script:ovSizeBox = $null
$script:ovSizeText = $null
$script:ovVs = $null
$script:ovScaleX = 1.0
$script:ovScaleY = 1.0
$script:ovStart = $null
$script:ovSelecting = $false
$script:ovResult = $null
$script:ovClosed = $false

$script:delayedActions = @{}
$script:selftestTimer = $null
$script:selftestExitTimer = $null
$script:selftestOverlayTimer = $null
$script:selftestMenuTimer = $null
$script:selftestPanelRenderTimer = $null
$script:selftestPath = ''
$script:selftestSample = ''
$script:selftestOverlayFlag = $false
$script:selftestAskSeconds = 8

$script:UiFontName = 'Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI'
$script:UiFontFamily = [System.Windows.Media.FontFamily]::new($script:UiFontName)
$script:panelTypeface = [System.Windows.Media.Typeface]::new($script:UiFontFamily)
$script:flatButtonStyle = $null
$script:menuItemStyle = $null
$script:trayAskItem = $null

function New-SolidBrush {
    param([string]$Hex)
    $c = [System.Windows.Media.ColorConverter]::ConvertFromString($Hex)
    $b = New-Object System.Windows.Media.SolidColorBrush($c)
    $b.Freeze()
    return $b
}
$script:panelTextBrush = New-SolidBrush '#1A1A1A'

# 清晰文字：WPF 默认 Ideal 排版在 125%/150% 缩放下小字号会发糊；
# Display 模式按整数像素对齐字形（配合 layout rounding）→ 次级文字变清楚。
function Enable-CrispText {
    param($W)
    try {
        [System.Windows.Media.TextOptions]::SetTextFormattingMode($W, [System.Windows.Media.TextFormattingMode]::Display)
        [System.Windows.Media.TextOptions]::SetTextRenderingMode($W, [System.Windows.Media.TextRenderingMode]::Grayscale)
        $W.UseLayoutRounding = $true
        $W.SnapsToDevicePixels = $true
    } catch { Log ("Enable-CrispText ERROR: " + $_.Exception.Message) }
}


$script:PanelSampleLong = @(
    '示例答案：这是一段用于自检的回答面板文本。'
    ''
    '1. 先确认截图里的窗口：右下角应该能看到白色胶囊，以及托盘图标。'
    '2. 冻结一帧屏幕后，在遮罩上拖出选区；松开左键即确认，Esc 或右键取消。'
    '3. 面板宽度会随最长的一行自适应（最小 280、最大 620），过长的行会自动换行；超过 60% 工作区高度时正文可以滚动。'
    '这一行故意写得很长很长，用来验证宽度上限 620 与自动换行：ABCDEFGHIJKLMNOPQRSTUVWXYZ 0123456789 abcdefghijklmnopqrstuvwxyz 中文测试中文测试中文测试中文测试。'
    ''
    '底部应该还能看到：拖动标题栏可以移动面板，右上角有“复制”和“✕”，多张模式下还有“发送”。'
) -join "`r`n"

$script:PanelSampleShort = @(
    '示例答案：截图里是一段 PowerShell 脚本。'
    '关键点是文件必须保存为 UTF-8 with BOM。'
) -join "`r`n"

# ----------------------------------------------------------------------------
# 4) 文件协议小工具
# ----------------------------------------------------------------------------

# 原子写：先写同目录临时文件，再用 MoveFileEx(REPLACE_EXISTING) 换名。
# 宿主用 fs.watch 盯 ask.request；这样不会读到半截 JSON。失败退化为直接写。
function Write-TextFile {
    param([string]$Path, [string]$Text)
    $tmp = $Path + '.tmp-' + $PID + '-' + [System.Guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        [System.IO.File]::WriteAllText($tmp, [string]$Text, $script:Utf8NoBom)
        $ok = $false
        try {
            $ok = [ShotHudNative]::MoveFileEx($tmp, $Path, [uint32](0x1 -bor 0x8))
        } catch {
            $ok = $false
        }
        if (-not $ok) {
            [System.IO.File]::WriteAllText($Path, [string]$Text, $script:Utf8NoBom)
            try {
                if ([System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) }
            } catch { }
        }
    } catch {
        try {
            if ([System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) }
        } catch { }
        throw
    }
}

function Read-TextTrim {
    param([string]$Path)
    try {
        if (-not [System.IO.File]::Exists($Path)) { return '' }
        $s = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        return ([string]$s).TrimStart([char]0xFEFF).Trim()
    } catch {
        return ''
    }
}

function Read-HudJsonObject {
    try {
        if (-not [System.IO.File]::Exists($script:HudJsonFile)) { return $null }
        $raw = [System.IO.File]::ReadAllText($script:HudJsonFile, [System.Text.Encoding]::UTF8)
        $raw = ([string]$raw).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $j = $raw | ConvertFrom-Json
        if ($null -eq $j) { return $null }
        if ($j -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        return $j
    } catch {
        return $null
    }
}

function ConvertTo-DoubleOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        $d = [double]$Value
        if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $null }
        return $d
    } catch {
        return $null
    }
}

# hud.json v2：读旧对象 → 合并字段 → 压缩一行写回；保留其它字段（v/updatedAt 除外）。
function Update-HudJson {
    param([hashtable]$Changes)
    try {
        $obj = Read-HudJsonObject
        if ($null -eq $obj) {
            $obj = [pscustomobject]@{}
        }
        if ($null -ne $Changes) {
            foreach ($k in @($Changes.Keys)) {
                Add-Member -InputObject $obj -MemberType NoteProperty -Name ([string]$k) -Value $Changes[$k] -Force
            }
        }
        # mode 始终落到 v2 配置里；写位置时保留旧 mode，没有旧值时补当前 mode。
        if ($null -eq $Changes -or (-not $Changes.ContainsKey('mode'))) {
            Add-Member -InputObject $obj -MemberType NoteProperty -Name 'mode' -Value ([string]$script:mode) -Force
        }
        Add-Member -InputObject $obj -MemberType NoteProperty -Name 'v' -Value 2 -Force
        Add-Member -InputObject $obj -MemberType NoteProperty -Name 'updatedAt' -Value ((Get-Date).ToString('o')) -Force
        $json = $obj | ConvertTo-Json -Compress -Depth 8
        Write-TextFile $script:HudJsonFile ([string]$json)
    } catch {
        Log ("hud.json write ERROR: " + $_.Exception.Message)
    }
}

function Read-Sessions {
    $result = New-Object System.Collections.ArrayList
    try {
        if (-not [System.IO.File]::Exists($script:SessionsFile)) { return @() }
        $raw = [System.IO.File]::ReadAllText($script:SessionsFile, [System.Text.Encoding]::UTF8)
        $raw = ([string]$raw).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $j = $raw | ConvertFrom-Json
        if ($null -eq $j) { return @() }
        $items = $j.items
        if ($null -eq $items) { return @() }
        foreach ($it in @($items)) {
            if ($null -eq $it) { continue }
            $id = ''
            $title = ''
            $ws = ''
            try { $id = [string]$it.id } catch { $id = '' }
            try { $title = [string]$it.title } catch { $title = '' }
            try { $ws = [string]$it.ws } catch { $ws = '' }
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            [void]$result.Add([pscustomobject]@{ id = $id; title = $title; ws = $ws })
        }
    } catch {
        Log ("sessions read ERROR: " + $_.Exception.Message)
        return @()
    }
    return $result.ToArray()
}

function Get-CurSessionTitle {
    $id = Read-TextTrim $script:AskTargetFile
    if ([string]::IsNullOrWhiteSpace($id)) {
        return '（默认：最近活跃的那段）'
    }
    foreach ($s in @(Read-Sessions)) {
        if ([string]$s.id -eq $id) {
            if (-not [string]::IsNullOrWhiteSpace([string]$s.title)) {
                return [string]$s.title
            }
            break
        }
    }
    if ($id.Length -gt 22) { return $id.Substring(0, 22) }
    return $id
}

function Update-HudTooltip {
    try {
        if ($null -eq $script:hud) { return }
        $title = Get-CurSessionTitle
        $text = "截图提问 · $($script:hotkeyAskLabel)`n发往：$title"
        if ($text -ne $script:lastTooltip) {
            $script:hud.ToolTip = $text
            $script:lastTooltip = $text
        }
    } catch {
        Log ("tooltip ERROR: " + $_.Exception.Message)
    }
}

function Touch-SessionsWant {
    try {
        Write-TextFile $script:SessionsWantFile ([string][DateTime]::UtcNow.Ticks)
    } catch {
        Log ("sessions.want write ERROR: " + $_.Exception.Message)
    }
}

function Update-AnswerFile {
    try {
        if (-not [System.IO.File]::Exists($script:AnswerPathFile)) { return }
        $raw = [System.IO.File]::ReadAllText($script:AnswerPathFile, [System.Text.Encoding]::UTF8)
        $p = ([string]$raw).TrimStart([char]0xFEFF).Trim()
        if (-not [string]::IsNullOrWhiteSpace($p) -and $p -ne $script:AnswerFile) {
            $script:AnswerFile = $p
            Log "answer file -> $p"
        }
    } catch {
        Log ("Update-AnswerFile ERROR: " + $_.Exception.Message)
    }
}

# ----------------------------------------------------------------------------
# 4b) P1：UI 配置（config.json 的 HUD 字段）、热键解析、外观
# ----------------------------------------------------------------------------
function Read-RawConfigObject {
    try {
        if (-not [System.IO.File]::Exists($script:ConfigFile)) { return $null }
        $raw = [System.IO.File]::ReadAllText($script:ConfigFile, [System.Text.Encoding]::UTF8)
        $raw = ([string]$raw).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $j = $raw | ConvertFrom-Json
        if ($null -eq $j -or $j -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        return $j
    } catch {
        Log ("config read ERROR: " + $_.Exception.Message)
        return $null
    }
}

function Get-ConfigStringProp {
    param($Obj, [string]$Name, [string]$Default)
    try {
        if ($null -eq $Obj) { return $Default }
        $p = $Obj.PSObject.Properties[$Name]
        if ($null -eq $p -or $null -eq $p.Value) { return $Default }
        $s = [string]$p.Value
        if ([string]::IsNullOrWhiteSpace($s)) { return $Default }
        return $s.Trim()
    } catch {
        return $Default
    }
}

function Read-UiConfig {
    $d = $script:UIConfigDefaults
    $ui = @{
        hotkeyAsk = [string]$d.hotkeyAsk
        hotkeySend = [string]$d.hotkeySend
        theme = [string]$d.theme
        accent = [string]$d.accent
        capsuleText = [string]$d.capsuleText
        panelFontSize = [int]$d.panelFontSize
        historyMax = [int]$d.historyMax
    }
    $raw = Read-RawConfigObject
    if ($null -ne $raw) {
        $ui.hotkeyAsk = Get-ConfigStringProp $raw 'hotkeyAsk' $ui.hotkeyAsk
        $ui.hotkeySend = Get-ConfigStringProp $raw 'hotkeySend' $ui.hotkeySend
        $t = (Get-ConfigStringProp $raw 'theme' $ui.theme).ToLowerInvariant()
        if ($t -ne 'light' -and $t -ne 'dark') { $t = [string]$d.theme }
        $ui.theme = $t
        $a = Get-ConfigStringProp $raw 'accent' $ui.accent
        if ($a -notmatch '^#[0-9a-fA-F]{6}$') { $a = [string]$d.accent }
        $ui.accent = $a
        $ct = Get-ConfigStringProp $raw 'capsuleText' $ui.capsuleText
        if ($ct.Length -gt 16) { $ct = $ct.Substring(0, 16) }
        $ui.capsuleText = $ct
        $fs = 0
        try { $fs = [int]$raw.panelFontSize } catch { $fs = 0 }
        if ($fs -lt 11 -or $fs -gt 18) { $fs = [int]$d.panelFontSize }
        $ui.panelFontSize = $fs
        $hm = 0
        try { $hm = [int]$raw.historyMax } catch { $hm = 0 }
        if ($hm -lt 5 -or $hm -gt 100) { $hm = [int]$d.historyMax }
        $ui.historyMax = $hm
    }
    $script:ui = $ui
    return $ui
}

function Save-UiConfig {
    param([hashtable]$Values)
    $obj = Read-RawConfigObject
    if ($null -eq $obj) { $obj = New-Object System.Management.Automation.PSCustomObject }
    foreach ($k in @($Values.Keys)) {
        Add-Member -InputObject $obj -MemberType NoteProperty -Name ([string]$k) -Value $Values[$k] -Force
    }
    $json = $obj | ConvertTo-Json -Depth 8
    Write-TextFile $script:ConfigFile ([string]$json)
}

# "Alt+S" / "Ctrl+Alt+Q" / "F9" → @{ Ok; Error; Label; Modifiers; Vk }
# Modifiers: MOD_ALT=1, MOD_CONTROL=2, MOD_SHIFT=4, MOD_WIN=8；统一加 MOD_NOREPEAT(0x4000)。
function ConvertTo-HotkeySpec {
    param([string]$Text)
    $bad = @{ Ok = $false; Error = ''; Label = ''; Modifiers = [uint32]0; Vk = [uint32]0 }
    $s = ([string]$Text).Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { $bad.Error = '快捷键为空'; return $bad }
    $parts = @($s -split '\s*\+\s*')
    $mods = 0
    $key = ''
    $modNames = @{ 'ALT' = 1; 'CTRL' = 2; 'CONTROL' = 2; 'SHIFT' = 4; 'WIN' = 8; 'WINDOWS' = 8; 'META' = 8 }
    foreach ($p in $parts) {
        $u = ([string]$p).Trim().ToUpperInvariant()
        if ($u.Length -eq 0) { continue }
        if ($modNames.ContainsKey($u)) {
            $mods = $mods -bor [int]$modNames[$u]
        } else {
            if ($key.Length -gt 0) { $bad.Error = "只能有一个主键：$s"; return $bad }
            $key = $u
        }
    }
    if ($key.Length -eq 0) { $bad.Error = '缺少主键（例如 S）'; return $bad }
    $vk = -1
    $keyLabel = $key
    if ($key.Length -eq 1) {
        $c = [int][char]$key
        if (($c -ge 65 -and $c -le 90) -or ($c -ge 48 -and $c -le 57)) { $vk = $c }
    }
    if ($vk -lt 0 -and $key -match '^F([1-9]|1[0-9]|2[0-4])$') {
        $n = [int]$Matches[1]
        $vk = 0x70 + ($n - 1)
        $keyLabel = "F$n"
    }
    if ($vk -lt 0) {
        $named = @{
            'SPACE' = 0x20; 'TAB' = 0x09; 'ENTER' = 0x0D; 'ESC' = 0x1B; 'ESCAPE' = 0x1B
            'BACKSPACE' = 0x08; 'DELETE' = 0x2E; 'DEL' = 0x2E; 'INSERT' = 0x2D; 'INS' = 0x2D
            'HOME' = 0x24; 'END' = 0x23; 'PAGEUP' = 0x21; 'PAGEDOWN' = 0x22
            'PRINTSCREEN' = 0x2C; 'PRTSC' = 0x2C
        }
        if ($named.ContainsKey($key)) { $vk = [int]$named[$key] } else { $bad.Error = "不认识的键：$key（可用 A–Z、0–9、F1–F24、Space/Tab/Enter/Esc 等）"; return $bad }
    }
    $isFn = ($key -match '^F([1-9]|1[0-9]|2[0-4])$')
    if ($mods -eq 0 -and -not $isFn) {
        $bad.Error = '请至少加一个修饰键（Ctrl / Alt / Shift / Win），F1–F24 除外'
        return $bad
    }
    $order = @()
    if ($mods -band 2) { $order += 'Ctrl' }
    if ($mods -band 1) { $order += 'Alt' }
    if ($mods -band 4) { $order += 'Shift' }
    if ($mods -band 8) { $order += 'Win' }
    $order += $keyLabel
    return @{ Ok = $true; Error = ''; Label = ($order -join '+'); Modifiers = [uint32]($mods -bor 0x4000); Vk = [uint32]$vk }
}

# 只是刷新显示用的标签；不注册热键（注册在 Initialize-Hud / 保存设置时做）
function Sync-HotkeyLabels {
    if ($null -eq $script:ui) { Read-UiConfig | Out-Null }
    $a = ConvertTo-HotkeySpec ([string]$script:ui.hotkeyAsk)
    if (-not $a.Ok) { $a = ConvertTo-HotkeySpec ([string]$script:UIConfigDefaults.hotkeyAsk) }
    $b = ConvertTo-HotkeySpec ([string]$script:ui.hotkeySend)
    if (-not $b.Ok) { $b = ConvertTo-HotkeySpec ([string]$script:UIConfigDefaults.hotkeySend) }
    $script:hotkeyAskLabel = [string]$a.Label
    $script:hotkeySendLabel = [string]$b.Label
}

function Get-UiPalette {
    $accent = '#0F6CBD'
    if ($null -ne $script:ui) { $accent = [string]$script:ui.accent }
    $dark = ($null -ne $script:ui -and [string]$script:ui.theme -eq 'dark')
    if ($dark) {
        return @{
            theme = 'dark'; accent = $accent
            bg = '#202020'; bgAlt = '#2B2B2B'; text = '#F2F2F2'; subtext = '#A8A8A8'
            border = '#40FFFFFF'; borderHover = '#66FFFFFF'
            capsuleBg = '#E6202020'; capsuleHoverBg = '#F22B2B2B'
            chipBg = '#33FFFFFF'; chipText = '#D0D0D0'
            buttonHover = '#333333'; buttonPressed = '#3F3F3F'
        }
    }
    return @{
        theme = 'light'; accent = $accent
        bg = '#FFFFFF'; bgAlt = '#F3F3F3'; text = '#1A1A1A'; subtext = '#606060'
        border = '#1A000000'; borderHover = '#33000000'
        capsuleBg = '#FFFFFFF0'; capsuleHoverBg = '#FFFFFFFF'
        chipBg = '#F3F3F3'; chipText = '#606060'
        buttonHover = '#F3F3F3'; buttonPressed = '#E8E8E8'
    }
}

function Update-HotkeyDisplays {
    try {
        if ($null -ne $script:capsuleHotkeyText) { $script:capsuleHotkeyText.Text = [string]$script:hotkeyAskLabel }
        if ($null -ne $script:tray) {
            try { $script:tray.Text = ('截图提问 · ' + [string]$script:hotkeyAskLabel) } catch { }
        }
        if ($null -ne $script:trayAskItem) {
            try { $script:trayAskItem.Text = ('截图提问（' + [string]$script:hotkeyAskLabel + '）') } catch { }
        }
        Update-HudTooltip
    } catch {
        Log ("Update-HotkeyDisplays ERROR: " + $_.Exception.Message)
    }
}

# 重新套用主题 / 强调色 / 胶囊文字 / 面板字号（capsule、answer panel、context menu）
function Apply-Appearance {
    if ($null -eq $script:ui) { Read-UiConfig | Out-Null }
    $p = Get-UiPalette
    $script:palette = $p
    $script:flatButtonStyle = $null
    try {
        if ($null -ne $script:capsuleCard) {
            $script:capsuleCard.Background = New-SolidBrush ([string]$p.capsuleBg)
            $script:capsuleCard.BorderBrush = New-SolidBrush ([string]$p.border)
        }
        if ($null -ne $script:capsuleLabelText) {
            $script:capsuleLabelText.Text = [string]$script:ui.capsuleText
            $script:capsuleLabelText.Foreground = New-SolidBrush ([string]$p.text)
        }
        if ($null -ne $script:capsuleHotkeyText) {
            $script:capsuleHotkeyText.Text = [string]$script:hotkeyAskLabel
            $script:capsuleHotkeyText.Foreground = New-SolidBrush ([string]$p.chipText)
        }
        if ($null -ne $script:capsuleHotkeyChip) { $script:capsuleHotkeyChip.Background = New-SolidBrush ([string]$p.chipBg) }
        if ($null -ne $script:capsuleIconStroke) { $script:capsuleIconStroke.Stroke = New-SolidBrush ([string]$p.accent) }
        if ($null -ne $script:capsuleIconFill) { $script:capsuleIconFill.Fill = New-SolidBrush ([string]$p.accent) }
    } catch { Log ("Apply-Appearance capsule ERROR: " + $_.Exception.Message) }

    try {
        if ($null -ne $script:answerWin) {
            if ($null -ne $script:panelBg) {
                $script:panelBg.Background = New-SolidBrush ([string]$p.bg)
                $script:panelBg.BorderBrush = New-SolidBrush ([string]$p.border)
            }
            if ($null -ne $script:panelShadowBg) { $script:panelShadowBg.Background = New-SolidBrush ([string]$p.bg) }
            if ($null -ne $script:panelTitleText) { $script:panelTitleText.Foreground = New-SolidBrush ([string]$p.subtext) }
            if ($null -ne $script:panelTextBox) {
                $script:panelTextBox.Foreground = New-SolidBrush ([string]$p.text)
                $script:panelTextBox.FontSize = [double]$script:ui.panelFontSize
            }
            foreach ($b in @($script:panelCopyBtn, $script:panelCloseBtn)) {
                if ($null -ne $b) {
                    $b.Foreground = New-SolidBrush ([string]$p.subtext)
                    $b.Style = Get-FlatButtonStyle
                }
            }
            if ($null -ne $script:panelSendBtn) {
                $script:panelSendBtn.Foreground = New-SolidBrush ([string]$p.accent)
                $script:panelSendBtn.Style = Get-FlatButtonStyle
            }
        }
    } catch { Log ("Apply-Appearance panel ERROR: " + $_.Exception.Message) }

    if ($null -ne $script:hud) {
        try {
            Build-ContextMenu
            Update-MenuState
        } catch { Log ("Apply-Appearance menu ERROR: " + $_.Exception.Message) }
    }
    Update-HotkeyDisplays
}

# ----------------------------------------------------------------------------
# 5) 位置 / 显示器几何
# ----------------------------------------------------------------------------

# flags: 1=MONITOR_DEFAULTTOPRIMARY, 2=MONITOR_DEFAULTTONEAREST；返回物理像素
function Get-MonitorWorkArea {
    param([int]$X, [int]$Y, [uint32]$Flags = 2)
    try {
        $arr = [ShotHudNative]::GetMonitorWorkArea($X, $Y, $Flags)
        if ($arr -and $arr.Length -eq 4) {
            return @{
                Left = [int]$arr[0]
                Top = [int]$arr[1]
                Right = [int]$arr[2]
                Bottom = [int]$arr[3]
            }
        }
    } catch {
        Log ("GetMonitorWorkArea ERROR: " + $_.Exception.Message)
    }
    try {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        return @{ Left = [int]$wa.Left; Top = [int]$wa.Top; Right = [int]$wa.Right; Bottom = [int]$wa.Bottom }
    } catch {
        return $null
    }
}

function Get-ScaleForHwnd {
    param([IntPtr]$Hwnd)
    $dpi = 0
    if ($Hwnd -ne [IntPtr]::Zero) {
        try { $dpi = [ShotHudNative]::GetDpiForHwnd($Hwnd) } catch { $dpi = 0 }
    }
    if ($dpi -le 0) { $dpi = 96 }
    return ([double]$dpi / 96.0)
}

function Get-CapsuleScale {
    return (Get-ScaleForHwnd $script:hwnd)
}

function Get-CapsuleRectPhysical {
    if ($script:hwnd -eq [IntPtr]::Zero) {
        return $script:lastCapsuleRect
    }
    try {
        $arr = [ShotHudNative]::GetWindowRectArray($script:hwnd)
        if ($arr -and $arr.Length -eq 4) {
            $w = [int]$arr[2] - [int]$arr[0]
            $h = [int]$arr[3] - [int]$arr[1]
            if ($w -gt 0 -and $h -gt 0) {
                $r = @{ X = [int]$arr[0]; Y = [int]$arr[1]; W = $w; H = $h }
                $script:lastCapsuleRect = $r
                return $r
            }
        }
    } catch {
        Log ("GetWindowRect ERROR: " + $_.Exception.Message)
    }
    return $script:lastCapsuleRect
}

function Move-CapsuleWindow {
    param([int]$X, [int]$Y, [int]$W, [int]$H)
    if ($script:hwnd -eq [IntPtr]::Zero) { return }
    try {
        $flags = [uint32](0x0004 -bor 0x0010)  # SWP_NOZORDER | SWP_NOACTIVATE
        $ok = [ShotHudNative]::SetWindowPos($script:hwnd, [IntPtr]::Zero, $X, $Y, $W, $H, $flags)
        if ($ok) {
            $script:lastCapsuleRect = @{ X = $X; Y = $Y; W = $W; H = $H }
        }
    } catch {
        Log ("SetWindowPos ERROR: " + $_.Exception.Message)
    }
}

function Get-WorkAreaDipForPoint {
    param([int]$PhysicalX, [int]$PhysicalY, [double]$Scale)
    if ($Scale -le 0) { $Scale = 1.0 }
    $work = Get-MonitorWorkArea $PhysicalX $PhysicalY 2
    if ($null -eq $work) { $work = Get-MonitorWorkArea 0 0 1 }
    if ($null -eq $work) { return $null }
    return @{
        Left = ([double]$work.Left / $Scale)
        Top = ([double]$work.Top / $Scale)
        Right = ([double]$work.Right / $Scale)
        Bottom = ([double]$work.Bottom / $Scale)
    }
}

# 主显示器工作区右下角，离右/下各 24 物理像素
function Reset-CapsuleToPrimary {
    try {
        $work = Get-MonitorWorkArea 0 0 1
        if ($null -eq $work) { return }
        $r = Get-CapsuleRectPhysical
        if ($null -eq $r) {
            $w = 200
            $h = 60
        } else {
            $w = [int]$r.W
            $h = [int]$r.H
        }
        $x = [int]($work.Right - $w - 24)
        $y = [int]($work.Bottom - $h - 24)
        if ($x -lt $work.Left) { $x = $work.Left }
        if ($y -lt $work.Top) { $y = $work.Top }
        Move-CapsuleWindow $x $y $w $h
        # DPI/布局可能改变物理尺寸，再按实际尺寸贴一次右下角
        $nr = Get-CapsuleRectPhysical
        if ($null -ne $nr) {
            $nx = [int]($work.Right - $nr.W - 24)
            $ny = [int]($work.Bottom - $nr.H - 24)
            if ($nx -lt $work.Left) { $nx = $work.Left }
            if ($ny -lt $work.Top) { $ny = $work.Top }
            if ($nx -ne $nr.X -or $ny -ne $nr.Y) {
                Move-CapsuleWindow $nx $ny ([int]$nr.W) ([int]$nr.H)
            }
        }
    } catch {
        Log ("Reset-CapsuleToPrimary ERROR: " + $_.Exception.Message)
    }
}

function Reset-CapsulePosition {
    try {
        Reset-CapsuleToPrimary
        Save-HudPos
        if ($null -ne $script:answerWin -and $script:answerWin.IsVisible -and (-not $script:panelPosUser)) {
            Sync-PanelAnchor
        }
    } catch {
        Log ("Reset-CapsulePosition ERROR: " + $_.Exception.Message)
    }
}

function Apply-InitialCapsulePosition {
    try {
        $rect = $script:savedCapsuleRect
        if ($null -ne $rect) {
            $midX = [int]($rect.X + [double]$rect.W / 2.0)
            $midY = [int]($rect.Y + [double]$rect.H / 2.0)
            $work = Get-MonitorWorkArea $midX $midY 2
            if ($null -ne $work) {
                $ww = [Math]::Max(1, $work.Right - $work.Left)
                $wh = [Math]::Max(1, $work.Bottom - $work.Top)
                $w = [Math]::Min([int]$rect.W, $ww)
                $h = [Math]::Min([int]$rect.H, $wh)
                $x = [Math]::Max($work.Left, [Math]::Min([int]$rect.X, ($work.Right - $w)))
                $y = [Math]::Max($work.Top, [Math]::Min([int]$rect.Y, ($work.Bottom - $h)))
                Move-CapsuleWindow $x $y $w $h
                Log "capsule restored at ${x},${y} ${w}x${h}"
                $script:hud.UpdateLayout()
                return
            }
        }
        Reset-CapsuleToPrimary
        $r = Get-CapsuleRectPhysical
        if ($null -ne $r) {
            Log "capsule placed at $($r.X),$($r.Y) $($r.W)x$($r.H)"
        }
    } catch {
        Log ("Apply-InitialCapsulePosition ERROR: " + $_.Exception.Message)
    } finally {
        try { $script:hud.Opacity = 1 } catch { }
    }
}

function Save-HudPos {
    try {
        $r = Get-CapsuleRectPhysical
        if ($null -eq $r) { return }
        $script:lastCapsuleRect = $r
        Update-HudJson @{ x = [int]$r.X; y = [int]$r.Y; w = [int]$r.W; h = [int]$r.H }
    } catch {
        Log ("Save-HudPos ERROR: " + $_.Exception.Message)
    }
}

function Save-HudMode {
    try {
        Update-HudJson @{ mode = [string]$script:mode }
    } catch {
        Log ("Save-HudMode ERROR: " + $_.Exception.Message)
    }
}

function Save-PanelPos {
    try {
        if ($null -eq $script:answerWin) { return }
        $x = [double]$script:answerWin.Left
        $y = [double]$script:answerWin.Top
        if ([double]::IsNaN($x) -or [double]::IsNaN($y)) { return }
        $script:panelX = $x
        $script:panelY = $y
        $script:panelPosUser = $true
        $ix = [int][Math]::Round($x)
        $iy = [int][Math]::Round($y)
        Update-HudJson @{ px = $ix; py = $iy }
        Log "panel pos saved -> ${ix},${iy}"
    } catch {
        Log ("Save-PanelPos ERROR: " + $_.Exception.Message)
    }
}

function Restore-StartupSettings {
    $cfg = Read-HudJsonObject
    if ($null -ne $cfg) {
        $m = ''
        try { $m = [string]$cfg.mode } catch { $m = '' }
        if ($m -eq 'batch' -or $m -eq 'single') {
            $script:mode = $m
        }

        $px = $null
        $py = $null
        try { $px = ConvertTo-DoubleOrNull $cfg.px } catch { $px = $null }
        try { $py = ConvertTo-DoubleOrNull $cfg.py } catch { $py = $null }
        if ($null -ne $px -and $null -ne $py) {
            $script:panelX = $px
            $script:panelY = $py
            $script:panelPosUser = $true
        }

        $x = $null; $y = $null; $w = $null; $h = $null
        try { $x = ConvertTo-DoubleOrNull $cfg.x } catch { $x = $null }
        try { $y = ConvertTo-DoubleOrNull $cfg.y } catch { $y = $null }
        try { $w = ConvertTo-DoubleOrNull $cfg.w } catch { $w = $null }
        try { $h = ConvertTo-DoubleOrNull $cfg.h } catch { $h = $null }
        if ($null -ne $x -and $null -ne $y -and $null -ne $w -and $null -ne $h -and $w -gt 0 -and $h -gt 0) {
            $script:savedCapsuleRect = @{
                X = [int][Math]::Round($x)
                Y = [int][Math]::Round($y)
                W = [int][Math]::Round($w)
                H = [int][Math]::Round($h)
            }
        }
    }
    Log "mode restored = $($script:mode)"
}

# ----------------------------------------------------------------------------
# 6) 通用 UI 小件
# ----------------------------------------------------------------------------
function Get-FlatButtonStyle {
    if ($null -ne $script:flatButtonStyle) { return $script:flatButtonStyle }
    $xaml = @'
<Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
       xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
       TargetType="{x:Type Button}">
  <Setter Property="Background" Value="Transparent"/>
  <Setter Property="BorderThickness" Value="0"/>
  <Setter Property="Padding" Value="0"/>
  <Setter Property="Cursor" Value="Hand"/>
  <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
  <Setter Property="FontFamily" Value="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"/>
  <Setter Property="FontSize" Value="11.5"/>
  <Setter Property="Foreground" Value="#606060"/>
  <Setter Property="HorizontalContentAlignment" Value="Center"/>
  <Setter Property="VerticalContentAlignment" Value="Center"/>
  <Setter Property="Template">
    <Setter.Value>
      <ControlTemplate TargetType="{x:Type Button}">
        <Border x:Name="Bd" Background="{TemplateBinding Background}"
                BorderBrush="{TemplateBinding BorderBrush}"
                BorderThickness="{TemplateBinding BorderThickness}"
                CornerRadius="4" Padding="{TemplateBinding Padding}"
                SnapsToDevicePixels="True">
          <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                            VerticalAlignment="{TemplateBinding VerticalContentAlignment}"
                            RecognizesAccessKey="True"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True">
            <Setter TargetName="Bd" Property="Background" Value="#F3F3F3"/>
          </Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="Bd" Property="Background" Value="#E8E8E8"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False">
            <Setter Property="Opacity" Value="0.35"/>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate>
    </Setter.Value>
  </Setter>
</Style>
'@
    $pal = Get-UiPalette
    $xaml = $xaml.Replace('#606060', [string]$pal.subtext).Replace('#F3F3F3', [string]$pal.buttonHover).Replace('#E8E8E8', [string]$pal.buttonPressed)
    $style = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $script:flatButtonStyle = $style
    return $style
}

function New-TextBlock {
    param(
        [string]$Text = '',
        [double]$FontSize = 12.5,
        [string]$Color = '#1A1A1A',
        [string]$Weight = 'Normal'
    )
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.FontFamily = $script:UiFontFamily
    $tb.FontSize = $FontSize
    $tb.Foreground = New-SolidBrush $Color
    if ($Weight -eq 'SemiBold') {
        $tb.FontWeight = [System.Windows.FontWeights]::SemiBold
    }
    return $tb
}

# ----------------------------------------------------------------------------
# 7) 胶囊主窗口
# ----------------------------------------------------------------------------
function Build-CapsuleWindow {
    $hud = New-Object System.Windows.Window
    $hud.Title = 'DSH-SHOT-ASK-HUD'
    $hud.WindowStyle = [System.Windows.WindowStyle]::None
    $hud.AllowsTransparency = $true
    $hud.Background = [System.Windows.Media.Brushes]::Transparent
    $hud.Topmost = $true
    $hud.ShowInTaskbar = $false
    $hud.ResizeMode = [System.Windows.ResizeMode]::NoResize
    $hud.SizeToContent = [System.Windows.SizeToContent]::WidthAndHeight
    $hud.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $hud.Cursor = [System.Windows.Input.Cursors]::Hand
    $hud.ToolTip = ('截图提问 · ' + [string]$script:hotkeyAskLabel)
    $hud.FontFamily = $script:UiFontFamily
    Enable-CrispText $hud
    $hud.Opacity = 0.0

    $root = [System.Windows.Markup.XamlReader]::Parse(@'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      Margin="4" Background="Transparent">
  <Border x:Name="Card" Height="44" CornerRadius="22" Background="#FFFFFFF0"
          BorderBrush="#24000000" BorderThickness="1" Padding="14,0,14,0"
          SnapsToDevicePixels="True">
    <Border.Effect>
      <DropShadowEffect BlurRadius="12" ShadowDepth="2" Direction="270" Opacity="0.18" Color="#000000"/>
    </Border.Effect>
    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
      <Grid Width="18" Height="18" VerticalAlignment="Center" Margin="0,0,8,0">
        <Path x:Name="IconStroke" Stroke="#0F6CBD" StrokeThickness="1.6" StrokeStartLineCap="Round" StrokeEndLineCap="Round"
              StrokeLineJoin="Round" Stretch="None" HorizontalAlignment="Left" VerticalAlignment="Top"
              Data="M 2,6 L 2,2 L 6,2 M 12,2 L 16,2 L 16,6 M 16,12 L 16,16 L 12,16 M 6,16 L 2,16 L 2,12"/>
        <Path x:Name="IconFill" Fill="#0F6CBD" Stretch="None" HorizontalAlignment="Left" VerticalAlignment="Top"
              Data="M 9,7 A 2,2 0 1 0 9,11 A 2,2 0 1 0 9,7 Z"/>
      </Grid>
      <TextBlock x:Name="CapsuleLabel" Text="截图提问" FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                 FontSize="13.5" Foreground="#1A1A1A" VerticalAlignment="Center"/>
      <Border x:Name="HotkeyChip" Background="#F3F3F3" CornerRadius="4" Padding="6,2,6,2" Margin="10,0,0,0" VerticalAlignment="Center">
        <TextBlock x:Name="CapsuleHotkey" Text="Alt+S" FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                   FontSize="10.5" Foreground="#606060"/>
      </Border>
    </StackPanel>
  </Border>
</Grid>
'@)
    $hud.Content = $root

    $script:hud = $hud
    $script:capsuleRoot = $root
    $script:capsuleCard = $root.FindName('Card')
    $script:capsuleLabelText = $root.FindName('CapsuleLabel')
    $script:capsuleHotkeyText = $root.FindName('CapsuleHotkey')
    $script:capsuleHotkeyChip = $root.FindName('HotkeyChip')
    $script:capsuleIconStroke = $root.FindName('IconStroke')
    $script:capsuleIconFill = $root.FindName('IconFill')

    $card = $script:capsuleCard
    if ($null -ne $card) {
        $card.Add_MouseEnter({
            try {
                if ($null -ne $script:capsuleCard) {
                    $hp = if ($null -ne $script:palette) { $script:palette } else { Get-UiPalette }
                    $script:capsuleCard.Background = New-SolidBrush ([string]$hp.capsuleHoverBg)
                    $script:capsuleCard.BorderBrush = New-SolidBrush ([string]$hp.borderHover)
                }
            } catch { Log ("capsule hover ERROR: " + $_.Exception.Message) }
        })
        $card.Add_MouseLeave({
            try {
                if ($null -ne $script:capsuleCard) {
                    $hp = if ($null -ne $script:palette) { $script:palette } else { Get-UiPalette }
                    $script:capsuleCard.Background = New-SolidBrush ([string]$hp.capsuleBg)
                    $script:capsuleCard.BorderBrush = New-SolidBrush ([string]$hp.border)
                }
            } catch { Log ("capsule hover ERROR: " + $_.Exception.Message) }
        })
    }

    # 左键：按下记起点；拖动超过 6 DIP → DragMove 拖窗口并保存位置；没拖动 → 松手时提问。
    # （0.5.1 clean-room 重写时漏了胶囊拖动，2026-12-17 补回）
    $script:capsulePressed = $false
    $script:capsuleDragging = $false
    $script:capsulePressPoint = $null
    $hud.Add_MouseLeftButtonDown({
        param($sender, $e)
        try {
            $script:capsulePressPoint = $e.GetPosition($hud)
            $script:capsulePressed = $true
            $script:capsuleDragging = $false
        } catch { Log ("capsule down ERROR: " + $_.Exception.Message) }
    })
    $hud.Add_MouseMove({
        param($sender, $e)
        if (-not $script:capsulePressed) { return }
        try {
            $p = $e.GetPosition($hud)
            $dx = [Math]::Abs($p.X - $script:capsulePressPoint.X)
            $dy = [Math]::Abs($p.Y - $script:capsulePressPoint.Y)
            if ($dx -gt 6 -or $dy -gt 6) {
                $script:capsuleDragging = $true
                $script:capsulePressed = $false
                $script:capsulePressPoint = $null
                try { $hud.DragMove() } catch { Log ("capsule DragMove ERROR: " + $_.Exception.Message) }
                Save-HudPos
                try { $r = Get-CapsuleRectPhysical; if ($null -ne $r) { Log ("capsule dragged -> " + $r.X + "," + $r.Y) } } catch { }
            }
        } catch { Log ("capsule move ERROR: " + $_.Exception.Message) }
    })
    $hud.Add_MouseLeftButtonUp({
        try {
            $wasDrag = $script:capsuleDragging
            $script:capsuleDragging = $false
            $script:capsulePressed = $false
            $script:capsulePressPoint = $null
            if ($wasDrag) { return }
            Invoke-ShotAsk
        } catch { Log ("capsule click ERROR: " + $_.Exception.Message) }
    })

    $hud.Add_Loaded({
        param($sender, $e)
        try {
            Initialize-Hud
        } catch {
            Log ("Initialize-Hud ERROR: " + $_.Exception.Message)
            try { if ($null -ne $script:hud) { $script:hud.Opacity = 1.0 } } catch { }
        }
    })

    $hud.Add_Closing({
        param($sender, $e)
        try {
            Save-HudPos
            Unregister-Hotkeys
            try {
                if ($null -ne $script:hwndSource -and $null -ne $script:hudHook) {
                    $script:hwndSource.RemoveHook($script:hudHook)
                }
            } catch { Log ("RemoveHook ERROR: " + $_.Exception.Message) }
        } catch {
            Log ("hud Closing ERROR: " + $_.Exception.Message)
        }
    })

    $hud.Add_Closed({
        param($sender, $e)
        try {
            On-HudClosed
        } catch {
            Log ("hud Closed ERROR: " + $_.Exception.Message)
            try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { }
        }
    })

    # 右键菜单（挂在胶囊主窗口上）
    Build-ContextMenu
    Update-MenuState
}

# ----------------------------------------------------------------------------
# 8) 右键菜单（单张/多张、发送本批、取消本批、选择会话、重置位置、收起胶囊）
# ----------------------------------------------------------------------------
function Build-ContextMenu {
    $px = @'
<ContextMenu xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
             xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
             FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
             FontSize="12.5" Foreground="#1A1A1A">
  <ContextMenu.Template>
    <ControlTemplate TargetType="{x:Type ContextMenu}">
      <Grid Margin="8">
        <Border Background="#FFFFFF" CornerRadius="8" BorderBrush="#1A000000" BorderThickness="1" Padding="4"
                SnapsToDevicePixels="True">
          <Border.Effect>
            <DropShadowEffect BlurRadius="14" ShadowDepth="2" Direction="270" Opacity="0.16" Color="#000000"/>
          </Border.Effect>
          <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle"/>
        </Border>
      </Grid>
    </ControlTemplate>
  </ContextMenu.Template>
  <ContextMenu.ItemContainerStyle>
    <Style TargetType="{x:Type Control}">
      <Setter Property="FontFamily" Value="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Foreground" Value="#1A1A1A"/>
      <Setter Property="Padding" Value="10,7"/>
    </Style>
  </ContextMenu.ItemContainerStyle>
  <MenuItem x:Name="MiSingle" Header="单张模式" IsCheckable="True"/>
  <MenuItem x:Name="MiBatch" Header="多张模式（最多 8 张）" IsCheckable="True"/>
  <MenuItem x:Name="MiSend" Header="发送本批（0 张）" IsEnabled="False"/>
  <MenuItem x:Name="MiCancel" Header="取消本批" IsEnabled="False"/>
  <Separator/>
  <MenuItem x:Name="MiPicker" Header="选择会话…"/>
  <MenuItem x:Name="MiReset" Header="重置位置"/>
  <Separator/>
  <MenuItem x:Name="MiSettings" Header="设置…"/>
  <MenuItem x:Name="MiHistory" Header="历史记录…"/>
  <MenuItem x:Name="MiClearCache" Header="清除缓存…"/>
  <MenuItem x:Name="MiHide" Header="收起胶囊"/>
</ContextMenu>
'@
    $pal = Get-UiPalette
    $px = $px.Replace('#1A1A1A', [string]$pal.text).Replace('#FFFFFF', [string]$pal.bg).Replace('#1A000000', [string]$pal.border)
    $menu = [System.Windows.Markup.XamlReader]::Parse($px)
    $menu.Placement = [System.Windows.Controls.Primitives.PlacementMode]::MousePoint
    $menu.PlacementTarget = $script:hud
    $script:contextMenu = $menu
    $script:hud.ContextMenu = $menu

    # x:Name 在 ContextMenu 的 namescope 里；取不到就按 Items 下标兜底。
    $script:miSingle = $menu.FindName('MiSingle')
    $script:miBatch = $menu.FindName('MiBatch')
    $script:miSend = $menu.FindName('MiSend')
    $script:miCancel = $menu.FindName('MiCancel')
    $script:miPicker = $menu.FindName('MiPicker')
    $script:miReset = $menu.FindName('MiReset')
    $script:miSettings = $menu.FindName('MiSettings')
    $script:miHistory = $menu.FindName('MiHistory')
    $script:miClearCache = $menu.FindName('MiClearCache')
    $script:miHide = $menu.FindName('MiHide')
    if ($null -eq $script:miSingle) { $script:miSingle = $menu.Items[0] }
    if ($null -eq $script:miBatch) { $script:miBatch = $menu.Items[1] }
    if ($null -eq $script:miSend) { $script:miSend = $menu.Items[2] }
    if ($null -eq $script:miCancel) { $script:miCancel = $menu.Items[3] }
    if ($null -eq $script:miPicker) { $script:miPicker = $menu.Items[5] }
    if ($null -eq $script:miReset) { $script:miReset = $menu.Items[6] }
    if ($null -eq $script:miSettings) { $script:miSettings = $menu.Items[8] }
    if ($null -eq $script:miHistory) { $script:miHistory = $menu.Items[9] }
    if ($null -eq $script:miClearCache) { $script:miClearCache = $menu.Items[10] }
    if ($null -eq $script:miHide) { $script:miHide = $menu.Items[11] }

    $script:miSingle.Add_Click({
        try { Set-Mode 'single' } catch { Log ("menu single ERROR: " + $_.Exception.Message) }
    })
    $script:miBatch.Add_Click({
        try { Set-Mode 'batch' } catch { Log ("menu batch ERROR: " + $_.Exception.Message) }
    })
    $script:miSend.Add_Click({
        try { Send-Batch } catch { Log ("menu send ERROR: " + $_.Exception.Message) }
    })
    $script:miCancel.Add_Click({
        try { Clear-Batch } catch { Log ("menu cancel ERROR: " + $_.Exception.Message) }
    })

    # 选择会话：先 touch sessions.want；160ms 后再开选择器（避开菜单弹出帧）。
    $script:miPicker.Add_Click({
        try {
            Log 'menu: 选择会话 clicked'
            Touch-SessionsWant
            $script:pendingPickerTimer = Start-DelayedAction 160 {
                try {
                    $winState = if ($null -ne $script:pickerWin) { 'open' } else { 'null' }
                    Log "menu picker delayed -> Show-SessionPicker (win=$winState)"
                    Log 'menu picker delayed: opening now'
                    Show-SessionPicker
                } catch {
                    Log ("menu picker delayed ERROR: " + $_.Exception.Message)
                }
            }
        } catch {
            Log ("menu picker click ERROR: " + $_.Exception.Message)
        }
    })

    $script:miReset.Add_Click({
        try { Reset-CapsulePosition } catch { Log ("menu reset ERROR: " + $_.Exception.Message) }
    })
    $script:miSettings.Add_Click({
        try {
            Log 'menu: 设置 clicked'
            [void](Start-DelayedAction 160 {
                try { Show-SettingsWindow } catch { Log ("menu settings delayed ERROR: " + $_.Exception.Message) }
            })
        } catch {
            Log ("menu settings click ERROR: " + $_.Exception.Message)
        }
    })
    $script:miHistory.Add_Click({
        try {
            Log 'menu: 历史记录 clicked'
            [void](Start-DelayedAction 160 {
                try { Show-HistoryWindow } catch { Log ("menu history delayed ERROR: " + $_.Exception.Message) }
            })
        } catch {
            Log ("menu history click ERROR: " + $_.Exception.Message)
        }
    })
    $script:miClearCache.Add_Click({
        try {
            Log 'menu: 清除缓存 clicked'
            [void](Start-DelayedAction 160 {
                try { Invoke-ClearCacheInteractive } catch { Log ("menu clear cache delayed ERROR: " + $_.Exception.Message) }
            })
        } catch {
            Log ("menu clear cache click ERROR: " + $_.Exception.Message)
        }
    })
    $script:miHide.Add_Click({
        try {
            Save-HudPos
            Hide-Hud
        } catch {
            Log ("menu hide ERROR: " + $_.Exception.Message)
        }
    })

    $menu.Add_Opened({
        param($sender, $e)
        try {
            Log 'menu opened, open=True'
            Update-MenuState
        } catch {
            Log ("menu opened ERROR: " + $_.Exception.Message)
        }
    })

    Update-MenuState
}

function Update-MenuState {
    try {
        $n = $script:batch.Count
        $isSingle = ($script:mode -eq 'single')
        $isBatch = ($script:mode -eq 'batch')
        if ($null -ne $script:miSingle) { $script:miSingle.IsChecked = $isSingle }
        if ($null -ne $script:miBatch) { $script:miBatch.IsChecked = $isBatch }
        if ($null -ne $script:miSend) {
            $script:miSend.Header = "发送本批（$n 张）"
            $script:miSend.IsEnabled = ($n -gt 0)
        }
        if ($null -ne $script:miCancel) { $script:miCancel.IsEnabled = ($n -gt 0) }
        if ($null -ne $script:panelSendBtn) {
            if ($isBatch -and $n -gt 0) {
                $script:panelSendBtn.Visibility = [System.Windows.Visibility]::Visible
            } else {
                $script:panelSendBtn.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
    } catch {
        Log ("Update-MenuState ERROR: " + $_.Exception.Message)
    }
}

# ----------------------------------------------------------------------------
# 9) 会话选择器（非模态；绝不用 ShowDialog / DialogResult）
# ----------------------------------------------------------------------------
function Choose-Session {
    param([string]$Id)
    try {
        $sid = [string]$Id
        Write-TextFile $script:AskTargetFile $sid
        Log "ask.target -> $sid"
        Update-HudTooltip
        if ($null -ne $script:pickerWin) {
            $script:pickerWin.Close()
        }
    } catch {
        Log ("Choose-Session ERROR: " + $_.Exception.Message)
    }
}

function Show-SessionPicker {
    try {
        if ($null -ne $script:pickerWin) {
            try { $script:pickerWin.Activate() | Out-Null } catch { }
            return
        }

        # 打开前 touch 一下，让宿主立刻重 dump sessions.json
        Touch-SessionsWant
        $sessions = @(Read-Sessions)
        $itemCount = $sessions.Count

        $win = New-Object System.Windows.Window
        $win.Title = 'DSH-SHOT-ASK-PICKER'
        $win.Width = 430
        $win.MaxHeight = 460
        $win.SizeToContent = [System.Windows.SizeToContent]::Height
        $win.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
        $win.Topmost = $true
        $win.ShowInTaskbar = $false
        $win.WindowStyle = [System.Windows.WindowStyle]::None
        $win.AllowsTransparency = $true
        $win.Background = [System.Windows.Media.Brushes]::Transparent
        $win.ResizeMode = [System.Windows.ResizeMode]::NoResize
        $win.FontFamily = $script:UiFontFamily
        Enable-CrispText $win

        $root = [System.Windows.Markup.XamlReader]::Parse(@'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      Margin="6" Background="Transparent">
  <Border x:Name="PanelShadow" Background="#FFFFFF" CornerRadius="8" BorderBrush="#1A000000" BorderThickness="1" SnapsToDevicePixels="True">
    <Border.Effect>
      <DropShadowEffect BlurRadius="14" ShadowDepth="2" Direction="270" Opacity="0.16" Color="#000000"/>
    </Border.Effect>
  </Border>
  <Border Background="#FFFFFF" CornerRadius="8" BorderBrush="#1A000000" BorderThickness="1"
          Padding="14,12,14,12" SnapsToDevicePixels="True">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <TextBlock Grid.Row="0" Text="选择会话" FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                 FontSize="15" FontWeight="SemiBold" Foreground="#1A1A1A"/>
      <TextBlock Grid.Row="1" Text="截图会发到选中的那段会话；消息会出现在它的对话里。"
                 FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                 FontSize="11.5" Foreground="#606060" TextWrapping="Wrap" Margin="0,4,0,0"/>
      <ScrollViewer x:Name="ListScroll" Grid.Row="2" VerticalScrollBarVisibility="Auto"
                    HorizontalScrollBarVisibility="Disabled" MaxHeight="300" Margin="0,10,0,0">
        <StackPanel x:Name="ListPanel"/>
      </ScrollViewer>
      <Button x:Name="BtnCancel" Grid.Row="3" Content="取消" HorizontalAlignment="Right" Margin="0,10,0,0"/>
    </Grid>
  </Border>
</Grid>
'@)
        $win.Content = $root
        $listPanel = $root.FindName('ListPanel')
        $cancelBtn = $root.FindName('BtnCancel')
        $script:pickerRoot = $root
        $script:pickerList = $listPanel
        $script:pickerScroll = $root.FindName('ListScroll')

        if ($null -ne $cancelBtn) {
            $cancelBtn.Style = Get-FlatButtonStyle
            $cancelBtn.Padding = [System.Windows.Thickness]::new(14, 6, 14, 6)
            $cancelBtn.FontSize = 12.0
            $cancelBtn.Add_Click({
                try {
                    if ($null -ne $script:pickerWin) { $script:pickerWin.Close() }
                } catch { Log ("picker cancel ERROR: " + $_.Exception.Message) }
            })
        }

        if ($null -ne $listPanel) {
            if ($itemCount -eq 0) {
                $empty = New-TextBlock -Text '会话列表还没准备好（宿主每 20 秒刷新一次），稍等再试。' -FontSize 12.0 -Color '#606060'
                $empty.TextWrapping = [System.Windows.TextWrapping]::Wrap
                $empty.Margin = [System.Windows.Thickness]::new(4, 10, 4, 12)
                [void]$listPanel.Children.Add($empty)
            } else {
                foreach ($s in $sessions) {
                    $btn = New-Object System.Windows.Controls.Button
                    $btn.Style = Get-FlatButtonStyle
                    $btn.Padding = [System.Windows.Thickness]::new(10, 7, 10, 7)
                    $btn.Margin = [System.Windows.Thickness]::new(0, 1, 0, 1)
                    $btn.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
                    $btn.HorizontalContentAlignment = [System.Windows.HorizontalAlignment]::Stretch
                    $btn.Tag = [string]$s.id

                    $content = New-Object System.Windows.Controls.StackPanel
                    $content.Orientation = [System.Windows.Controls.Orientation]::Vertical
                    $content.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch

                    $titleText = [string]$s.title
                    if ([string]::IsNullOrWhiteSpace($titleText)) { $titleText = '(未命名)' }
                    $wsText = [string]$s.ws
                    if ([string]::IsNullOrWhiteSpace($wsText)) { $wsText = '未分组' }

                    $t1 = New-TextBlock -Text $titleText -FontSize 12.5 -Color '#1A1A1A'
                    $t1.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
                    $t1.TextWrapping = [System.Windows.TextWrapping]::NoWrap
                    $t1.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
                    $t2 = New-TextBlock -Text $wsText -FontSize 10.5 -Color '#606060'
                    $t2.Margin = [System.Windows.Thickness]::new(0, 2, 0, 0)
                    $t2.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
                    $t2.TextWrapping = [System.Windows.TextWrapping]::NoWrap
                    $t2.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
                    [void]$content.Children.Add($t1)
                    [void]$content.Children.Add($t2)
                    $btn.Content = $content

                    $btn.Add_Click({
                        param($sender, $e)
                        try {
                            $id = ''
                            if ($null -ne $sender -and $null -ne $sender.Tag) { $id = [string]$sender.Tag }
                            Choose-Session $id
                        } catch { Log ("picker row click ERROR: " + $_.Exception.Message) }
                    })
                    [void]$listPanel.Children.Add($btn)
                }
            }
        }

        $win.Add_PreviewKeyDown({
            param($sender, $e)
            try {
                if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                    $e.Handled = $true
                    if ($null -ne $script:pickerWin) { $script:pickerWin.Close() }
                }
            } catch { Log ("picker key ERROR: " + $_.Exception.Message) }
        })

        $win.Add_Closed({
            param($sender, $e)
            try { Log 'picker closed' } catch { }
            try {
                if ([object]::ReferenceEquals($script:pickerWin, $sender)) {
                    $script:pickerWin = $null
                }
            } catch { }
        })

        $script:pickerWin = $win
        $win.Show()
        try { $win.Activate() | Out-Null } catch { }
        if ($null -ne $cancelBtn) {
            try { $cancelBtn.Focus() | Out-Null } catch { }
        }
        Log "session picker shown (items=$itemCount)"
    } catch {
        Log ("Show-SessionPicker ERROR: " + $_.Exception.Message)
        try {
            if ($null -ne $script:pickerWin) {
                $tmp = $script:pickerWin
                $script:pickerWin = $null
                $tmp.Close()
            }
        } catch { }
    }
}

# ----------------------------------------------------------------------------
# 10) 回答面板（懒创建、置顶、可拖动、宽度随文本自适应）
# ----------------------------------------------------------------------------
function Ensure-AnswerWindow {
    if ($null -ne $script:answerWin) { return }

    $win = New-Object System.Windows.Window
    $win.Title = 'DSH-SHOT-ASK-PANEL'
    $win.WindowStyle = [System.Windows.WindowStyle]::None
    $win.AllowsTransparency = $true
    $win.Background = [System.Windows.Media.Brushes]::Transparent
    $win.Topmost = $true
    $win.ShowInTaskbar = $false
    $win.ResizeMode = [System.Windows.ResizeMode]::NoResize
    $win.SizeToContent = [System.Windows.SizeToContent]::Height
    $win.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $win.MinWidth = 280
    $win.MaxWidth = 620
    $win.Width = 440
    $win.FontFamily = $script:UiFontFamily
    Enable-CrispText $win

    $root = [System.Windows.Markup.XamlReader]::Parse(@'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      Margin="4" Background="Transparent">
  <Border Background="#FFFFFF" CornerRadius="8" BorderBrush="#1A000000" BorderThickness="1" SnapsToDevicePixels="True">
    <Border.Effect>
      <DropShadowEffect BlurRadius="14" ShadowDepth="2" Direction="270" Opacity="0.16" Color="#000000"/>
    </Border.Effect>
  </Border>
  <Border x:Name="PanelBg" Background="#FFFFFF" CornerRadius="8" BorderBrush="#1A000000" BorderThickness="1"
          Padding="16,12,16,14" SnapsToDevicePixels="True">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <DockPanel x:Name="Header" Grid.Row="0" LastChildFill="True" Background="Transparent">
        <Button x:Name="BtnClose" DockPanel.Dock="Right" Width="22" Height="22" Content="✕"
                Margin="2,0,0,0" FontSize="12" Padding="0"/>
        <Button x:Name="BtnCopy" DockPanel.Dock="Right" Width="44" Height="22" Content="复制"
                Margin="2,0,0,0" FontSize="11" Padding="0"/>
        <Button x:Name="BtnSend" DockPanel.Dock="Right" Width="44" Height="22" Content="发送"
                Margin="2,0,0,0" FontSize="11" Padding="0" Visibility="Collapsed"/>
        <TextBlock x:Name="TitleText" Text="截图提问" HorizontalAlignment="Left"
                   FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                   FontSize="11.5" FontWeight="SemiBold" Foreground="#606060"
                   TextTrimming="CharacterEllipsis" MaxWidth="380"
                   VerticalAlignment="Center" Margin="0,0,8,8"/>
      </DockPanel>
      <ScrollViewer x:Name="Scroll" Grid.Row="1" VerticalScrollBarVisibility="Auto"
                    HorizontalScrollBarVisibility="Disabled" MaxWidth="588" Margin="0,6,0,0">
        <TextBox x:Name="BodyText" IsReadOnly="True" TextWrapping="Wrap" AcceptsReturn="True"
                 FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                 FontSize="13" Foreground="#1A1A1A" Background="Transparent" BorderThickness="0"
                 Padding="0" VerticalScrollBarVisibility="Disabled" HorizontalScrollBarVisibility="Disabled"
                 IsTabStop="False" ContextMenu="{x:Null}"/>
      </ScrollViewer>
    </Grid>
  </Border>
</Grid>
'@)
    $win.Content = $root

    $script:answerWin = $win
    $script:answerRoot = $root
    $script:panelTitleText = $root.FindName('TitleText')
    $script:panelHeader = $root.FindName('Header')
    $script:panelTextBox = $root.FindName('BodyText')
    $script:panelScroll = $root.FindName('Scroll')
    $script:panelSendBtn = $root.FindName('BtnSend')
    $script:panelBg = $root.FindName('PanelBg')
    $script:panelShadowBg = $root.FindName('PanelShadow')
    $script:panelCopyBtn = $root.FindName('BtnCopy')
    $script:panelCloseBtn = $root.FindName('BtnClose')
    $btnClose = $root.FindName('BtnClose')
    $btnCopy = $root.FindName('BtnCopy')

    if ($null -ne $script:panelScroll) {
        $script:panelScroll.MaxHeight = [Math]::Max(180.0, ([double][System.Windows.SystemParameters]::WorkArea.Height * 0.60))
        $script:panelScroll.MaxWidth = 588
    }
    if ($null -ne $script:panelTextBox) {
        $script:panelTextBox.ContextMenu = $null
    }

    foreach ($b in @($btnClose, $btnCopy, $script:panelSendBtn)) {
        if ($null -ne $b) { $b.Style = Get-FlatButtonStyle }
    }
    if ($null -ne $script:panelSendBtn) {
        $script:panelSendBtn.Foreground = New-SolidBrush '#0F6CBD'
    }

    if ($null -ne $btnClose) {
        $btnClose.Add_Click({
            try {
                if ($null -ne $script:answerWin) {
                    $script:answerWin.Hide()
                    Log 'panel hidden (✕)'
                }
            } catch { Log ("panel close ERROR: " + $_.Exception.Message) }
        })
    }

    if ($null -ne $btnCopy) {
        $btnCopy.Add_Click({
            try {
                $txt = [string]$script:panelDisplayText
                [System.Windows.Clipboard]::SetText($txt)
                Log 'answer copied'
            } catch { Log ("clipboard ERROR: " + $_.Exception.Message) }
        })
    }

    if ($null -ne $script:panelSendBtn) {
        $script:panelSendBtn.Add_Click({
            try { Send-Batch } catch { Log ("panel send ERROR: " + $_.Exception.Message) }
        })
    }

    if ($null -ne $script:panelHeader) {
        $script:panelHeader.Add_MouseLeftButtonDown({
            param($sender, $e)
            try {
                if ($null -eq $script:answerWin) { return }
                $script:answerWin.DragMove()
                Save-PanelPos
                Sync-PanelAnchor
            } catch { Log ("panel drag ERROR: " + $_.Exception.Message) }
        })
    }

    # 右键面板：多张模式下（本批有图）→ 发走。handledEventsToo=true，避免被 TextBox 等内部控件吞掉。
    $rightHandler = [System.Windows.Input.MouseButtonEventHandler]{
        param($sender, $e)
        try {
            if ($script:mode -eq 'batch' -and $script:batch.Count -gt 0) {
                $e.Handled = $true
                Send-Batch
            }
        } catch { Log ("panel right click ERROR: " + $_.Exception.Message) }
    }
    $win.AddHandler([System.Windows.UIElement]::MouseRightButtonUpEvent, $rightHandler, $true)

    $win.Add_Closed({
        param($sender, $e)
        try {
            if ([object]::ReferenceEquals($script:answerWin, $sender)) {
                $script:answerWin = $null
                $script:panelTitleText = $null
                $script:panelHeader = $null
                $script:panelTextBox = $null
                $script:panelScroll = $null
                $script:panelSendBtn = $null
                $script:panelBg = $null
                $script:panelShadowBg = $null
                $script:panelCopyBtn = $null
                $script:panelCloseBtn = $null
                $script:answerRoot = $null
            }
            Log 'panel closed'
        } catch { }
    })

    Update-MenuState
    try { Apply-Appearance } catch { Log ("Ensure-AnswerWindow Apply-Appearance ERROR: " + $_.Exception.Message) }
}

# 用 FormattedText 量每一行（空行跳过），宽度 = ceil(最长行) + 42，夹在 280..620。
function Get-PanelWidthForText {
    param([string]$Text)
    $maxLine = 0.0
    try {
        if (-not $script:panelTypeface) {
            $script:panelTypeface = [System.Windows.Media.Typeface]::new($script:UiFontFamily)
        }
        $lines = [regex]::Split([string]$Text, '\r?\n')
        foreach ($raw in $lines) {
            $ln = ([string]$raw).TrimEnd()
            if ($ln.Length -eq 0) { continue }
            $ft = [System.Windows.Media.FormattedText]::new(
                $ln,
                [System.Globalization.CultureInfo]::CurrentUICulture,
                [System.Windows.FlowDirection]::LeftToRight,
                $script:panelTypeface,
                [double]([int]$script:ui.panelFontSize),
                $script:panelTextBrush,
                [double]1.0
            )
            $w = [double]$ft.WidthIncludingTrailingWhitespace
            if ($w -gt $maxLine) { $maxLine = $w }
        }
    } catch {
        Log ("measure text ERROR: " + $_.Exception.Message)
        $maxLine = 0.0
    }
    $maxStr = ([Math]::Round($maxLine, 1)).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    Log "panel width: maxLine=$maxStr"
    if ($maxLine -le 0) { return 440.0 }
    $want = [Math]::Ceiling($maxLine) + 42.0
    if ($want -lt 280.0) { $want = 280.0 }
    if ($want -gt 620.0) { $want = 620.0 }
    return [double]$want
}

# 面板定位：未拖过 → 贴右缘（工作区右 - 宽 - 12，顶 = 胶囊顶 - 56）；
# 拖过 → 保持 panelX/panelY，只夹到工作区。工作区用胶囊所在显示器的 rcWork（物理 / scale）。
function Sync-PanelAnchor {
    if ($null -eq $script:answerWin -or (-not $script:answerWin.IsVisible)) { return }
    try {
        $win = $script:answerWin
        $scale = Get-CapsuleScale
        if ($scale -le 0) { $scale = 1.0 }
        $crect = Get-CapsuleRectPhysical

        $w = [double]$win.ActualWidth
        if ($w -le 0) { $w = [double]$win.Width }
        $h = [double]$win.ActualHeight
        if ($h -le 0) { $h = 120.0 }
        if ([double]::IsNaN($w) -or $w -le 0) { $w = 440.0 }
        if ([double]::IsNaN($h) -or $h -le 0) { $h = 120.0 }

        $wa = $null
        $left = 0.0
        $top = 0.0
        if ($script:panelPosUser -and $null -ne $script:panelX -and $null -ne $script:panelY) {
            $probeX = [int]([double]$script:panelX * $scale)
            $probeY = [int]([double]$script:panelY * $scale)
            $wa = Get-WorkAreaDipForPoint $probeX $probeY $scale
            $left = [double]$script:panelX
            $top = [double]$script:panelY
        } else {
            $capsuleTopDip = [System.Windows.SystemParameters]::WorkArea.Bottom - 56.0
            $probeX = 0
            $probeY = 0
            if ($null -ne $crect) {
                $capsuleTopDip = [double]$crect.Y / $scale
                $probeX = [int]($crect.X + [double]$crect.W / 2.0)
                $probeY = [int]($crect.Y + [double]$crect.H / 2.0)
            }
            $wa = Get-WorkAreaDipForPoint $probeX $probeY $scale
            if ($null -ne $wa) {
                $left = [double]$wa.Right - $w - 12.0
                $top = $capsuleTopDip - 56.0
            }
        }
        if ($null -eq $wa) { return }
        if ([double]::IsNaN($left) -or [double]::IsNaN($top)) { return }

        $minLeft = [double]$wa.Left
        $maxLeft = [double]$wa.Right - $w
        if ($maxLeft -lt $minLeft) { $maxLeft = $minLeft }
        $minTop = [double]$wa.Top
        $maxTop = [double]$wa.Bottom - $h
        if ($maxTop -lt $minTop) { $maxTop = $minTop }
        if ($left -lt $minLeft) { $left = $minLeft }
        if ($left -gt $maxLeft) { $left = $maxLeft }
        if ($top -lt $minTop) { $top = $minTop }
        if ($top -gt $maxTop) { $top = $maxTop }

        $win.Left = $left
        $win.Top = $top
    } catch {
        Log ("Sync-PanelAnchor ERROR: " + $_.Exception.Message)
    }
}

function Update-AnswerPanel {
    param([string]$Text = '')
    try {
        if ($null -eq $script:answerWin) { return }
        $display = [string]$Text
        if ($display.Length -eq 0) { $display = '(空)' }
        if ($null -ne $script:panelTextBox) { $script:panelTextBox.Text = $display }
        $script:panelDisplayText = $display
        $w = Get-PanelWidthForText $display
        $script:answerWin.Width = $w
        if ($script:answerWin.IsVisible) {
            $script:answerWin.UpdateLayout()
            Sync-PanelAnchor
            $script:answerWin.UpdateLayout()
        }
    } catch {
        Log ("Update-AnswerPanel ERROR: " + $_.Exception.Message)
    }
}

function Show-AnswerPanel {
    param([string]$Text = '', [string]$Title = '截图提问')
    try {
        if ($script:closing) { return }
        Ensure-AnswerWindow
        if ($null -eq $script:answerWin) { return }
        $display = [string]$Text
        if ($display.Length -eq 0) { $display = '(空)' }
        if ($null -ne $script:panelTitleText) { $script:panelTitleText.Text = [string]$Title }

        if ($script:answerWin.IsVisible) {
            Update-AnswerPanel $display
            Update-MenuState
            return
        }

        $w = Get-PanelWidthForText $display
        $script:answerWin.Width = $w
        if ($null -ne $script:panelTextBox) { $script:panelTextBox.Text = $display }
        $script:panelDisplayText = $display

        Log 'panel: about to show'
        $script:answerWin.Opacity = 0.0
        $script:answerWin.Show()
        $script:answerWin.UpdateLayout()
        Sync-PanelAnchor
        $script:answerWin.UpdateLayout()
        $script:answerWin.Opacity = 1.0
        Update-MenuState

        $scale = Get-CapsuleScale
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $lx = ([Math]::Round([double]$script:answerWin.Left, 1)).ToString($inv)
        $ly = ([Math]::Round([double]$script:answerWin.Top, 1)).ToString($inv)
        $aw = [int][Math]::Round([double]$script:answerWin.ActualWidth)
        $ah = [int][Math]::Round([double]$script:answerWin.ActualHeight)
        $sc = ([Math]::Round($scale, 3)).ToString($inv)
        Log "panel: shown at ${lx},${ly} size=${aw}x${ah} scale=$sc"
    } catch {
        Log ("Show-AnswerPanel ERROR: " + $_.Exception.Message)
    }
}

# ----------------------------------------------------------------------------
# 11) 框选覆盖层
#   必须不透明（AllowsTransparency=false）：透明像素会让鼠标穿透，拖框会丢鼠标。
#   Window 的 Left/Top 先置 0，Loaded 时用 SetWindowPos 铺满虚拟屏（物理像素），
#   再从 ActualWidth/ActualHeight（DIP）与虚拟屏物理尺寸求 scale。
# ----------------------------------------------------------------------------
function Get-OverlaySelectionRect {
    param([double]$CurX, [double]$CurY)
    $zero = @{ X1 = 0.0; Y1 = 0.0; X2 = 0.0; Y2 = 0.0; PX = 0; PY = 0; PW = 0; PH = 0 }
    if ($null -eq $script:ovRoot -or $null -eq $script:ovStart) { return $zero }
    try {
        $rw = [double]$script:ovRoot.ActualWidth
        $rh = [double]$script:ovRoot.ActualHeight
        if ($rw -le 0) { $rw = 1.0 }
        if ($rh -le 0) { $rh = 1.0 }
        $sx = [double]$script:ovStart.X
        $sy = [double]$script:ovStart.Y
        $x1 = [Math]::Min($sx, $CurX)
        $x2 = [Math]::Max($sx, $CurX)
        $y1 = [Math]::Min($sy, $CurY)
        $y2 = [Math]::Max($sy, $CurY)
        if ($x1 -lt 0) { $x1 = 0.0 }
        if ($y1 -lt 0) { $y1 = 0.0 }
        if ($x2 -gt $rw) { $x2 = $rw }
        if ($y2 -gt $rh) { $y2 = $rh }
        if ($x2 -lt $x1) { $x2 = $x1 }
        if ($y2 -lt $y1) { $y2 = $y1 }
        $scx = [double]$script:ovScaleX
        $scy = [double]$script:ovScaleY
        if ($scx -le 0) { $scx = 1.0 }
        if ($scy -le 0) { $scy = 1.0 }
        $pw = [int][Math]::Round(($x2 - $x1) / $scx)
        $ph = [int][Math]::Round(($y2 - $y1) / $scy)
        $px = [int][Math]::Round($x1 / $scx)
        $py = [int][Math]::Round($y1 / $scy)
        return @{ X1 = $x1; Y1 = $y1; X2 = $x2; Y2 = $y2; PX = $px; PY = $py; PW = $pw; PH = $ph }
    } catch {
        Log ("Get-OverlaySelectionRect ERROR: " + $_.Exception.Message)
        return $zero
    }
}

function Update-OverlaySelection {
    param([double]$CurX, [double]$CurY)
    try {
        if ($null -eq $script:ovRoot) { return }
        $r = Get-OverlaySelectionRect $CurX $CurY
        $dw = [Math]::Max(0.0, [double]$r.X2 - [double]$r.X1)
        $dh = [Math]::Max(0.0, [double]$r.Y2 - [double]$r.Y1)
        $rw = [Math]::Max(1.0, [double]$script:ovRoot.ActualWidth)
        $rh = [Math]::Max(1.0, [double]$script:ovRoot.ActualHeight)

        if ($null -ne $script:ovSel) {
            $script:ovSel.Margin = [System.Windows.Thickness]::new([double]$r.X1, [double]$r.Y1, 0, 0)
            $script:ovSel.Width = $dw
            $script:ovSel.Height = $dh
        }

        if ($null -ne $script:ovMask) {
            $group = New-Object System.Windows.Media.GeometryGroup
            $group.FillRule = [System.Windows.Media.FillRule]::EvenOdd
            $full = [System.Windows.Media.RectangleGeometry]::new([System.Windows.Rect]::new(0.0, 0.0, $rw, $rh))
            $hole = [System.Windows.Media.RectangleGeometry]::new([System.Windows.Rect]::new([double]$r.X1, [double]$r.Y1, $dw, $dh))
            [void]$group.Children.Add($full)
            [void]$group.Children.Add($hole)
            $script:ovMask.Data = $group
        }

        if ($null -ne $script:ovSizeText) {
            $script:ovSizeText.Text = "$($r.PW)×$($r.PH)"
        }

        if ($null -ne $script:ovSizeBox) {
            # 尺寸标签放选区左上/上方；越靠上越放下面（选区顶 < 28 时改到选区下方）
            $lx = [double]$r.X1
            $ly = [double]$r.Y1 - 28.0
            if ($ly -lt 6.0) { $ly = [double]$r.Y2 + 6.0 }
            if (($lx + 76.0) -gt $rw) { $lx = [Math]::Max(0.0, $rw - 76.0) }
            if ($lx -lt 0.0) { $lx = 0.0 }
            if ($ly -lt 0.0) { $ly = 0.0 }
            $script:ovSizeBox.Margin = [System.Windows.Thickness]::new($lx, $ly, 0, 0)
        }
    } catch {
        Log ("Update-OverlaySelection ERROR: " + $_.Exception.Message)
    }
}

function Close-Overlay {
    if ($script:ovClosed) { return }
    $script:ovClosed = $true
    $script:ovSelecting = $false
    try {
        if ($null -ne $script:ovRoot) { $script:ovRoot.ReleaseMouseCapture() }
    } catch { }
    $ov = $script:ovWin
    $script:ovWin = $null
    try {
        if ($null -ne $ov) {
            $ov.Content = $null
            $ov.Close()
        }
    } catch {
        Log ("close overlay ERROR: " + $_.Exception.Message)
    }
    $script:ovRoot = $null
    $script:ovSel = $null
    $script:ovMask = $null
    $script:ovHintText = $null
    $script:ovSizeBox = $null
    $script:ovSizeText = $null
}

function Cancel-Overlay {
    try {
        if ($script:ovClosed) { return }
        $script:ovResult = $null
        Close-Overlay
    } catch {
        Log ("Cancel-Overlay ERROR: " + $_.Exception.Message)
    }
}

function Select-RegionOnScreen {
    param(
        [System.Windows.Media.Imaging.BitmapSource]$Source,
        $VsRect
    )
    $script:ovResult = $null
    $script:ovClosed = $false
    $script:ovSelecting = $false
    $script:ovStart = $null
    $script:ovScaleX = 1.0
    $script:ovScaleY = 1.0
    $script:ovVs = @{
        X = [int]$VsRect.X
        Y = [int]$VsRect.Y
        Width = [int]$VsRect.Width
        Height = [int]$VsRect.Height
    }

    try {
        $ov = New-Object System.Windows.Window
        $ov.Title = 'DSH-SHOT-ASK-OVERLAY'
        $ov.WindowStyle = [System.Windows.WindowStyle]::None
        $ov.ResizeMode = [System.Windows.ResizeMode]::NoResize
        $ov.Topmost = $true
        $ov.ShowInTaskbar = $false
        $ov.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
        $ov.Background = New-SolidBrush '#000000'
        $ov.AllowsTransparency = $false
        $ov.Cursor = [System.Windows.Input.Cursors]::Cross
        $ov.Left = 0
        $ov.Top = 0
        $ov.Opacity = 0.0

        $root = [System.Windows.Markup.XamlReader]::Parse(@'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      Background="#000000" Focusable="True">
  <Image x:Name="ShotImage" Stretch="Fill" IsHitTestVisible="False"/>
  <Path x:Name="Mask" Fill="#91080C1C" Stretch="Fill" IsHitTestVisible="False"/>
  <Rectangle x:Name="SelRect" Stroke="#FF7AC8FF" StrokeThickness="1.6" Fill="Transparent"
             Visibility="Collapsed" IsHitTestVisible="False"
             HorizontalAlignment="Left" VerticalAlignment="Top"/>
  <Border x:Name="Hint" Background="#C8141C30" CornerRadius="8" Padding="12,6,12,6"
          HorizontalAlignment="Center" VerticalAlignment="Top" Margin="0,24,0,0"
          IsHitTestVisible="False">
    <TextBlock x:Name="HintText" Text="拖动鼠标框选区域 · Esc / 右键取消"
               FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
               Foreground="#FFFFFF" FontSize="13"/>
  </Border>
  <Border x:Name="SizeBox" Background="#D2141C30" CornerRadius="6" Padding="8,3,8,3"
          HorizontalAlignment="Left" VerticalAlignment="Top" Visibility="Collapsed"
          IsHitTestVisible="False">
    <TextBlock x:Name="SizeText" Text="0×0"
               FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
               Foreground="#FFFFFF" FontSize="11.5"/>
  </Border>
</Grid>
'@)
        $ov.Content = $root
        $script:ovWin = $ov
        $script:ovRoot = $root
        $script:ovSel = $root.FindName('SelRect')
        $script:ovMask = $root.FindName('Mask')
        $script:ovHintText = $root.FindName('HintText')
        $script:ovSizeBox = $root.FindName('SizeBox')
        $script:ovSizeText = $root.FindName('SizeText')
        $img = $root.FindName('ShotImage')
        if ($null -ne $img) { $img.Source = $Source }

        # 左键按下：开始拖框
        $root.Add_MouseLeftButtonDown({
            param($sender, $e)
            try {
                if ($script:ovClosed -or $script:ovSelecting) { return }
                $p = $e.GetPosition($script:ovRoot)
                $script:ovStart = @{ X = [double]$p.X; Y = [double]$p.Y }
                $script:ovSelecting = $true
                try { $script:ovRoot.CaptureMouse() | Out-Null } catch { }
                if ($null -ne $script:ovHintText) { $script:ovHintText.Text = '松开左键确认 · Esc 取消' }
                if ($null -ne $script:ovSel) { $script:ovSel.Visibility = [System.Windows.Visibility]::Visible }
                if ($null -ne $script:ovSizeBox) { $script:ovSizeBox.Visibility = [System.Windows.Visibility]::Visible }
                Update-OverlaySelection ([double]$p.X) ([double]$p.Y)
                $e.Handled = $true
            } catch {
                Log ("overlay mouse down ERROR: " + $_.Exception.Message)
            }
        })

        $root.Add_MouseMove({
            param($sender, $e)
            try {
                if ($script:ovClosed -or (-not $script:ovSelecting)) { return }
                $p = $e.GetPosition($script:ovRoot)
                Update-OverlaySelection ([double]$p.X) ([double]$p.Y)
            } catch {
                Log ("overlay mouse move ERROR: " + $_.Exception.Message)
            }
        })

        # 左键松开：确认/过小取消
        $root.Add_MouseLeftButtonUp({
            param($sender, $e)
            try {
                if ($script:ovClosed -or (-not $script:ovSelecting)) { return }
                $p = $e.GetPosition($script:ovRoot)
                $script:ovSelecting = $false
                try { $script:ovRoot.ReleaseMouseCapture() } catch { }
                Update-OverlaySelection ([double]$p.X) ([double]$p.Y)
                $r = Get-OverlaySelectionRect ([double]$p.X) ([double]$p.Y)
                $pw = [int]$r.PW
                $ph = [int]$r.PH
                if ($pw -lt 8 -or $ph -lt 8) {
                    Log "selection too small: ${pw}x${ph} -> cancel"
                    $script:ovResult = $null
                    $e.Handled = $true
                    Close-Overlay
                    return
                }
                $vs = $script:ovVs
                $rx = [int]$r.PX
                $ry = [int]$r.PY
                if ($rx -lt 0) { $rx = 0 }
                if ($ry -lt 0) { $ry = 0 }
                if (($rx + $pw) -gt [int]$vs.Width) { $pw = [Math]::Max(0, [int]$vs.Width - $rx) }
                if (($ry + $ph) -gt [int]$vs.Height) { $ph = [Math]::Max(0, [int]$vs.Height - $ry) }
                if ($pw -lt 8 -or $ph -lt 8) {
                    Log "selection too small: ${pw}x${ph} -> cancel"
                    $script:ovResult = $null
                    $e.Handled = $true
                    Close-Overlay
                    return
                }
                $script:ovResult = @{ X = $rx; Y = $ry; W = $pw; H = $ph }
                Log "selection phys=${pw}x${ph} at ${rx},${ry}"
                $e.Handled = $true
                Close-Overlay
            } catch {
                Log ("overlay mouse up ERROR: " + $_.Exception.Message)
            }
        })

        $root.Add_MouseRightButtonUp({
            param($sender, $e)
            try {
                $e.Handled = $true
                if (-not $script:ovClosed) { Cancel-Overlay }
            } catch { Log ("overlay right click ERROR: " + $_.Exception.Message) }
        })

        $ov.Add_PreviewKeyDown({
            param($sender, $e)
            try {
                if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                    $e.Handled = $true
                    if (-not $script:ovClosed) { Cancel-Overlay }
                }
            } catch { Log ("overlay key ERROR: " + $_.Exception.Message) }
        })

        $ov.Add_Loaded({
            param($sender, $e)
            try {
                $w = $script:ovWin
                if ($null -eq $w) { return }
                $vs = $script:ovVs
                $helper = New-Object System.Windows.Interop.WindowInteropHelper($w)
                $h = $helper.Handle
                # 物理像素铺满虚拟屏；保持 Topmost/Z-Order
                [void][ShotHudNative]::SetWindowPos($h, [IntPtr]::Zero, [int]$vs.X, [int]$vs.Y, [int]$vs.Width, [int]$vs.Height, [uint32]0x0004)
                $w.UpdateLayout()
                $aw = [double]$w.ActualWidth
                $ah = [double]$w.ActualHeight
                $sw = [double]$vs.Width
                $sh = [double]$vs.Height
                if ($aw -le 0 -or $sw -le 0) { $script:ovScaleX = 1.0 } else { $script:ovScaleX = $aw / $sw }
                if ($ah -le 0 -or $sh -le 0) { $script:ovScaleY = 1.0 } else { $script:ovScaleY = $ah / $sh }
                if ($script:ovScaleX -le 0) { $script:ovScaleX = 1.0 }
                if ($script:ovScaleY -le 0) { $script:ovScaleY = 1.0 }
                # 初始遮罩：整屏压暗（选区为 0；第一次拖动后 Update-OverlaySelection 会挖洞）
                Update-OverlaySelection 0.0 0.0
                $w.Opacity = 1.0
                try { $w.Activate() | Out-Null } catch { }
                try { $script:ovRoot.Focus() | Out-Null } catch { }
                $elapsed = 0
                if ($script:askStartedAt -ne [DateTime]::MinValue) {
                    $elapsed = [int][Math]::Round(((Get-Date) - $script:askStartedAt).TotalMilliseconds)
                }
                $dipW = [int][Math]::Round($aw)
                $dipH = [int][Math]::Round($ah)
                Log "overlay shown after ${elapsed}ms phys=$([int]$vs.Width)x$([int]$vs.Height) dip=${dipW}x${dipH}"
            } catch {
                Log ("overlay loaded ERROR: " + $_.Exception.Message)
            }
        })

        $ov.Add_Closed({
            param($sender, $e)
            try {
                if ([object]::ReferenceEquals($script:ovWin, $sender)) {
                    $script:ovWin = $null
                }
            } catch { }
        })

        $script:ovWin = $ov
        [void]$ov.ShowDialog()
    } catch {
        Log ("Select-RegionOnScreen ERROR: " + $_.Exception.Message)
        try { Close-Overlay } catch { }
    }

    $result = $script:ovResult
    # 兜底清理（正常路径已经 Close-Overlay）
    try {
        $leftover = $script:ovWin
        $script:ovWin = $null
        if ($null -ne $leftover) {
            $leftover.Content = $null
            $leftover.Close()
        }
    } catch { }
    $script:ovRoot = $null
    $script:ovSel = $null
    $script:ovMask = $null
    $script:ovHintText = $null
    $script:ovSizeBox = $null
    $script:ovSizeText = $null
    return $result
}

# ----------------------------------------------------------------------------
# 12) 延迟动作（DispatcherTimer 一次性；动作/计时器都存 $script:，避免回调闭包问题）
# ----------------------------------------------------------------------------
function Start-DelayedAction {
    param([int]$DelayMs, [scriptblock]$Action)
    $t = New-Object System.Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds([Math]::Max(1, $DelayMs))
    $script:delayedActions[$t] = $Action
    $t.Add_Tick({
        param($sender, $e)
        try { $sender.Stop() } catch { }
        $act = $null
        try {
            if ($script:delayedActions.ContainsKey($sender)) {
                $act = $script:delayedActions[$sender]
                $script:delayedActions.Remove($sender)
            }
        } catch { }
        if ($null -ne $act) {
            try {
                & $act
            } catch {
                try { Log ("delayed action ERROR: " + $_.Exception.Message) } catch { }
                try { [Console]::Out.WriteLine("selftest ERROR: " + $_.Exception.Message) } catch { }
            }
        }
    })
    $t.Start()
    return $t
}

function Stop-DelayedAction {
    param($Timer)
    if ($null -eq $Timer) { return }
    try { $Timer.Stop() } catch { }
    try {
        if ($script:delayedActions.ContainsKey($Timer)) {
            $script:delayedActions.Remove($Timer)
        }
    } catch { }
}

# ----------------------------------------------------------------------------
# 13) 截图 → 保存 → 写请求 → 等答案
# ----------------------------------------------------------------------------
function Get-FrozenFrame {
    $hudVisible = $false
    $panelVisible = $false
    $script:frozenHudVisible = $false
    $script:frozenPanelVisible = $false
    try {
        if ($null -ne $script:hud) {
            $hudVisible = ($script:hud.Visibility -eq [System.Windows.Visibility]::Visible)
        }
        $script:frozenHudVisible = $hudVisible
        if ($null -ne $script:answerWin) {
            $panelVisible = ($script:answerWin.Visibility -eq [System.Windows.Visibility]::Visible)
        }
        $script:frozenPanelVisible = $panelVisible

        # 先让胶囊/面板从屏幕上消失，再 DoEvents + 55ms，确保截到的画面里没有自己
        if ($hudVisible) { $script:hud.Hide() }
        if ($panelVisible -and $null -ne $script:answerWin) { $script:answerWin.Hide() }
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 55

        $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bmp = New-Object System.Drawing.Bitmap($vs.Width, $vs.Height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try {
                $g.CopyFromScreen($vs.X, $vs.Y, 0, 0, (New-Object System.Drawing.Size($vs.Width, $vs.Height)), [System.Drawing.CopyPixelOperation]::SourceCopy)
            } finally {
                $g.Dispose()
            }
            $hb = $bmp.GetHbitmap()
            $src = $null
            try {
                $src = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHBitmap(
                    $hb,
                    [IntPtr]::Zero,
                    [System.Windows.Int32Rect]::Empty,
                    [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions()
                )
                $src.Freeze()
            } finally {
                try { [void][ShotHudNative]::DeleteObject($hb) } catch { }
            }
        } finally {
            try { $bmp.Dispose() } catch { }
        }
        return @{ Source = $src; Rect = $vs }
    } catch {
        # 抓屏失败时立即恢复被隐藏的窗口
        try { if ($hudVisible -and $null -ne $script:hud) { $script:hud.Show() } } catch { }
        try { if ($panelVisible -and $null -ne $script:answerWin) { $script:answerWin.Show() } } catch { }
        $script:frozenHudVisible = $null
        $script:frozenPanelVisible = $null
        throw
    }
}

# 恢复胶囊后，把答案面板重新提到置顶窗口最上面（SWP_NOACTIVATE，不抢焦点、不移动）。
# 面板与胶囊定位重叠时，保证正文/提示不被胶囊压住；关闭面板后胶囊仍可正常点击。
function Raise-PanelAboveHud {
    try {
        if ($null -eq $script:answerWin -or (-not $script:answerWin.IsVisible)) { return }
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:answerWin)
        $h = $helper.Handle
        if ($h -ne [IntPtr]::Zero) {
            [void][ShotHudNative]::SetWindowPos($h, [IntPtr](-1), 0, 0, 0, 0, [uint32](0x0001 -bor 0x0002 -bor 0x0010))
        }
    } catch {
        Log ("Raise-PanelAboveHud ERROR: " + $_.Exception.Message)
    }
}

function Restore-Hud {
    try {
        $showHud = $script:frozenHudVisible
        $showPanel = $script:frozenPanelVisible
        $script:frozenHudVisible = $null
        $script:frozenPanelVisible = $null
        if ($script:closing) { return }
        if ($showHud -eq $true -and $null -ne $script:hud) {
            if (-not $script:hud.IsVisible) { $script:hud.Show() }
        }
        if ($showPanel -eq $true -and $null -ne $script:answerWin) {
            if (-not $script:answerWin.IsVisible) { $script:answerWin.Show() }
        }
        Raise-PanelAboveHud
    } catch {
        Log ("Restore-Hud ERROR: " + $_.Exception.Message)
    }
}

function Save-CroppedPng {
    param(
        [System.Windows.Media.Imaging.BitmapSource]$Source,
        [hashtable]$Rect,
        [string]$Path
    )
    $ir = [System.Windows.Int32Rect]::new([int]$Rect.X, [int]$Rect.Y, [int]$Rect.W, [int]$Rect.H)
    $crop = [System.Windows.Media.Imaging.CroppedBitmap]::new($Source, $ir)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $frame = [System.Windows.Media.Imaging.BitmapFrame]::Create($crop)
    [void]$enc.Frames.Add($frame)
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not [System.IO.Directory]::Exists($dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $enc.Save($fs) } finally { $fs.Close() }
    $bytes = ([System.IO.FileInfo]::new($Path)).Length
    return [int64]$bytes
}

function Get-BatchHint {
    $n = $script:batch.Count
    $title = Get-CurSessionTitle
    $lines = @(
        "本批已收 $n 张（最多 8）"
        "发往：$title"
        ''
        ('· 继续按 ' + [string]$script:hotkeyAskLabel + ' 再截一张')
        ('· 右键这个面板 / 点右上「发送」/ ' + [string]$script:hotkeySendLabel + ' = 发走')
        '· 框选时按 Esc、或菜单「取消本批」= 这张/这批不要了'
    )
    return ($lines -join "`r`n")
}

function Invoke-ShotAsk {
    if ($script:pickBusy) {
        Log 'shot-ask ignored (busy)'
        return
    }
    if ($script:closing) { return }
    $script:pickBusy = $true
    $script:askStartedAt = Get-Date
    try {
        Update-AnswerFile
        $frozen = $null
        try {
            $frozen = Get-FrozenFrame
            $rect = $null
            if ($null -ne $script:autoRect) {
                $rect = $script:autoRect
            } else {
                $rect = Select-RegionOnScreen -Source $frozen.Source -VsRect $frozen.Rect
            }

            if ($script:closing) {
                Log 'shot-ask aborted (closing)'
                return
            }

            if ($null -eq $rect) {
                Log 'shot-ask cancelled by user'
                if ($script:mode -eq 'batch') {
                    if ($script:batch.Count -gt 0) {
                        Show-AnswerPanel -Text (Get-BatchHint) -Title ("截图提问 · 已收 $($script:batch.Count) 张")
                    }
                } else {
                    Show-AnswerPanel -Text '已取消截图。' -Title '截图提问'
                }
                return
            }

            $w = [int]$rect.W
            $h = [int]$rect.H

            if ($script:mode -eq 'batch') {
                $stamp = (Get-Date).ToString('HHmmssfff', [System.Globalization.CultureInfo]::InvariantCulture)
                $n = $script:batch.Count
                $path = Join-Path $script:DataDir ("_ask-batch-$stamp-" + ($n + 1) + '.png')
                $bytes = Save-CroppedPng -Source $frozen.Source -Rect $rect -Path $path
                Log "shot-ask saved $path $bytes B"
                [void]$script:batch.Add($path)
                $n = $script:batch.Count
                Log ("batch: 已收 $n 张（" + [System.IO.Path]::GetFileName($path) + "）")
                Update-MenuState
                if ($n -ge $script:BATCH_MAX) {
                    Log 'batch: 到上限 8，自动发送'
                    Send-Batch
                } else {
                    Show-AnswerPanel -Text (Get-BatchHint) -Title ("截图提问 · 已收 $n 张")
                }
            } else {
                $path = Join-Path $script:DataDir '_ask.png'
                $bytes = Save-CroppedPng -Source $frozen.Source -Rect $rect -Path $path
                Log "shot-ask saved $path $bytes B"

                Write-TextFile $script:AskTextFile ''
                if (-not [string]::IsNullOrWhiteSpace([string]$script:AnswerFile) -and [System.IO.File]::Exists([string]$script:AnswerFile)) {
                    try {
                        [System.IO.File]::Delete([string]$script:AnswerFile)
                    } catch {
                        Log ("delete old answer ERROR: " + $_.Exception.Message)
                    }
                }
                $now = Get-Date
                $script:lastAskAt = $now
                $script:askingSince = $now
                Write-TextFile $script:AskRequestFile 'region'
                Log "ask.request written -> $($script:AskRequestFile) (mode=region)"
                $title = "截图提问 · ${w}×${h} · $(Get-CurSessionTitle)"
                $script:lastAskShots = @($path)
                $script:lastAskTitle = $title
                Show-AnswerPanel -Text '正在思考…' -Title $title
            }
        } finally {
            Restore-Hud
        }
    } catch {
        Log ("shot-ask ERROR: " + $_.Exception.Message)
        try {
            Show-AnswerPanel -Text ("截图失败：" + $_.Exception.Message) -Title '截图提问'
        } catch {
            Log ("shot-ask error panel ERROR: " + $_.Exception.Message)
        }
        try { Restore-Hud } catch { }
    } finally {
        $script:pickBusy = $false
    }
}

function Send-Batch {
    try {
        $n = $script:batch.Count
        if ($n -le 0) {
            Log 'send-batch: 本批没有图，忽略'
            return
        }
        $shots = @()
        foreach ($p in $script:batch) { $shots += [string]$p }

        Write-TextFile $script:AskTextFile ''
        $payload = ([ordered]@{ mode = 'batch'; shots = $shots } | ConvertTo-Json -Compress)
        Write-TextFile $script:AskRequestFile ([string]$payload)
        Log "batch sent: $n 张 -> $($script:AskRequestFile)"

        $script:batch.Clear()
        $now = Get-Date
        $script:lastAskAt = $now
        $script:askingSince = $now
        Update-MenuState
        $title = "截图提问 · $n 张 · $(Get-CurSessionTitle)"
        $script:lastAskShots = @($shots)
        $script:lastAskTitle = $title
        Show-AnswerPanel -Text "已发出 $n 张，正在等回答…" -Title $title
    } catch {
        Log ("send-batch ERROR: " + $_.Exception.Message)
    }
}

function Clear-Batch {
    try {
        $n = $script:batch.Count
        foreach ($p in @($script:batch)) {
            try {
                if ([System.IO.File]::Exists([string]$p)) { [System.IO.File]::Delete([string]$p) }
            } catch {
                Log ("batch delete ERROR: " + $_.Exception.Message)
            }
        }
        $script:batch.Clear()
        Log "batch cleared: $n 张（文件已删）"
        Update-MenuState
        if ($null -ne $script:answerWin) {
            if ($null -ne $script:panelTitleText) { $script:panelTitleText.Text = '截图提问' }
            Update-AnswerPanel '已取消本批。'
        }
    } catch {
        Log ("clear-batch ERROR: " + $_.Exception.Message)
    }
}

function Set-Mode {
    param([string]$Mode)
    if ($Mode -ne 'single' -and $Mode -ne 'batch') { return }
    $script:mode = $Mode
    Log "mode -> $Mode"
    Save-HudMode
    Update-MenuState
    if ($Mode -eq 'batch' -and $script:batch.Count -eq 0) {
        Show-AnswerPanel -Text (Get-BatchHint) -Title '截图提问 · 多张模式'
    } elseif ($Mode -eq 'single' -and $script:batch.Count -gt 0) {
        Clear-Batch
    }
}

# ----------------------------------------------------------------------------
# 13b) P1：历史记录
# ----------------------------------------------------------------------------
function Read-HistoryItems {
    $out = New-Object System.Collections.ArrayList
    try {
        if (-not [System.IO.File]::Exists($script:HistoryFile)) { return @() }
        $raw = [System.IO.File]::ReadAllText($script:HistoryFile, [System.Text.Encoding]::UTF8)
        $raw = ([string]$raw).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $j = $raw | ConvertFrom-Json
        if ($null -eq $j) { return @() }
        foreach ($it in @($j.items)) {
            if ($null -eq $it) { continue }
            $t = ''
            try { $t = [string]$it.text } catch { $t = '' }
            if ([string]::IsNullOrWhiteSpace($t)) { continue }
            $imgs = @()
            try {
                foreach ($im in @($it.images)) {
                    if ($null -ne $im -and -not [string]::IsNullOrWhiteSpace([string]$im)) { $imgs += [string]$im }
                }
            } catch { $imgs = @() }
            [void]$out.Add([pscustomobject]@{
                at = [string]$it.at
                title = [string]$it.title
                text = $t
                images = $imgs
            })
        }
    } catch {
        Log ("history read ERROR: " + $_.Exception.Message)
        return @()
    }
    return @($out.ToArray())
}

function Write-HistoryItems {
    param($Items)
    try {
        $payload = [ordered]@{ v = 1; items = @($Items) }
        $json = $payload | ConvertTo-Json -Depth 8
        Write-TextFile $script:HistoryFile ([string]$json)
    } catch {
        Log ("history write ERROR: " + $_.Exception.Message)
    }
}

function Add-HistoryEntry {
    param([string]$Text, [string]$Title = '')
    try {
        $txt = ([string]$Text).Trim()
        if ($txt.Length -eq 0) { return }
        if ($null -eq $script:ui) { Read-UiConfig | Out-Null }
        $items = @(Read-HistoryItems)
        $imgs = New-Object System.Collections.ArrayList
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmssfff')
        $idx = 0
        foreach ($src in @($script:lastAskShots)) {
            try {
                if ([string]::IsNullOrWhiteSpace([string]$src)) { continue }
                if (-not [System.IO.File]::Exists([string]$src)) { continue }
                if (-not [System.IO.Directory]::Exists($script:HistoryDir)) {
                    [void][System.IO.Directory]::CreateDirectory($script:HistoryDir)
                }
                $ext = [System.IO.Path]::GetExtension([string]$src)
                if ([string]::IsNullOrWhiteSpace($ext)) { $ext = '.png' }
                $dst = Join-Path $script:HistoryDir ($stamp + '-' + ($idx + 1) + $ext)
                [System.IO.File]::Copy([string]$src, $dst, $true)
                [void]$imgs.Add($dst)
                $idx++
            } catch {
                Log ("history image copy ERROR: " + $_.Exception.Message)
            }
        }
        $entry = [pscustomobject]@{
            at = (Get-Date).ToString('o')
            title = [string]$Title
            text = $txt
            images = @($imgs.ToArray())
        }
        $newItems = @($entry) + @($items)
        $max = [int]$script:ui.historyMax
        if ($max -lt 1) { $max = 30 }
        while ($newItems.Count -gt $max) {
            $drop = $newItems[$newItems.Count - 1]
            $newItems = @($newItems[0..($newItems.Count - 2)])
            try {
                foreach ($im in @($drop.images)) {
                    if ($im -and [System.IO.File]::Exists([string]$im)) { [System.IO.File]::Delete([string]$im) }
                }
            } catch { }
        }
        Write-HistoryItems -Items $newItems
        $script:lastAskShots = @()
        Log ("history: +1 (" + $txt.Length + " 字) -> " + $script:HistoryFile)
    } catch {
        Log ("history add ERROR: " + $_.Exception.Message)
    }
}

function Get-UiComboTag {
    param($Combo)
    try {
        if ($null -ne $Combo -and $null -ne $Combo.SelectedItem) { return [string]$Combo.SelectedItem.Tag }
    } catch { }
    return ''
}

function Set-UiComboTag {
    param($Combo, [string]$Tag)
    try {
        if ($null -eq $Combo) { return $false }
        foreach ($it in @($Combo.Items)) {
            if ($null -ne $it -and [string]$it.Tag -eq $Tag) { $Combo.SelectedItem = $it; return $true }
        }
    } catch { }
    return $false
}

function Set-SettingsStatus {
    param([string]$Message, [string]$Color = '#606060')
    try {
        if ($null -ne $script:settingsStatus) {
            $script:settingsStatus.Text = [string]$Message
            $script:settingsStatus.Foreground = New-SolidBrush ([string]$Color)
        }
    } catch { }
}

# ----------------------------------------------------------------------------
# 13c) 清除缓存：历史 + 截图（含多张列表）+ 临时状态
# ----------------------------------------------------------------------------
function Format-SizeText {
    param([int64]$Bytes)
    try {
        if ($Bytes -ge 1048576) {
            return ([math]::Round([double]$Bytes / 1048576.0, 2)).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ' MB'
        }
        if ($Bytes -ge 1024) {
            return ([math]::Round([double]$Bytes / 1024.0, 1)).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ' KB'
        }
        return ([string]$Bytes) + ' B'
    } catch { return ([string]$Bytes) + ' B' }
}

function Get-CacheSummary {
    $s = @{ History = 0; HistoryFiles = 0; Shots = 0; Batch = 0; Temp = 0; Bytes = [int64]0 }
    try { $s.History = @(Read-HistoryItems).Count } catch { }
    try {
        if ([System.IO.Directory]::Exists($script:HistoryDir)) {
            foreach ($f in [System.IO.Directory]::GetFiles($script:HistoryDir)) {
                try { $fi = [System.IO.FileInfo]::new($f); $s.HistoryFiles++; $s.Bytes += $fi.Length } catch { }
            }
        }
    } catch { }
    try {
        foreach ($pat in @('_ask*.png')) {
            foreach ($f in [System.IO.Directory]::GetFiles($script:DataDir, $pat)) {
                try { $fi = [System.IO.FileInfo]::new($f); $s.Shots++; $s.Bytes += $fi.Length } catch { }
            }
        }
    } catch { }
    try { $s.Batch = @($script:batch).Count } catch { }
    try {
        foreach ($name in @('ask.request', 'ask.text', 'answer-path', 'shot-state.json')) {
            $p = Join-Path $script:DataDir $name
            if ([System.IO.File]::Exists($p)) {
                try { $fi = [System.IO.FileInfo]::new($p); $s.Temp++; $s.Bytes += $fi.Length } catch { }
            }
        }
    } catch { }
    return $s
}

# 真正执行清理（不弹框）。返回 @{ ok; message; history; files; bytes }
function Invoke-ClearCache {
    $res = @{ ok = $false; message = ''; history = 0; files = 0; bytes = [int64]0 }
    try {
        if ($script:closing) { $res.message = '正在关闭，稍后再试。'; return $res }
        if ($script:pickBusy) { $res.message = '正在框选/截图，先完成或取消，再清缓存。'; return $res }
        if ($script:askingSince -ne [DateTime]::MinValue) { $res.message = '正在等回答，等答案回来（或超时）后再清缓存。'; return $res }

        $before = Get-CacheSummary
        $files = 0
        $bytes = [int64]0

        # 1) 历史记录（json + history\ 截图副本）
        try {
            if ([System.IO.Directory]::Exists($script:HistoryDir)) {
                foreach ($f in [System.IO.Directory]::GetFiles($script:HistoryDir)) {
                    try {
                        $fi = [System.IO.FileInfo]::new($f)
                        $bytes += $fi.Length
                        [System.IO.File]::Delete($f)
                        $files++
                    } catch { Log ("cache clear history file ERROR: " + $_.Exception.Message) }
                }
            }
        } catch { Log ("cache clear history dir ERROR: " + $_.Exception.Message) }
        try {
            if ([System.IO.File]::Exists($script:HistoryFile)) {
                $fi = [System.IO.FileInfo]::new($script:HistoryFile)
                $bytes += $fi.Length
                [System.IO.File]::Delete($script:HistoryFile)
                $files++
            }
        } catch { Log ("cache clear history.json ERROR: " + $_.Exception.Message) }
        $script:historyItems = @()

        # 2) 多张列表（内存）+ 所有 _ask*.png
        foreach ($p in @($script:batch)) {
            try {
                if ($p -and [System.IO.File]::Exists([string]$p)) {
                    $fi = [System.IO.FileInfo]::new([string]$p)
                    $bytes += $fi.Length
                    [System.IO.File]::Delete([string]$p)
                    $files++
                }
            } catch { Log ("cache clear batch file ERROR: " + $_.Exception.Message) }
        }
        try { $script:batch.Clear() } catch { }
        foreach ($pat in @('_ask*.png')) {
            try {
                foreach ($f in [System.IO.Directory]::GetFiles($script:DataDir, $pat)) {
                    try {
                        $fi = [System.IO.FileInfo]::new($f)
                        $bytes += $fi.Length
                        [System.IO.File]::Delete($f)
                        $files++
                    } catch { Log ("cache clear shot file ERROR: " + $_.Exception.Message) }
                }
            } catch { Log ("cache clear shot glob ERROR: " + $_.Exception.Message) }
        }

        # 3) 临时状态文件（下一轮会重建）
        foreach ($name in @('ask.request', 'ask.text', 'answer-path', 'shot-state.json')) {
            $p = Join-Path $script:DataDir $name
            try {
                if ([System.IO.File]::Exists($p)) {
                    $fi = [System.IO.FileInfo]::new($p)
                    $bytes += $fi.Length
                    [System.IO.File]::Delete($p)
                    $files++
                }
            } catch { Log ("cache clear temp ERROR: " + $_.Exception.Message) }
        }

        # 4) 内存里的本轮引用
        $script:lastAskShots = @()
        $script:lastAskTitle = ''
        $script:AnswerFile = $null

        # 5) 联动 UI：菜单发送状态、已开的历史窗口
        try { Update-MenuState } catch { }
        try { if ($null -ne $script:historyWin) { $script:historyWin.Close() } } catch { }

        $msg = '已清除缓存：历史 ' + $before.History + ' 条、截图 ' + $before.Shots + ' 个、当前多张列表 ' + $before.Batch + ' 张、临时文件 ' + $before.Temp + ' 个；共删除 ' + $files + ' 个文件（' + (Format-SizeText $bytes) + '）。'
        Log ('cache cleared: ' + $msg)
        $res.ok = $true
        $res.message = $msg
        $res.history = $before.History
        $res.files = $files
        $res.bytes = $bytes
        return $res
    } catch {
        $res.ok = $false
        $res.message = ('清缓存失败：' + $_.Exception.Message)
        Log ('cache clear ERROR: ' + $_.Exception.Message)
        return $res
    }
}

# 弹确认框 → 清 → 反馈（设置窗口里用状态文本，其它入口用 MessageBox）
function Invoke-ClearCacheInteractive {
    try {
        $guard = ''
        if ($script:pickBusy) { $guard = '正在框选/截图，先完成或取消，再清缓存。' }
        elseif ($script:askingSince -ne [DateTime]::MinValue) { $guard = '正在等回答，等答案回来（或超时）后再清缓存。' }
        if ($guard -ne '') {
            if ($null -ne $script:settingsStatus) { Set-SettingsStatus $guard '#C42B1C' }
            else { [void][System.Windows.MessageBox]::Show($guard, '截图提问 · 清除缓存', [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Warning) }
            return
        }

        $s = Get-CacheSummary
        $lines = @(
            '清除缓存？'
            ''
            '会清掉：'
            ('· 历史记录：' + $s.History + ' 条 + 截图副本 ' + $s.HistoryFiles + ' 个')
            ('· 截图缓存：' + $s.Shots + ' 个文件（_ask.png、_ask-batch-*.png）')
            ('· 当前多张列表：' + $s.Batch + ' 张')
            ('· 临时状态文件：' + $s.Temp + ' 个（ask.request / ask.text / answer-path / shot-state.json）')
            ('预计释放：' + (Format-SizeText $s.Bytes))
            ''
            '不会动：设置（config.json）、已选会话（ask.target）、日志、窗口位置。'
        )
        $r = [System.Windows.MessageBox]::Show(($lines -join "`r`n"), '截图提问 · 清除缓存', [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Question)
        if ($r -ne [System.Windows.MessageBoxResult]::Yes) { return }

        $res = Invoke-ClearCache
        $color = if ($res.ok) { '#0E7A0D' } else { '#C42B1C' }
        if ($null -ne $script:settingsStatus) {
            Set-SettingsStatus ([string]$res.message) $color
        } else {
            $icon = if ($res.ok) { [System.Windows.MessageBoxImage]::Information } else { [System.Windows.MessageBoxImage]::Warning }
            [void][System.Windows.MessageBox]::Show([string]$res.message, '截图提问 · 清除缓存', [System.Windows.MessageBoxButton]::OK, $icon)
        }
    } catch {
        Log ("Invoke-ClearCacheInteractive ERROR: " + $_.Exception.Message)
    }
}

function Show-HistoryWindow {
    if ($null -ne $script:historyWin) {
        try { $script:historyWin.Activate() | Out-Null } catch { }
        return
    }
    if ($null -eq $script:ui) { Read-UiConfig | Out-Null }
    $items = @(Read-HistoryItems)
    $script:historyItems = $items

    $win = New-Object System.Windows.Window
    $win.Title = '截图提问 · 历史记录'
    $win.Width = 780
    $win.Height = 520
    $win.MinWidth = 640
    $win.MinHeight = 400
    $win.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
    $win.Topmost = $true
    $win.ShowInTaskbar = $false
    $win.FontFamily = $script:UiFontFamily
    $win.Background = New-SolidBrush '#F7F7F7'
    Enable-CrispText $win

    try {
        $root = [System.Windows.Markup.XamlReader]::Parse(@'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Margin="16">
  <Grid.RowDefinitions>
    <RowDefinition Height="Auto"/>
    <RowDefinition Height="*"/>
    <RowDefinition Height="Auto"/>
  </Grid.RowDefinitions>
  <StackPanel Grid.Row="0" Orientation="Horizontal">
    <TextBlock Text="历史记录" FontSize="18" FontWeight="SemiBold" Foreground="#1A1A1A" VerticalAlignment="Center"/>
    <TextBlock x:Name="HistCount" Margin="10,0,0,0" FontSize="12" Foreground="#606060" VerticalAlignment="Bottom"/>
  </StackPanel>
  <Grid Grid.Row="1" Margin="0,10,0,0">
    <Grid.ColumnDefinitions>
      <ColumnDefinition Width="270"/>
      <ColumnDefinition Width="*"/>
    </Grid.ColumnDefinitions>
    <ListBox x:Name="HistList" Grid.Column="0" FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
             FontSize="12.5" BorderBrush="#D0D0D0" Background="#FFFFFF"/>
    <TextBox x:Name="HistText" Grid.Column="1" Margin="10,0,0,0" IsReadOnly="True" TextWrapping="Wrap"
             AcceptsReturn="True" VerticalScrollBarVisibility="Auto" FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
             FontSize="13" BorderBrush="#D0D0D0" Background="#FFFFFF" Padding="8" IsTabStop="False"/>
  </Grid>
  <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
    <Button x:Name="BtnHistCopy" Content="复制答案" Width="88" Height="30" Margin="0,0,8,0"/>
    <Button x:Name="BtnHistShot" Content="打开截图" Width="88" Height="30" Margin="0,0,8,0"/>
    <Button x:Name="BtnHistClear" Content="清空历史" Width="88" Height="30" Margin="0,0,8,0"/>
    <Button x:Name="BtnHistClose" Content="关闭" Width="72" Height="30"/>
  </StackPanel>
</Grid>
'@)
        $win.Content = $root
        $script:historyWin = $win
        $script:historyList = $root.FindName('HistList')
        $script:historyText = $root.FindName('HistText')
        $script:historyShotBtn = $root.FindName('BtnHistShot')
        $script:historyCount = $root.FindName('HistCount')
        $btnCopy = $root.FindName('BtnHistCopy')
        $btnClear = $root.FindName('BtnHistClear')
        $btnClose = $root.FindName('BtnHistClose')
        $btnShot = $script:historyShotBtn

        $script:historyList.Items.Clear()
        foreach ($it in $items) {
            $snip = ([string]$it.text -replace '\s+', ' ').Trim()
            if ($snip.Length -gt 38) { $snip = $snip.Substring(0, 38) + '…' }
            $ts = ''
            try { $ts = ([datetime]::Parse([string]$it.at)).ToString('MM-dd HH:mm') } catch { $ts = [string]$it.at }
            [void]$script:historyList.Items.Add(($ts + '  ' + $snip))
        }
        $script:historyCount.Text = ('共 ' + $items.Count + ' 条（最多保留 ' + [string]$script:ui.historyMax + ' 条）')
        if ($items.Count -eq 0) {
            $script:historyText.Text = '还没有历史记录。成功收到答案后，会在这里留下答案原文和截图副本。'
            $script:historyShotBtn.IsEnabled = $false
        }

        $script:historyList.Add_SelectionChanged({
            try {
                $list = $script:historyList
                if ($null -eq $list) { return }
                $i = [int]$list.SelectedIndex
                $arr = @($script:historyItems)
                if ($i -lt 0 -or $i -ge $arr.Count) {
                    if ($null -ne $script:historyText) { $script:historyText.Text = '' }
                    if ($null -ne $script:historyShotBtn) { $script:historyShotBtn.IsEnabled = $false }
                    return
                }
                $it = $arr[$i]
                if ($null -ne $script:historyText) { $script:historyText.Text = [string]$it.text }
                $has = $false
                foreach ($im in @($it.images)) { if ($im -and [System.IO.File]::Exists([string]$im)) { $has = $true; break } }
                if ($null -ne $script:historyShotBtn) { $script:historyShotBtn.IsEnabled = $has }
            } catch {
                Log ("history select ERROR: " + $_.Exception.Message)
            }
        })

        $btnCopy.Add_Click({
            try {
                if ($null -ne $script:historyText -and -not [string]::IsNullOrEmpty([string]$script:historyText.Text)) {
                    [System.Windows.Clipboard]::SetText([string]$script:historyText.Text)
                    Log 'history: answer copied'
                }
            } catch { Log ("history copy ERROR: " + $_.Exception.Message) }
        })
        $btnShot.Add_Click({
            try {
                $i = [int]$script:historyList.SelectedIndex
                $arr = @($script:historyItems)
                if ($i -ge 0 -and $i -lt $arr.Count) {
                    foreach ($im in @($arr[$i].images)) {
                        if ($im -and [System.IO.File]::Exists([string]$im)) {
                            [System.Diagnostics.Process]::Start([string]$im) | Out-Null
                            break
                        }
                    }
                }
            } catch { Log ("history shot ERROR: " + $_.Exception.Message) }
        })
        $btnClear.Add_Click({
            try {
                $r = [System.Windows.MessageBox]::Show($script:historyWin, '清空全部历史记录和截图副本？', '截图提问', [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Question)
                if ($r -ne [System.Windows.MessageBoxResult]::Yes) { return }
                foreach ($it in @($script:historyItems)) {
                    foreach ($im in @($it.images)) {
                        try { if ($im -and [System.IO.File]::Exists([string]$im)) { [System.IO.File]::Delete([string]$im) } } catch { }
                    }
                }
                $script:historyItems = @()
                Write-HistoryItems -Items @()
                $script:historyList.Items.Clear()
                $script:historyText.Text = '历史记录已清空。'
                $script:historyCount.Text = '共 0 条'
                $script:historyShotBtn.IsEnabled = $false
                Log 'history: cleared'
            } catch { Log ("history clear ERROR: " + $_.Exception.Message) }
        })
        $script:historyList.Add_MouseDoubleClick({
            try { if ($null -ne $script:historyText) { [System.Windows.Clipboard]::SetText([string]$script:historyText.Text) } } catch { }
        })
        $btnClose.Add_Click({
            try { if ($null -ne $script:historyWin) { $script:historyWin.Close() } } catch { }
        })
        $win.Add_Closed({
            try {
                $script:historyWin = $null
                $script:historyList = $null
                $script:historyText = $null
                $script:historyShotBtn = $null
                $script:historyCount = $null
                Log 'history window closed'
            } catch { }
        })

        if ($items.Count -gt 0) { $script:historyList.SelectedIndex = 0 }
        $win.Show()
    } catch {
        Log ("Show-HistoryWindow ERROR: " + $_.Exception.Message)
        try { $script:historyWin = $null } catch { }
        throw
    }
}

function Show-SettingsWindow {
    if ($null -ne $script:settingsWin) {
        try { $script:settingsWin.Activate() | Out-Null } catch { }
        return
    }
    if ($null -eq $script:ui) { Read-UiConfig | Out-Null }

    $win = New-Object System.Windows.Window
    $win.Title = '截图提问 · 设置'
    $win.Width = 590
    $win.Height = 620
    $win.ResizeMode = [System.Windows.ResizeMode]::NoResize
    $win.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
    $win.Topmost = $true
    $win.ShowInTaskbar = $false
    $win.FontFamily = $script:UiFontFamily
    $win.Background = New-SolidBrush '#F7F7F7'
    Enable-CrispText $win

    try {
        $root = [System.Windows.Markup.XamlReader]::Parse(@'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Margin="22,18,22,14" Background="#F7F7F7">
  <StackPanel>
    <TextBlock Text="截图提问 · 设置" FontSize="20" FontWeight="SemiBold" Foreground="#1A1A1A"/>
    <TextBlock Text="保存后立即生效：快捷键会重新注册，外观立即刷新。其他配置（会话、提示词等）见 config.json。" FontSize="11.5" Foreground="#606060" Margin="0,6,0,14" TextWrapping="Wrap"/>

    <TextBlock Text="快捷键" FontSize="13" FontWeight="SemiBold" Foreground="#1A1A1A" Margin="0,0,0,6"/>
    <Grid>
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="96"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <TextBlock Grid.Row="0" Grid.Column="0" Text="截图提问" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <TextBox x:Name="HkAsk" Grid.Row="0" Grid.Column="1" Height="28" FontSize="12.5" Margin="0,0,0,6" Padding="6,3"/>
      <TextBlock Grid.Row="1" Grid.Column="0" Text="发送本批" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <TextBox x:Name="HkSend" Grid.Row="1" Grid.Column="1" Height="28" FontSize="12.5" Margin="0,0,0,6" Padding="6,3"/>
      <TextBlock Grid.Row="2" Grid.Column="1" Text="格式：Alt+S、Ctrl+Alt+Q、F9 …（需至少一个修饰键，F1–F24 除外）" FontSize="11" Foreground="#606060" TextWrapping="Wrap"/>
    </Grid>

    <TextBlock Text="外观" FontSize="13" FontWeight="SemiBold" Foreground="#1A1A1A" Margin="0,16,0,6"/>
    <Grid>
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="96"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <TextBlock Grid.Row="0" Grid.Column="0" Text="主题" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <ComboBox x:Name="CbTheme" Grid.Row="0" Grid.Column="1" Height="28" Width="160" HorizontalAlignment="Left" Margin="0,0,0,6">
        <ComboBoxItem Content="浅色" Tag="light"/>
        <ComboBoxItem Content="深色" Tag="dark"/>
      </ComboBox>
      <TextBlock Grid.Row="1" Grid.Column="0" Text="强调色" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <StackPanel Grid.Row="1" Grid.Column="1" Orientation="Horizontal" Margin="0,0,0,6">
        <TextBox x:Name="AccentBox" Width="110" Height="28" FontSize="12.5" Padding="6,3"/>
        <TextBlock Text="  例如 #0F6CBD" FontSize="11" Foreground="#606060" VerticalAlignment="Center"/>
      </StackPanel>
      <TextBlock Grid.Row="2" Grid.Column="0" Text="胶囊文字" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <TextBox x:Name="CapsuleTextBox" Grid.Row="2" Grid.Column="1" Height="28" FontSize="12.5" Margin="0,0,0,6" Padding="6,3" MaxLength="16"/>
      <TextBlock Grid.Row="3" Grid.Column="0" Text="面板字号" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <ComboBox x:Name="CbFont" Grid.Row="3" Grid.Column="1" Height="28" Width="100" HorizontalAlignment="Left" Margin="0,0,0,6">
        <ComboBoxItem Content="12" Tag="12"/>
        <ComboBoxItem Content="13" Tag="13"/>
        <ComboBoxItem Content="14" Tag="14"/>
        <ComboBoxItem Content="15" Tag="15"/>
        <ComboBoxItem Content="16" Tag="16"/>
        <ComboBoxItem Content="18" Tag="18"/>
      </ComboBox>
      <TextBlock Grid.Row="4" Grid.Column="0" Text="历史保留" VerticalAlignment="Center" FontSize="12.5" Foreground="#1A1A1A"/>
      <ComboBox x:Name="CbHistory" Grid.Row="4" Grid.Column="1" Height="28" Width="110" HorizontalAlignment="Left">
        <ComboBoxItem Content="5 条" Tag="5"/>
        <ComboBoxItem Content="10 条" Tag="10"/>
        <ComboBoxItem Content="20 条" Tag="20"/>
        <ComboBoxItem Content="30 条" Tag="30"/>
        <ComboBoxItem Content="50 条" Tag="50"/>
        <ComboBoxItem Content="100 条" Tag="100"/>
      </ComboBox>
    </Grid>

    <TextBlock x:Name="LblStatus" Margin="0,12,0,0" FontSize="11.5" Foreground="#606060" TextWrapping="Wrap" MinHeight="18"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,8,0">
      <Button x:Name="BtnDefaults" Content="恢复默认" Width="80" Height="30" Margin="0,0,8,0"/>
      <Button x:Name="BtnHistory" Content="历史记录…" Width="92" Height="30" Margin="0,0,8,0"/>
      <Button x:Name="BtnClearCache" Content="清除缓存…" Width="92" Height="30" Margin="0,0,8,0"/>
      <Button x:Name="BtnCancel" Content="取消" Width="72" Height="30" Margin="0,0,8,0"/>
      <Button x:Name="BtnSave" Content="保存并应用" Width="104" Height="30"/>
    </StackPanel>
  </StackPanel>
</Grid>
'@)
        $win.Content = $root
        $script:settingsWin = $win
        $script:settingsHkAsk = $root.FindName('HkAsk')
        $script:settingsHkSend = $root.FindName('HkSend')
        $script:settingsCbTheme = $root.FindName('CbTheme')
        $script:settingsAccent = $root.FindName('AccentBox')
        $script:settingsCapsuleText = $root.FindName('CapsuleTextBox')
        $script:settingsCbFont = $root.FindName('CbFont')
        $script:settingsCbHistory = $root.FindName('CbHistory')
        $script:settingsStatus = $root.FindName('LblStatus')
        $script:settingsSaveBtn = $root.FindName('BtnSave')
        $btnDefaults = $root.FindName('BtnDefaults')
        $btnHistory = $root.FindName('BtnHistory')
        $btnClearCache = $root.FindName('BtnClearCache')
        $btnCancel = $root.FindName('BtnCancel')

        $script:settingsHkAsk.Text = [string]$script:ui.hotkeyAsk
        $script:settingsHkSend.Text = [string]$script:ui.hotkeySend
        $script:settingsAccent.Text = [string]$script:ui.accent
        $script:settingsCapsuleText.Text = [string]$script:ui.capsuleText
        [void](Set-UiComboTag $script:settingsCbTheme ([string]$script:ui.theme))
        [void](Set-UiComboTag $script:settingsCbFont ([string]$script:ui.panelFontSize))
        [void](Set-UiComboTag $script:settingsCbHistory ([string]$script:ui.historyMax))

        $script:settingsSaveBtn.Add_Click({
            try {
                $specA = ConvertTo-HotkeySpec ([string]$script:settingsHkAsk.Text)
                if (-not $specA.Ok) { Set-SettingsStatus ('「截图提问」快捷键无效：' + $specA.Error) '#C42B1C'; return }
                $specB = ConvertTo-HotkeySpec ([string]$script:settingsHkSend.Text)
                if (-not $specB.Ok) { Set-SettingsStatus ('「发送本批」快捷键无效：' + $specB.Error) '#C42B1C'; return }
                if ([string]$specA.Label -eq [string]$specB.Label) { Set-SettingsStatus '两个快捷键不能相同。' '#C42B1C'; return }

                $accent = ([string]$script:settingsAccent.Text).Trim()
                if (-not $accent.StartsWith('#')) { $accent = '#' + $accent }
                if ($accent -notmatch '^#[0-9a-fA-F]{6}$') { Set-SettingsStatus '强调色需要 #RRGGBB 格式（例如 #0F6CBD）。' '#C42B1C'; return }
                $accent = $accent.ToUpperInvariant()

                $theme = Get-UiComboTag $script:settingsCbTheme
                if ($theme -ne 'light' -and $theme -ne 'dark') { $theme = 'light' }
                $capText = ([string]$script:settingsCapsuleText.Text).Trim()
                if ([string]::IsNullOrWhiteSpace($capText)) { $capText = [string]$script:UIConfigDefaults.capsuleText }
                if ($capText.Length -gt 16) { $capText = $capText.Substring(0, 16) }
                $fs = 0
                try { $fs = [int](Get-UiComboTag $script:settingsCbFont) } catch { $fs = 0 }
                if ($fs -lt 11 -or $fs -gt 18) { $fs = [int]$script:UIConfigDefaults.panelFontSize }
                $hm = 0
                try { $hm = [int](Get-UiComboTag $script:settingsCbHistory) } catch { $hm = 0 }
                if ($hm -lt 5 -or $hm -gt 100) { $hm = [int]$script:UIConfigDefaults.historyMax }

                Save-UiConfig @{
                    hotkeyAsk = [string]$specA.Label
                    hotkeySend = [string]$specB.Label
                    theme = $theme
                    accent = $accent
                    capsuleText = $capText
                    panelFontSize = $fs
                    historyMax = $hm
                }
                Read-UiConfig | Out-Null
                Apply-Appearance
                $res = Register-Hotkeys
                Log ("settings saved: hotkeys=" + [string]$specA.Label + " / " + [string]$specB.Label + " theme=" + $theme + " accent=" + $accent + " capsuleText=" + $capText + " fontSize=" + $fs + " historyMax=" + $hm)
                if (-not $res.ask -or -not $res.send) {
                    Set-SettingsStatus '已保存，但至少一个热键注册失败（可能被别的程序占用）——换一个再试。' '#C42B1C'
                    return
                }
                try { $script:settingsWin.Close() } catch { }
            } catch {
                Log ("settings save ERROR: " + $_.Exception.Message)
                Set-SettingsStatus ('保存失败：' + $_.Exception.Message) '#C42B1C'
            }
        })

        $btnDefaults.Add_Click({
            try {
                $d = $script:UIConfigDefaults
                $script:settingsHkAsk.Text = [string]$d.hotkeyAsk
                $script:settingsHkSend.Text = [string]$d.hotkeySend
                $script:settingsAccent.Text = [string]$d.accent
                $script:settingsCapsuleText.Text = [string]$d.capsuleText
                [void](Set-UiComboTag $script:settingsCbTheme ([string]$d.theme))
                [void](Set-UiComboTag $script:settingsCbFont ([string]$d.panelFontSize))
                [void](Set-UiComboTag $script:settingsCbHistory ([string]$d.historyMax))
                Set-SettingsStatus '已填入默认值（还没有保存）—— 点「保存并应用」生效。' '#606060'
            } catch { Log ("settings defaults ERROR: " + $_.Exception.Message) }
        })
        $btnHistory.Add_Click({
            try { Show-HistoryWindow } catch { Log ("settings history ERROR: " + $_.Exception.Message) }
        })
        $btnClearCache.Add_Click({
            try { Invoke-ClearCacheInteractive } catch { Log ("settings clear cache ERROR: " + $_.Exception.Message) }
        })
        $btnCancel.Add_Click({
            try { if ($null -ne $script:settingsWin) { $script:settingsWin.Close() } } catch { }
        })
        $win.Add_Closed({
            try {
                $script:settingsWin = $null
                $script:settingsHkAsk = $null
                $script:settingsHkSend = $null
                $script:settingsCbTheme = $null
                $script:settingsAccent = $null
                $script:settingsCapsuleText = $null
                $script:settingsCbFont = $null
                $script:settingsCbHistory = $null
                $script:settingsStatus = $null
                $script:settingsSaveBtn = $null
                Log 'settings window closed'
            } catch { }
        })

        $win.Show()
    } catch {
        Log ("Show-SettingsWindow ERROR: " + $_.Exception.Message)
        try { $script:settingsWin = $null } catch { }
        throw
    }
}

# ----------------------------------------------------------------------------
# 14) 全局热键 / WM_HOTKEY / 初始化
# ----------------------------------------------------------------------------
function Unregister-Hotkeys {
    try {
        if ($script:hwnd -ne [IntPtr]::Zero) {
            try { [void][ShotHudNative]::UnregisterHotKey($script:hwnd, 0xB001) } catch { }
            try { [void][ShotHudNative]::UnregisterHotKey($script:hwnd, 0xB002) } catch { }
        }
    } catch {
        Log ("UnregisterHotKey ERROR: " + $_.Exception.Message)
    }
}

function Register-Hotkeys {
    if ($null -eq $script:ui) { Read-UiConfig | Out-Null }
    try { Unregister-Hotkeys } catch { }
    $a = ConvertTo-HotkeySpec ([string]$script:ui.hotkeyAsk)
    if (-not $a.Ok) {
        Log ("hotkeyAsk 配置无效（" + $a.Error + "），回退 " + [string]$script:UIConfigDefaults.hotkeyAsk)
        $a = ConvertTo-HotkeySpec ([string]$script:UIConfigDefaults.hotkeyAsk)
    }
    $b = ConvertTo-HotkeySpec ([string]$script:ui.hotkeySend)
    if (-not $b.Ok) {
        Log ("hotkeySend 配置无效（" + $b.Error + "），回退 " + [string]$script:UIConfigDefaults.hotkeySend)
        $b = ConvertTo-HotkeySpec ([string]$script:UIConfigDefaults.hotkeySend)
    }
    $script:hotkeyAskLabel = [string]$a.Label
    $script:hotkeySendLabel = [string]$b.Label
    $script:hotkeyAskOk = $false
    $script:hotkeySendOk = $false
    try {
        if ($script:hwnd -ne [IntPtr]::Zero) {
            $script:hotkeyAskOk = [bool][ShotHudNative]::RegisterHotKey($script:hwnd, 0xB001, [uint32]$a.Modifiers, [uint32]$a.Vk)
        }
    } catch {
        $script:hotkeyAskOk = $false
        Log ("RegisterHotKey " + $a.Label + " ERROR: " + $_.Exception.Message)
    }
    Log ("RegisterHotKey " + $a.Label + " = " + [bool]$script:hotkeyAskOk)
    try {
        if ($script:hwnd -ne [IntPtr]::Zero) {
            $script:hotkeySendOk = [bool][ShotHudNative]::RegisterHotKey($script:hwnd, 0xB002, [uint32]$b.Modifiers, [uint32]$b.Vk)
        }
    } catch {
        $script:hotkeySendOk = $false
        Log ("RegisterHotKey " + $b.Label + " ERROR: " + $_.Exception.Message)
    }
    Log ("RegisterHotKey " + $b.Label + " = " + [bool]$script:hotkeySendOk)
    Update-HotkeyDisplays
    return @{ ask = $script:hotkeyAskOk; send = $script:hotkeySendOk }
}

function Initialize-Hud {
    if ($script:initialized) { return }
    $script:initialized = $true

    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:hud)
        $script:hwnd = $helper.Handle
    } catch {
        Log ("get hwnd ERROR: " + $_.Exception.Message)
    }

    $dpi = 0
    try { $dpi = [ShotHudNative]::GetDpiForHwnd($script:hwnd) } catch { $dpi = 0 }
    Log "loaded hwnd=$($script:hwnd.ToInt64()) dpiMode=$($script:dpiMode) dpi=$dpi"

    Apply-InitialCapsulePosition

    # HwndSource hook：捕获 WM_HOTKEY；绝不在钩子里同步调 Invoke-ShotAsk / 开模态。
    try {
        $source = [System.Windows.Interop.HwndSource]::FromHwnd($script:hwnd)
        if ($null -ne $source) {
            $script:hwndSource = $source
            $script:hudHook = [System.Windows.Interop.HwndSourceHook]{
                param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
                try {
                    if ($msg -eq 0x0312) {
                        $id = 0
                        try { $id = $wParam.ToInt32() } catch { $id = 0 }
                        if ($id -eq 0xB002) {
                            Log 'WM_HOTKEY 0xB002 -> Send-Batch'
                            [void]$script:hud.Dispatcher.BeginInvoke([Action]{ Send-Batch })
                        } elseif ($id -eq 0xB001) {
                            if (-not $script:pickBusy) {
                                Log 'WM_HOTKEY -> Invoke-ShotAsk (BeginInvoke)'
                                [void]$script:hud.Dispatcher.BeginInvoke([Action]{ Invoke-ShotAsk })
                            }
                        }
                    }
                } catch {
                    try { Log ("WM_HOTKEY ERROR: " + $_.Exception.Message) } catch { }
                }
                return [IntPtr]::Zero
            }
            $source.AddHook($script:hudHook)
        } else {
            Log 'HwndSource.FromHwnd returned null'
        }
    } catch {
        Log ("AddHook ERROR: " + $_.Exception.Message)
    }

    # 注册全局热键（读 config.json 的 hotkeyAsk / hotkeySend；失败时仍继续运行）
    $script:lastHotkeyResult = Register-Hotkeys

    Update-HudTooltip
    Update-MenuState

    # 700ms 全局轮询
    try {
        if ($null -eq $script:pollTimer) {
            $pt = New-Object System.Windows.Threading.DispatcherTimer
            $pt.Interval = [TimeSpan]::FromMilliseconds(700)
            $pt.Add_Tick({
                try { On-PollTick } catch { try { Log ("poll tick handler ERROR: " + $_.Exception.Message) } catch { } }
            })
            $script:pollTimer = $pt
            $pt.Start()
        }
    } catch {
        Log ("poll timer ERROR: " + $_.Exception.Message)
    }

    try { Start-SelfTestIfRequested } catch { Log ("selftest start ERROR: " + $_.Exception.Message) }
}

# ----------------------------------------------------------------------------
# 15) 托盘 / 显示隐藏
# ----------------------------------------------------------------------------
function Build-Tray {
    $tray = $null
    try {
        $tray = New-Object System.Windows.Forms.NotifyIcon
        $icon = $null
        $owned = $false
        try {
            $icoPath = Join-Path $script:HereDir 'tray.ico'
            if ([System.IO.File]::Exists($icoPath)) {
                $icon = [System.Drawing.Icon]::new($icoPath)
                $owned = $true
            }
        } catch {
            Log ("tray icon load ERROR: " + $_.Exception.Message)
            $icon = $null
            $owned = $false
        }
        if ($null -eq $icon) {
            $icon = [System.Drawing.SystemIcons]::Application
            $owned = $false
        }
        $tray.Icon = $icon
        $tray.Text = ('截图提问 · ' + [string]$script:hotkeyAskLabel)

        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        $itemAsk = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemAsk.Text = ('截图提问（' + [string]$script:hotkeyAskLabel + '）')
        $itemAsk.Add_Click({
            try { Invoke-ShotAsk } catch { Log ("tray ask ERROR: " + $_.Exception.Message) }
        })
        $itemShow = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemShow.Text = '显示胶囊'
        $itemShow.Add_Click({
            try { Show-Hud } catch { Log ("tray show ERROR: " + $_.Exception.Message) }
        })
        $itemSettings = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemSettings.Text = '设置…'
        $itemSettings.Add_Click({
            try { Show-SettingsWindow } catch { Log ("tray settings ERROR: " + $_.Exception.Message) }
        })
        $itemHistory = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemHistory.Text = '历史记录…'
        $itemHistory.Add_Click({
            try { Show-HistoryWindow } catch { Log ("tray history ERROR: " + $_.Exception.Message) }
        })
        $itemClearCache = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemClearCache.Text = '清除缓存…'
        $itemClearCache.Add_Click({
            try { Invoke-ClearCacheInteractive } catch { Log ("tray clear cache ERROR: " + $_.Exception.Message) }
        })
        $sep = New-Object System.Windows.Forms.ToolStripSeparator
        $sep2 = New-Object System.Windows.Forms.ToolStripSeparator
        $itemExit = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemExit.Text = '退出'
        $itemExit.Add_Click({
            try {
                Close-Tray
                if ($null -ne $script:hud) { $script:hud.Close() }
            } catch { Log ("tray exit ERROR: " + $_.Exception.Message) }
        })
        [void]$menu.Items.Add($itemAsk)
        [void]$menu.Items.Add($itemShow)
        [void]$menu.Items.Add($sep)
        [void]$menu.Items.Add($itemSettings)
        [void]$menu.Items.Add($itemHistory)
        [void]$menu.Items.Add($itemClearCache)
        [void]$menu.Items.Add($sep2)
        [void]$menu.Items.Add($itemExit)

        $tray.ContextMenuStrip = $menu
        $tray.Add_DoubleClick({
            try { Show-Hud } catch { Log ("tray double click ERROR: " + $_.Exception.Message) }
        })
        $tray.Visible = $true

        $script:tray = $tray
        $script:trayIcon = $icon
        $script:trayIconOwned = $owned
        $script:trayMenu = $menu
        $script:trayAskItem = $itemAsk
        Log 'tray icon created'
    } catch {
        Log ("tray create ERROR: " + $_.Exception.Message)
        try { if ($null -ne $tray) { $tray.Dispose() } } catch { }
    }
}

function Close-Tray {
    $tray = $script:tray
    $script:tray = $null
    if ($null -ne $tray) {
        try { $tray.Visible = $false } catch { }
        try { $tray.Dispose() } catch { Log ("tray dispose ERROR: " + $_.Exception.Message) }
    }
    $menu = $script:trayMenu
    $script:trayMenu = $null
    if ($null -ne $menu) {
        try { $menu.Dispose() } catch { }
    }
    $icon = $script:trayIcon
    $owned = $script:trayIconOwned
    $script:trayIcon = $null
    $script:trayIconOwned = $false
    $script:trayAskItem = $null
    if ($null -ne $icon -and $owned) {
        try { $icon.Dispose() } catch { }
    }
}

function Hide-Hud {
    try {
        if ($null -eq $script:hud) { return }
        Save-HudPos
        Log 'hud hidden (收起)'
        $script:hud.Hide()
        if ($null -ne $script:tray) {
            try {
                # NotifyIcon 只有 ShowBalloonTip(int) 与 ShowBalloonTip(int,string,string,ToolTipIcon) 两个重载
                $script:tray.ShowBalloonTip(1500, '截图提问', ('胶囊已收起，' + [string]$script:hotkeyAskLabel + ' 仍然可用。双击托盘图标可以叫回来。'), [System.Windows.Forms.ToolTipIcon]::None)
            } catch {
                Log ("balloon ERROR: " + $_.Exception.Message)
            }
        }
    } catch {
        Log ("Hide-Hud ERROR: " + $_.Exception.Message)
    }
}

function Show-Hud {
    try {
        if ($null -eq $script:hud) { return }
        Log 'hud shown (叫回)'
        if (-not $script:hud.IsVisible) { $script:hud.Show() }
        try { $script:hud.Activate() | Out-Null } catch { }
        Save-HudPos
    } catch {
        Log ("Show-Hud ERROR: " + $_.Exception.Message)
    }
}

# ----------------------------------------------------------------------------
# 16) 700ms 轮询：stop.flag / 答案 / 失败态 / 超时 / tooltip
# ----------------------------------------------------------------------------
function On-PollTick {
    if ($script:closing) { return }
    try {
        $script:tick = [int]$script:tick + 1

        if ([System.IO.File]::Exists($script:StopFile)) {
            try { [System.IO.File]::Delete($script:StopFile) } catch { Log ("delete stop.flag ERROR: " + $_.Exception.Message) }
            Log 'stop.flag seen -> closing'
            $script:closing = $true
            try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { Log ("stop close ERROR: " + $_.Exception.Message) }
            return
        }

        if ($script:askingSince -ne [DateTime]::MinValue) {
            try {
                Update-AnswerFile
                $done = $false

                if (-not [string]::IsNullOrWhiteSpace([string]$script:AnswerFile) -and [System.IO.File]::Exists([string]$script:AnswerFile)) {
                    try {
                        $fi = [System.IO.FileInfo]::new([string]$script:AnswerFile)
                        if ($fi.LastWriteTime -gt $script:lastAskAt) {
                            $raw = [System.IO.File]::ReadAllText([string]$script:AnswerFile, [System.Text.Encoding]::UTF8)
                            $txt = ([string]$raw).TrimStart([char]0xFEFF).Trim()
                            if ($txt.Length -eq 0) { $txt = '(空)' }
                            $script:askingSince = [DateTime]::MinValue
                            Update-AnswerPanel $txt
                            try { Add-HistoryEntry -Text $txt -Title ([string]$script:lastAskTitle) } catch { Log ("history add ERROR: " + $_.Exception.Message) }
                            $done = $true
                        }
                    } catch {
                        Log ("answer read ERROR: " + $_.Exception.Message)
                    }
                }

                if (-not $done) {
                    $failed = $false
                    try {
                        if ([System.IO.File]::Exists($script:ShotStateFile)) {
                            $sraw = [System.IO.File]::ReadAllText($script:ShotStateFile, [System.Text.Encoding]::UTF8)
                            $sraw = ([string]$sraw).TrimStart([char]0xFEFF)
                            if (-not [string]::IsNullOrWhiteSpace($sraw)) {
                                $sj = $sraw | ConvertFrom-Json
                                if ($null -ne $sj -and [string]$sj.kind -eq 'ask-failed') {
                                    $script:askingSince = [DateTime]::MinValue
                                    $stext = ''
                                    try { $stext = [string]$sj.text } catch { $stext = '' }
                                    Update-AnswerPanel $stext
                                    $failed = $true
                                    Log ("ask-failed: " + $stext)
                                }
                            }
                        }
                    } catch {
                        Log ("shot-state read ERROR: " + $_.Exception.Message)
                    }

                    if (-not $failed) {
                        if (((Get-Date) - $script:askingSince).TotalMinutes -gt 3.0) {
                            $script:askingSince = [DateTime]::MinValue
                            Update-AnswerPanel '等了 3 分钟还没等到回答。看 $DSH_HOME\shot-ask\shot-host.log 里的 ask.request result。'
                            Log 'answer timeout (3 min)'
                        }
                    }
                }
            } catch {
                Log ("answer poll ERROR: " + $_.Exception.Message)
            }
        }

        if (($script:tick % 7) -eq 0) { Update-HudTooltip }
    } catch {
        Log ("poll tick ERROR: " + $_.Exception.Message)
    }
}

# ----------------------------------------------------------------------------
# 17) 关闭清理
# ----------------------------------------------------------------------------
function On-HudClosed {
    try { Log 'hud closed' } catch { }
    try { Save-HudPos } catch { Log ("closed Save-HudPos ERROR: " + $_.Exception.Message) }
    Unregister-Hotkeys
    try {
        if ($null -ne $script:hwndSource -and $null -ne $script:hudHook) {
            $script:hwndSource.RemoveHook($script:hudHook)
        }
    } catch { Log ("closed RemoveHook ERROR: " + $_.Exception.Message) }
    $script:hwndSource = $null

    $script:closing = $true
    try { if ($null -ne $script:pollTimer) { $script:pollTimer.Stop() } } catch { }
    try { if ($null -ne $script:pendingPickerTimer) { $script:pendingPickerTimer.Stop() } } catch { }
    try { if (-not $script:ovClosed) { Close-Overlay } } catch { Log ("closed Close-Overlay ERROR: " + $_.Exception.Message) }
    try {
        if ($null -ne $script:pickerWin) {
            $pw = $script:pickerWin
            $script:pickerWin = $null
            $pw.Close()
        }
    } catch { Log ("closed picker ERROR: " + $_.Exception.Message) }
    try {
        if ($null -ne $script:answerWin) {
            $aw = $script:answerWin
            $script:answerWin = $null
            $aw.Close()
        }
    } catch { Log ("closed answer ERROR: " + $_.Exception.Message) }
    try {
        if ($null -ne $script:settingsWin) {
            $sw = $script:settingsWin
            $script:settingsWin = $null
            $sw.Close()
        }
    } catch { Log ("closed settings ERROR: " + $_.Exception.Message) }
    try {
        if ($null -ne $script:historyWin) {
            $hw = $script:historyWin
            $script:historyWin = $null
            $hw.Close()
        }
    } catch { Log ("closed history ERROR: " + $_.Exception.Message) }
    try { Close-Tray } catch { Log ("closed tray ERROR: " + $_.Exception.Message) }
    try { Remove-PidFile } catch { }
    try {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
    } catch {
        Log ("InvokeShutdown ERROR: " + $_.Exception.Message)
    }
}

# ----------------------------------------------------------------------------
# 18) 自检开关（调试用；正常使用时一个都不带）
# ----------------------------------------------------------------------------
function Write-SelftestLine {
    param([string]$Line)
    try { [Console]::Out.WriteLine([string]$Line) } catch { }
}

function Resolve-OutputPath {
    param([string]$Path, [string]$DefaultName)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return (Join-Path $script:DataDir $DefaultName)
    }
    return [System.IO.Path]::GetFullPath($Path)
}

function Render-WindowToPng {
    param(
        [System.Windows.Window]$Window,
        [string]$Path
    )
    if ($null -eq $Window) { throw 'window is null' }
    $root = $Window.Content
    if ($null -eq $root) { throw 'window content is null' }
    $Window.UpdateLayout()

    $sx = 1.0
    $sy = 1.0
    try {
        $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($root)
        if ($null -ne $dpi) {
            $sx = [double]$dpi.DpiScaleX
            $sy = [double]$dpi.DpiScaleY
        }
    } catch {
        $sx = 1.0
        $sy = 1.0
    }
    if ($sx -le 0) { $sx = 1.0 }
    if ($sy -le 0) { $sy = 1.0 }

    $cw = [double]$root.ActualWidth
    $ch = [double]$root.ActualHeight
    if ($cw -le 0 -or $ch -le 0) { throw "empty visual ${cw}x${ch}" }
    $w = [int][Math]::Ceiling($cw * $sx)
    $h = [int][Math]::Ceiling($ch * $sy)
    if ($w -lt 1 -or $h -lt 1) { throw "empty render target ${w}x${h}" }

    $rtb = [System.Windows.Media.Imaging.RenderTargetBitmap]::new(
        $w,
        $h,
        (96.0 * $sx),
        (96.0 * $sy),
        [System.Windows.Media.PixelFormats]::Pbgra32
    )
    $rtb.Render($root)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    [void]$enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not [System.IO.Directory]::Exists($dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $enc.Save($fs) } finally { $fs.Close() }
    $bytes = ([System.IO.FileInfo]::new($Path)).Length
    return @{ W = $w; H = $h; Bytes = $bytes }
}

function Start-SelfTestIfRequested {
    # 优先顺序：Pill → Panel → Shot → Ask → Picker → Menu → Batch。
    # 所有延时动作只读 $script: 变量，避免函数局部变量在回调里失效。

    if ($SelfTestPill) {
        $script:selftestPath = Resolve-OutputPath $SelfTestShot 'selftest-pill.png'
        $script:selftestTimer = Start-DelayedAction 900 {
            try {
                if ($null -ne $script:hud) {
                    $info = Render-WindowToPng -Window $script:hud -Path $script:selftestPath
                    Write-SelftestLine ("selftest pill: {0}x{1} -> {2}" -f $info.W, $info.H, $script:selftestPath)
                }
            } catch {
                Log ("selftest pill ERROR: " + $_.Exception.Message)
                Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
            } finally {
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestPanel -or $SelfTestPanelShort) {
        $script:selftestPath = Resolve-OutputPath $SelfTestShot 'selftest-panel.png'
        if ($SelfTestPanelShort) {
            $script:selftestSample = $script:PanelSampleShort
        } else {
            $script:selftestSample = $script:PanelSampleLong
        }
        $script:selftestTimer = Start-DelayedAction 1000 {
            try {
                Show-AnswerPanel -Text $script:selftestSample -Title '截图提问 · 示例会话'
                $script:selftestPanelRenderTimer = Start-DelayedAction 700 {
                    try {
                        if ($null -ne $script:answerWin) {
                            $info = Render-WindowToPng -Window $script:answerWin -Path $script:selftestPath
                            Write-SelftestLine ("selftest panel: {0}x{1} -> {2}" -f $info.W, $info.H, $script:selftestPath)
                        } else {
                            Write-SelftestLine 'selftest ERROR: panel not created'
                        }
                    } catch {
                        Log ("selftest panel ERROR: " + $_.Exception.Message)
                        Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
                    } finally {
                        try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                    }
                }
            } catch {
                Log ("selftest panel ERROR: " + $_.Exception.Message)
                Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ((-not [string]::IsNullOrWhiteSpace($SelfTestShot)) -and (-not $SelfTestSettings) -and (-not $SelfTestHistory) -and (-not $SelfTestClearCache)) {
        $script:selftestPath = [System.IO.Path]::GetFullPath($SelfTestShot)
        $script:selftestOverlayFlag = [bool]$SelfTestOverlay
        $script:selftestTimer = Start-DelayedAction 1200 {
            $frozen = $null
            try {
                $script:askStartedAt = Get-Date
                $frozen = Get-FrozenFrame

                if ($script:selftestOverlayFlag) {
                    $script:selftestOverlayTimer = Start-DelayedAction 900 { Cancel-Overlay }
                    try {
                        [void](Select-RegionOnScreen -Source $frozen.Source -VsRect $frozen.Rect)
                    } catch {
                        Log ("selftest overlay ERROR: " + $_.Exception.Message)
                    } finally {
                        try { Stop-DelayedAction $script:selftestOverlayTimer } catch { }
                    }
                }

                $vs = $frozen.Rect
                $vsW = [int]$vs.Width
                $vsH = [int]$vs.Height
                $sx = [int][Math]::Min(120, [Math]::Max(0, $vsW - 1))
                $sy = [int][Math]::Min(120, [Math]::Max(0, $vsH - 1))
                $sw = [int][Math]::Min(700, [Math]::Max(120, $vsW - 320))
                $sh = [int][Math]::Min(460, [Math]::Max(120, $vsH - 320))
                $sw = [int][Math]::Min($sw, [Math]::Max(1, $vsW - $sx))
                $sh = [int][Math]::Min($sh, [Math]::Max(1, $vsH - $sy))
                $rect = @{ X = $sx; Y = $sy; W = $sw; H = $sh }
                $bytes = Save-CroppedPng -Source $frozen.Source -Rect $rect -Path $script:selftestPath
                Write-SelftestLine ("selftest: OK path={0} bytes={1} region={2}x{3} virtual={4}x{5}" -f $script:selftestPath, $bytes, $sw, $sh, $vsW, $vsH)
            } catch {
                Log ("selftest shot ERROR: " + $_.Exception.Message)
                Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
            } finally {
                try { Restore-Hud } catch { }
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestAsk) {
        $script:selftestAskSeconds = [int]$SelfTestAskSecs
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                $script:autoRect = @{ X = 120; Y = 120; W = 700; H = 320 }
                try {
                    Invoke-ShotAsk
                } finally {
                    $script:autoRect = $null
                }
                $ms = [Math]::Max(0, [int]$script:selftestAskSeconds) * 1000
                $script:selftestExitTimer = Start-DelayedAction $ms {
                    try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                }
            } catch {
                Log ("selftest ask ERROR: " + $_.Exception.Message)
                try { $script:autoRect = $null } catch { }
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestPicker) {
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                Show-SessionPicker
                $script:selftestExitTimer = Start-DelayedAction 8000 {
                    try { if ($null -ne $script:pickerWin) { $script:pickerWin.Close() } } catch { }
                    try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                }
            } catch {
                Log ("selftest picker ERROR: " + $_.Exception.Message)
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestSettings) {
        $script:selftestPath = Resolve-OutputPath $SelfTestShot 'selftest-settings.png'
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                Show-SettingsWindow
                $script:selftestPanelRenderTimer = Start-DelayedAction 900 {
                    try {
                        if ($null -ne $script:settingsWin) {
                            $info = Render-WindowToPng -Window $script:settingsWin -Path $script:selftestPath
                            Write-SelftestLine ("selftest settings: {0}x{1} -> {2}" -f $info.W, $info.H, $script:selftestPath)
                            Write-SelftestLine ("selftest settings fields: hotkeyAsk=" + [string]$script:settingsHkAsk.Text + " theme=" + (Get-UiComboTag $script:settingsCbTheme) + " accent=" + [string]$script:settingsAccent.Text + " capsuleText=" + [string]$script:settingsCapsuleText.Text + " fontSize=" + (Get-UiComboTag $script:settingsCbFont) + " historyMax=" + (Get-UiComboTag $script:settingsCbHistory))
                            try {
                                $pt = $script:settingsSaveBtn.TranslatePoint([System.Windows.Point]::new(0,0), $script:settingsWin)
                                Write-SelftestLine ("selftest settings layout: win=" + [math]::Round([double]$script:settingsWin.ActualWidth,1) + " root=" + [math]::Round([double]$script:settingsWin.Content.ActualWidth,1) + " saveX=" + [math]::Round([double]$pt.X,1) + " saveW=" + [math]::Round([double]$script:settingsSaveBtn.ActualWidth,1))
                            } catch { }
                            try {
                                # 模拟改值并点「保存并应用」，验证配置落盘 + 立即生效
                                $script:settingsHkAsk.Text = 'Ctrl+Alt+F12'
                                $script:settingsHkSend.Text = 'Ctrl+Alt+Shift+F12'
                                [void](Set-UiComboTag $script:settingsCbTheme 'light')
                                $script:settingsAccent.Text = '#0E7A0D'
                                $script:settingsCapsuleText.Text = '测试胶囊'
                                [void](Set-UiComboTag $script:settingsCbFont '15')
                                [void](Set-UiComboTag $script:settingsCbHistory '20')
                                $script:settingsSaveBtn.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Button]::ClickEvent))
                                Write-SelftestLine ("selftest settings save: closed=" + [bool]($null -eq $script:settingsWin) + " theme=" + [string]$script:ui.theme + " accent=" + [string]$script:ui.accent + " font=" + [string]$script:ui.panelFontSize + " hist=" + [string]$script:ui.historyMax + " hk=" + [string]$script:ui.hotkeyAsk + "/" + [string]$script:ui.hotkeySend + " askOk=" + [bool]$script:hotkeyAskOk + " sendOk=" + [bool]$script:hotkeySendOk)
                            } catch { Write-SelftestLine ("selftest settings save ERROR: " + $_.Exception.Message) }
                        } else {
                            Write-SelftestLine 'selftest ERROR: settings window not created'
                        }
                    } catch {
                        Log ("selftest settings render ERROR: " + $_.Exception.Message)
                        Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
                    } finally {
                        try { if ($null -ne $script:settingsWin) { $script:settingsWin.Close() } } catch { }
                        try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                    }
                }
            } catch {
                Log ("selftest settings ERROR: " + $_.Exception.Message)
                Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestHistory) {
        $script:selftestPath = Resolve-OutputPath $SelfTestShot 'selftest-history.png'
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                Show-HistoryWindow
                $script:selftestPanelRenderTimer = Start-DelayedAction 900 {
                    try {
                        if ($null -ne $script:historyWin) {
                            $info = Render-WindowToPng -Window $script:historyWin -Path $script:selftestPath
                            Write-SelftestLine ("selftest history: {0}x{1} -> {2}" -f $info.W, $info.H, $script:selftestPath)
                            Write-SelftestLine ("selftest history items: " + @($script:historyItems).Count + " listItems=" + $script:historyList.Items.Count)
                        } else {
                            Write-SelftestLine 'selftest ERROR: history window not created'
                        }
                    } catch {
                        Log ("selftest history render ERROR: " + $_.Exception.Message)
                        Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
                    } finally {
                        try { if ($null -ne $script:historyWin) { $script:historyWin.Close() } } catch { }
                        try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                    }
                }
            } catch {
                Log ("selftest history ERROR: " + $_.Exception.Message)
                Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestClearCache) {
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                # 造一点缓存：_ask.png、_ask-batch-*.png、历史（含 2 个截图副本）、ask.text
                $p1 = Join-Path $script:DataDir '_ask.png'
                $p2 = Join-Path $script:DataDir '_ask-batch-selftest-1.png'
                $p3 = Join-Path $script:DataDir '_ask_20261203_0145.png'
                [System.IO.File]::WriteAllBytes($p1, [byte[]](1, 2, 3, 4, 5))
                [System.IO.File]::WriteAllBytes($p2, [byte[]](6, 7, 8, 9))
                [System.IO.File]::WriteAllBytes($p3, [byte[]](10, 11, 12, 13, 14, 15))
                [System.IO.File]::WriteAllText((Join-Path $script:DataDir 'ask.text'), 'x', [System.Text.Encoding]::UTF8)
                $script:lastAskShots = @($p1, $p2)
                Add-HistoryEntry -Text '缓存自检答案' -Title '缓存自检'
                [void]$script:batch.Add($p2)
                $before = Get-CacheSummary
                $res = Invoke-ClearCache
                $after = Get-CacheSummary
                $histExists = [System.IO.File]::Exists($script:HistoryFile)
                $askExists = [System.IO.File]::Exists($p1)
                $batchExists = [System.IO.File]::Exists($p2)
                $oldShotExists = [System.IO.File]::Exists($p3)
                $askTextExists = [System.IO.File]::Exists((Join-Path $script:DataDir 'ask.text'))
                $histDirFiles = 0
                try { if ([System.IO.Directory]::Exists($script:HistoryDir)) { $histDirFiles = [System.IO.Directory]::GetFiles($script:HistoryDir).Length } } catch { }
                Write-SelftestLine ("selftest clearcache: ok=" + [bool]$res.ok + " before(h=" + $before.History + ",hfiles=" + $before.HistoryFiles + ",shots=" + $before.Shots + ",batch=" + $before.Batch + ",temp=" + $before.Temp + ") after(h=" + $after.History + ",shots=" + $after.Shots + ",batch=" + $after.Batch + ",temp=" + $after.Temp + ") files=" + [int]$res.files + " histExists=" + $histExists + " askExists=" + $askExists + " batchExists=" + $batchExists + " oldShotExists=" + $oldShotExists + " askTextExists=" + $askTextExists + " histDirFiles=" + $histDirFiles)
            } catch {
                Log ("selftest clearcache ERROR: " + $_.Exception.Message)
                Write-SelftestLine ("selftest ERROR: " + $_.Exception.Message)
            } finally {
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestMenu) {
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                $menu = $script:contextMenu
                if ($null -ne $menu) {
                    $menu.PlacementTarget = $script:hud
                    $menu.Placement = [System.Windows.Controls.Primitives.PlacementMode]::Bottom
                    $menu.IsOpen = $true
                }
                $script:selftestMenuTimer = Start-DelayedAction 350 {
                    try {
                        $mi = $script:miPicker
                        if ($null -ne $mi) {
                            $mi.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.MenuItem]::ClickEvent))
                        }
                        try {
                            if ($null -ne $script:contextMenu) { $script:contextMenu.IsOpen = $false }
                        } catch { }
                    } catch {
                        Log ("selftest menu click ERROR: " + $_.Exception.Message)
                    }
                }
                $script:selftestExitTimer = Start-DelayedAction 4000 {
                    try { if ($null -ne $script:pickerWin) { $script:pickerWin.Close() } } catch { }
                    try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                }
            } catch {
                Log ("selftest menu ERROR: " + $_.Exception.Message)
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    if ($SelfTestBatch) {
        $script:selftestTimer = Start-DelayedAction 1200 {
            try {
                Set-Mode 'batch'
                $script:autoRect = @{ X = 120; Y = 120; W = 700; H = 320 }
                try {
                    for ($i = 0; $i -lt 3; $i++) {
                        Invoke-ShotAsk
                    }
                } finally {
                    $script:autoRect = $null
                }
                Send-Batch
                Write-SelftestLine 'selftest batch: 3 shots sent'
                $script:selftestExitTimer = Start-DelayedAction 1500 {
                    try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
                }
            } catch {
                Log ("selftest batch ERROR: " + $_.Exception.Message)
                try { $script:autoRect = $null } catch { }
                try { if ($null -ne $script:hud) { $script:hud.Close() } } catch { }
            }
        }
        return
    }

    # SelfTestMulti 是占位：接受参数，不做任何事。
}

# ----------------------------------------------------------------------------
# 19) 主流程：Show() + Dispatcher.Run()（绝不用 ShowDialog 当主循环）
# ----------------------------------------------------------------------------
$script:selftestAskSeconds = [int]$SelfTestAskSecs

try {
    Restore-StartupSettings
    try {
        Read-UiConfig | Out-Null
        Sync-HotkeyLabels
    } catch { Log ("startup UI config ERROR: " + $_.Exception.Message) }

    try {
        $disp = [System.Windows.Threading.Dispatcher]::CurrentDispatcher
        $disp.Add_UnhandledException({
            param($sender, $e)
            try {
                $ex = $e.Exception
                Log ("UNHANDLED " + $ex.GetType().Name + ": " + $ex.Message)
            } catch { }
            try { $e.Handled = $true } catch { }
        })
    } catch {
        Log ("register UnhandledException ERROR: " + $_.Exception.Message)
    }

    Build-CapsuleWindow
    try { Apply-Appearance } catch { Log ("startup Apply-Appearance ERROR: " + $_.Exception.Message) }
    Build-Tray
    Update-HudTooltip
    $script:hud.Show()
    [System.Windows.Threading.Dispatcher]::Run()
    Log 'dispatcher exited'
} catch {
    Log ("FATAL: " + $_.Exception.Message)
    try { Log ("FATAL stack: " + $_.ScriptStackTrace) } catch { }
    try { Close-Tray } catch { }
    try { Remove-PidFile } catch { }
    try { [Console]::Error.WriteLine("shot-hud fatal: " + $_.Exception.Message) } catch { }
    exit 1
} finally {
    try { Close-Tray } catch { }
    try { Remove-PidFile } catch { }
}
exit 0
