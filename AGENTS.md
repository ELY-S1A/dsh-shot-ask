# AGENTS.md —— 给「下一个人的 agent」的交接说明

你正在帮用户安装 / 排障一个 **DSH（DeepSeek Harness）插件**：`dsh-shot-ask`。
读完这一页再动手；每条"踩过的坑"都对应一次真机故障。

---

## 0. 一句话定位

Windows 桌面工具：按 `Alt+S` 框选屏幕 → 截图发给**用户显式指定的 DSH 会话** →
模型看图后用 `shot_answer` 工具提交答案 → 插件写回文件并显示在置顶浮窗里。**不碰 DSH 主窗口。**

## 1. 链路（先理解这个，再谈排障）

```
Alt+S / 点胶囊
  └─ assets/shot-hud.ps1（常驻 PowerShell + WPF 进程，宿主拉起）
       藏胶囊 → 抓整屏静帧 → 覆盖窗拖框 → 裁 PNG 写 $DSH_HOME\shot-ask\_ask.png
       → 写 ask.request（内容 = "region"）
  └─ lib/index.js（宿主半边，跑在 DSH 进程里）
       fs.watch 到 ask.request → 选定会话 → agent.followup(提示词 + 截图绝对路径 + 回传路径)
  └─ 目标会话的 agent
       read_image 读图 → 回答 → 调 shot_answer({text:"答案原文"})（0.6.0+，宿主注册的工具）
  └─ lib/index.js 的 shot_answer.execute
       把 text 写进 <会话 cwd>\shot-answer.txt
  └─ shot-hud.ps1 定时器（0.7s）
       读 answer-path 指向的文件 → 显示在置顶面板
```

四个关键事实：

1. **答案不是从会话事件流读的**：0.6.0+ 提示词要求模型调用 `shot_answer` 工具，宿主的 execute 写
   `shot-answer.txt`；旧的「模型自己覆写文件」只作工具不可用时的兜底。`[悬浮球回传]` 那段提示词是链路的一部分，**不要"优化"掉**。
2. **截图路径是绝对的**（`$DSH_HOME\shot-ask\_ask.png`），目标会话要能读工作区外的文件。
3. **答案文件落在目标会话的 cwd**，会留文件。
4. **选会话是显式的**：`ask.target`（胶囊上选的）> `config.askSession` > 关闭的自动兜底。
   没选就报「还没选会话」而**不发送**——刻意的安全默认，别改回自动选最新。

## 2. 安装（只发 zip，不走 npm）

用户手里是一个解压目录。**包根 = 含 package.json 的那一层。**

```
plugin_manager install_bundle  target=file:<解压目录的绝对路径，正斜杠更好>
```

- 装完 **必须让用户自己重启 DSH**。⚠️ 如果你就跑在 DSH 里，**不要自己重启**——会杀掉你自己的会话。
- 备选：`tools\install.ps1`（建目录联接 + 改 profile 的 package.json，改前备份，不写 BOM）。
- 装好的位置：`%USERPROFILE%\.dsh\profiles\<profile>\node_modules\dsh-shot-ask`
  ⚠️ 通常是**拷贝/联接**，改源码不一定自动生效——用 `tools\sync.ps1` 或重装。

## 3. 装完的验证清单（按顺序，别跳）

```powershell
Select-String -Path "$env:USERPROFILE\.dsh\shot-ask\shot-host.log" -Pattern "自动起球|ball-start|服务就绪" | Select-Object -Last 5
Select-String -Path "$env:USERPROFILE\.dsh\shot-ask\shot-hud.log" -Pattern "RegisterHotKey|tray icon|show enter" | Select-Object -Last 5
```

期望：`RegisterHotKey Alt+S = True`、`tray icon created`。

**然后必须让用户先选会话**（右键胶囊 →「选择会话…」），否则按 Alt+S 只会得到「还没选会话」。
选择框应当**能开、能关**：日志里 `session picker shown (items=N)` → 点取消/Esc 后 `picker closed`。

选定后让用户自己按一次 Alt+S 框一小块，再看：

```powershell
Select-String -Path "$env:USERPROFILE\.dsh\shot-ask\shot-hud.log" -Pattern "overlay shown|selection phys|shot-ask saved" | Select-Object -Last 3
Select-String -Path "$env:USERPROFILE\.dsh\shot-ask\shot-host.log" -Pattern "ask.request seen|ask.request result" | Select-Object -Last 2
```

期望：`overlay shown after ~150-300ms` → `selection phys=WxH` → `ask.request result ok=true`。

## 4. 踩过的坑（有症状 → 直接看这条）

| 症状 | 根因 | 修法（已在包里） |
|---|---|---|
| **截完图两三秒后胶囊凭空消失** | 胶囊窗用 `ShowDialog()`；从定时器/热键钩子回调里 `Show()` 第二个窗口会顶掉模态帧，脚本走到底、exit 0 | 必须 `$hud.Show()` + `Dispatcher.Run()`，关窗时 `InvokeShutdown()`。**别改回去** |
| **选择框点了没反应 / 关不掉** | 两个独立原因：① 按钮模板漏了 `xmlns:x`，`XamlReader.Parse` 抛异常，窗口根本没建；② 非模态窗口的事件处理器里引用了**函数局部变量** `$dlg`，函数返回后作用域没了 → `$null.Close()` 被空 catch 吞掉 | 模板补 `xmlns:x`；所有处理器改用 `$script:pickerWin`；弃用 `DialogResult`（非模态下非法） |
| **收起胶囊后 Alt+S 失效** | `RegisterHotKey` 绑在胶囊窗口 hwnd，关窗口热键就没了 | 「收起」只 `Hide()`；托盘图标负责叫回与真退出 |
| 按键约 0.5s 延迟 | 热键只置标志、等 700ms 轮询定时器来取 | 热键直接 `Dispatcher.BeginInvoke`；抓屏前等待 140→55ms |
| 抓图缺右下角 / 坐标错 | 进程不是 per-monitor DPI aware | 启动即 `SetProcessDpiAwarenessContext(-4)`；物理↔DIP 用 `GetDpiForWindow/96` |
| 覆盖窗拖框时鼠标"漏" | 覆盖窗开了 `AllowsTransparency`，透明像素穿透 | 覆盖窗必须**不透明** + 自己画 EvenOdd 遮罩 |
| 脚本语法崩、中文乱码 | `.ps1` 存成无 BOM 的 UTF-8（PS 5.1 按 GBK 解） | 含中文的 `.ps1` 必须 **UTF-8 with BOM**；`tools\sync.ps1` 会检查并补 |
| **贴图被拦："当前模型不支持图片"** | 不是模型，是配置没声明 `input: [text, image]` | 在 profile 的 `cordis.patch.yml` 给该模型加 `input: [text, image]`，重启 DSH |
| **截图发进了不相干的对话** | 旧版在"没选会话"时自动发最近活跃会话 | 已默认关闭（`autoPickNewest: false`）→ 安全失败。**别改回 true 当默认** |
| **问了三张却只看到最后一张** | 只换了桌面端（或只换宿主）——两边协议不一致：旧宿主把 `{"mode":"batch",...}` 当普通字符串，走了"自己整屏截一张"的兜底，写进同一个 `_ask.png`，后截的覆盖前一张 | 协议改动必须**宿主 + 桌面端一起换、一起重启**；多张模式的请求是 `{"mode":"batch","shots":[...]}` |
| **右键胶囊菜单打不开（首次启动更明显）** | 菜单里加了 `Separator`，而 `ItemContainerStyle` 的 TargetType 写成了 `MenuItem` —— ContextMenu 会把该样式套到**每个**子项，包括 Separator，于是 `IsOpen = true` 抛「样式不能应用于类型 Separator」 | 样式的 TargetType 用 `Control`（MenuItem/Separator 都是 Control）；别用 MenuItem |
| 模型不支持图却"答得头头是道" | 链路走 `read_image`，不经前端贴图检查，不报错 | 先确认目标会话模型真能看图 |

### 这一类 bug 的共同点（值得记）

`shot-hud.ps1` 是**长驻 WPF 进程**，所有逻辑都在事件回调里跑。反复踩的都是同一件事：
**回调捕获的变量活不过定义它的作用域**。

- 函数局部变量（`$t`、`$dlg`）在函数返回后失效 → 处理器里请用 `$script:` 作用域
- 回调里开窗口/对话框有帧嵌套风险 → 非模态 + `Dispatcher.BeginInvoke`/延迟定时器
- 空 `catch {}` 让这类问题无声无息 → 至少 `Log` 一行（现在有 Dispatcher 级 `UNHANDLED` 兜底）

## 5. 排障顺序（四层，从下往上）

```
shot-host.log 的自检/装配行
  → ball-start spawned / 自动起球结果
    → ask.request seen + ask.request result
      → shot-hud.log 的 overlay shown / selection phys / shot-ask saved
  → shot-host.log 有没有 shot_answer: 已提交（面板才有东西显示）
```

- **没有胶囊**：`自动起球结果 ok=false` → 看 `ball-start exit code`；也可能是杀软拦了 powershell。
- **`ask.request result ok=false`**：`msg=` 就是原因（最常见：`还没选会话`、`拿不到可投递的 agent`）。
- **面板一直"正在思考…"**：`ask diag` 行有，但 `shot-host.log` 没有 `shot_answer: 已提交` → 模型没调用 shot_answer 工具；
  再看 apply 日志有没有 `shot_answer 工具已注册`（没有就是 tools 服务没拿到）。
- **确认发往哪段**：tooltip 显示「发往：<会话名>」；落盘是 `ask.target`（优先）与 `config.json` 的 `askSession`。

## 6. 绝对不要做的事

1. **不要自己重启 DSH**（你在里面跑）。让用户按。
2. **不要改 `shot-hud.ps1` 的窗口模型**（ShowDialog / Application.Run）。
3. **不要删提示词里的 `[悬浮球回传]` 段，也不要删 `shot_answer` 工具注册**——0.6.0+ 答案回传靠它（旧写文件路径只是兜底）。
4. **不要把 `autoPickNewest` 打开当默认**——会把截图塞进用户正在写的对话。
5. **不要"顺手"给模型加 `input: [text, image]` 来试**：那是声明不是检查；先确认模型是"看图"
   而不是"出图"（`hy-image-*` 这类多半是文生图）。
6. **不要在 DSH 设置面板里改模型/插件的同时手改 `cordis.patch.yml`**——面板保存会覆盖手改。
7. **不要把 `%USERPROFILE%\.dsh\shot-ask\` 当缓存删**：里面有用户选的会话（`ask.target`）和日志。
8. **不要用空数据自检**：选择框那个 bug 就是因为自检目录里没有 `sessions.json`（列表为空）才漏掉的。
   复现类问题请拷真实的 `sessions.json` 进去。

## 7. 目录结构

| 文件 | 角色 |
|---|---|
| `lib/index.js` | 宿主半边：拉起胶囊、监听 `ask.request`、投递、注册 `shot_answer` 回传工具、写回传路径；带信任栅栏的 `/dsh-shot-ask/*` 路由 |
| `lib/config.js` | 配置（`$DSH_HOME\shot-ask\config.json`；优先级：环境变量 > 文件 > 默认） |
| `assets/shot-hud.ps1` | **桌面半边**：Fluent 胶囊 + 托盘 + 框选覆盖层 + 置顶回答面板 + 全局热键 + 会话选择框 + 设置/历史窗口 + 外观/历史 |
| `assets/shot-full.ps1` | 整屏截图（只被 `shot` 兜底模式用；`region` 模式不用） |
| `tools/install.ps1` / `uninstall.ps1` | 备用安装/卸载 |
| `tools/sync.ps1` | 把改动同步进 profile 的拷贝，并检查 BOM 与语法 |

## 8. 兼容性

验证过 **DSH 0.4.0-rc.2 / Windows / PowerShell 5.1**（`package.json` 已声明 `engines.dsh: ^0.4.0-rc.2`）。
0.3.0-rc.2 ~ 0.3.0-rc.5 的最后一版是 0.7.2；0.8.0 起只声明 0.4.x。
依赖的内部接入点：`sessionQuery.listSessions`、`agents.get`、`sessionController.resolveAgent`、
`agent.followup`、`@deepseek-ai/dsh-llm` 的 `createUserMessage`、`ctx.tools.register`（shot_answer 工具，0.6.0+）。
0.4.0-rc.2 下：`sessionQuery.listSessions` 仍返回 `SessionRecord[]`（`{header,...}`）；`sessionController.resolveAgent` 仍返回 `{agent}|{error}`；
`agent.followup(createUserMessage(...))` 仍可投递；`ctx.tools.register` 仍接受原始 ToolDefinition；
`webServer.register` 仍接受 `{kind:'exact', path, handler}`，但默认 `auth: 'required'`（未登录 401）。

DSH 大版本升级后，先看 `shot-host.log` 有没有 `==== dsh-shot-ask v… apply` 和 `服务就绪：HTTP 路由已注册`。

## 9. 数据目录与迁移（0.5.0）

- 数据目录：`%USERPROFILE%\.dsh\shot-ask\`（旧版是 `.dsh\pet\`；首次 apply 时自动 rename 过来，并把
  `pet-state.json`/`pet-ball.pid`/`pet-host.log`/`pet-ball.log` 改名为 `shot-*`/`shot-hud.*`）。
- 目标会话 cwd 下的答案文件也从 `pet-answer.txt` 改名为 `shot-answer.txt`（旧文件留在原地，无害）。
- 环境变量前缀由 `DSHW_PET_` 改为 `DSHW_SHOT_`（例如 `DSHW_SHOT_ASK_SESSION`、`DSHW_SHOT_AUTO_START_BALL`）。

## 10. P1（0.7.0）：设置 / 可配置热键 / 历史 / 外观

- 用户入口：右键胶囊（或托盘）→「设置…」「历史记录…」。设置写进 `config.json` 的 UI 字段：
  `hotkeyAsk`、`hotkeySend`、`theme`、`accent`、`capsuleText`、`panelFontSize`、`historyMax`。
  **HUD 直接读 `config.json`**（`Read-UiConfig`）；宿主 `lib/config.js` 不认识这些字段（无影响）。
  `Save-UiConfig` 是读旧对象→改字段→写回，**会保留 askSession/askPrompt 等宿主字段**，别改成整文件覆盖。
- 热键：`ConvertTo-HotkeySpec` 解析 `"Alt+S"` → `Register-Hotkeys` 注册 0xB001（主键）/ 0xB002（发送）；
  日志 `RegisterHotKey <label> = True/False`。改热键后先 `Unregister-Hotkeys` 再注册，立即生效。
  **不要再写死 "Alt+S"/"Alt+Shift+S" 文案**，统一用 `$script:hotkeyAskLabel` / `$script:hotkeySendLabel`。
  默认热键被占用时（日志 False）用设置窗口换一个。
- 外观：`Get-UiPalette` → `Apply-Appearance` 改胶囊、回答面板、右键菜单（主题/强调色/胶囊文字/面板字号）。
  主题只覆盖这三处；设置/历史窗口保持浅色。`Apply-Appearance` 会重置 `$script:flatButtonStyle` 并重建右键菜单。
  `Get-PanelWidthForText` 用 `$script:ui.panelFontSize` 量宽（不要写死 13）。
- 历史：`Add-HistoryEntry` 在 `On-PollTick` 收到答案时调用（用 `$script:lastAskShots`/`$script:lastAskTitle`，
  这两个在 `Invoke-ShotAsk` 单张 / `Send-Batch` 里设置）。`history.json` 结构 `{v:1, items:[{at,title,text,images}]}`；
  截图副本在 `history\<stamp>-N.png`；超过 `historyMax` 丢最旧并删副本。
  `Show-HistoryWindow` 支持复制答案、打开截图、清空历史（MessageBox 确认）。
- 新自检：`-SelfTestSettings`（会模拟改值并点「保存并应用」→ 改临时 DataDir 的 config.json）、`-SelfTestHistory`。
  自检截图用 `Render-WindowToPng`；带 Margin 的窗口截图会贴着内容边界（右边看不到留白），屏幕上正常。

## 11. 清除缓存（0.7.1）

- 入口：右键胶囊 →「清除缓存…」、托盘菜单、设置窗口的「清除缓存…」按钮 → `Invoke-ClearCacheInteractive`。
- 清理范围（`Invoke-ClearCache`）：`history.json` + `history\*`、`_ask*.png`（`_ask.png`、`_ask-batch-*.png`、旧版 `_ask_YYYYMMDD_HHMM.png`）、
  `$script:batch` 内存列表、`ask.request` / `ask.text` / `answer-path` / `shot-state.json`。
  **不能动**：`config.json`、`ask.target`、日志、`hud.json`、`sessions.json`。
- 守卫：`$script:pickBusy`（框选/截图进行中）或 `$script:askingSince -ne MinValue`（等答案中）时拒绝清理。
- 清完更新 `Update-MenuState`；若历史窗口开着会被关掉（避免显示已删数据）。返回的 `@{ok;message;history;files;bytes}` 用来提示。
- `Get-CacheSummary` 给确认框算数量/体积（`Format-SizeText`）。自检：`-SelfTestClearCache`（造缓存 → 清 → 校验归零/文件消失）。
- 0.7.2 修正：截图 glob 从 `_ask.png` + `_ask-batch-*.png` 扩为 **`_ask*.png`**，旧版命名 `_ask_20261203_*.png` 的遗留截图也会清掉。

## 12. DSH 0.4 兼容（0.8.0，2026-12-31）

- `engines.dsh: ^0.4.0-rc.2`，实测 0.4.0-rc.2；0.3.x 留在 0.7.2。
- `workspace.json` 升到 v3：`workspaces` 记录的 `path` 没了，改为 `defaultEnvironmentId` + `tables.environments`。
  当前 `readWorkspaceInfo` 只用 `title` / `sessionIds` / `global.archivedSessionIds`，v3 都在，正常。
  `byPath` 在 v3 下为空是**期望行为**（0.4 明确成员归属不再取决于目录）——不要用 environments 反推 byPath 补回去。
- 投影缓存 `storages\session_projcache\sessions\*.json` 路径和字段（`record.rows.title` / `sessionListMetadata.lastPromptAt`）未变；会话列表 9 段、标题正常。
- 0.4 下 `sessionController.resolveAgent` 仍可用（返回 `{agent}` / `{error}`）；`agents.get` 找不到时走它。日志 `source=sessionController.resolveAgent` 是正常路径。
- HTTP 路由：`webServer` 默认 `auth:'required'`（0.2.2-rc.2 起就这样），未登录访问 `/dsh-shot-ask/*` 会 401。它们只是可选调试入口，HUD 与核心链路不走 HTTP。
- 升级后验证（2026-12-31）：`v0.8.0 apply` → `sessions dump: 9 段` → 投递成功 → `shot_answer: 已提交 2 字` → `shot-answer.txt` = `42`。
