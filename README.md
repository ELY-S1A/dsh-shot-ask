# dsh-shot-ask · 截图提问

按 **Alt+S**（或点桌面右下角的胶囊）→ 框选屏幕任意区域 → 截图自动发给你指定的 DSH 会话 →
答案显示在**置顶浮窗**里（贴屏幕右缘，宽度随答案长短自适应）。全程不用切回 DSH 主窗口。

0.5.x 起本包全部为独立实现（clean-room）：宿主半区（`lib/*`）与桌面半区（`assets/shot-hud.ps1`、`assets/shot-full.ps1`）均按行为规格从零重写，不含上游源码；早期版本（≤0.4.6）曾基于 [dsh-pet](https://github.com/HeiBai-king/dsh-pet)（MIT）改造。

---

## 最重要的一件事：先选会话

插件**刻意不猜**你要发给哪段对话。首次使用必须先指定一次：

> **右键胶囊 →「选择会话…」→ 点一段会话**（点一下即生效，会记住）

没选过就按 Alt+S，面板会明确告诉你「还没选会话」，**不会**偷偷把截图塞进你最近在写的那段对话。
（想恢复"自动发最新会话"的老行为，在 `config.json` 里写 `"autoPickNewest": true`，但请先读下面的"注意"。）

---

## 它长什么样、怎么用

1. 桌面右下角出现一个白色胶囊：`⌗ 截图提问  Alt+S`
2. **Alt+S**（或左键点胶囊）→ 屏幕冻结变暗，拖框选一块；松手确认，`Esc`/右键取消
3. 截图立刻发给会话，右缘弹出置顶面板，先显示「正在思考…」，答案到了直接显示
4. 面板可拖动标题栏挪位置（会记住）、可「复制」、可 ✕ 收起
5. **右键胶囊**：单张/多张模式 / 发送本批 / 取消本批 / 选择会话… / 重置位置 / **设置…** / **历史记录…** / **清除缓存…** / 收起胶囊
6. **收起 ≠ 退出**：收起只是隐藏，`Alt+S` 仍然可用；双击托盘图标把胶囊叫回来；托盘右键也有设置、历史与退出

---

## 0.6.0：答案回传改用 `shot_answer` 工具

之前是提示词要求目标会话的模型**自己**把答案覆写进 `shot-answer.txt`（要目标会话有 write 工具、沙箱允许写、模型还照做）。
0.6.0 起，插件在宿主里注册了一个 `shot_answer` 工具：提示词改成「回答完调用 `shot_answer(text=答案原文)`」，
由宿主自己把 `text` 写进 `shot-answer.txt`，不再依赖目标会话的 write 工具与写文件权限。

- 启动日志：`shot-host.log` 出现 `shot_answer 工具已注册（tools.register）`
- 回传日志：`shot-host.log` 出现 `shot_answer: 已提交 N 字 -> <路径>`
- 兜底：如果 `shot_answer` 不可用（tools 服务没就绪或被 preset 限制），提示词里仍保留旧的「把答案原文覆盖写进：<路径>」
- 面板、HUD、`ask.request` 协议都没变，只是回传方式变了

---

## 0.7.0：设置窗口 / 可配置热键 / 历史记录 / 外观

- **设置…**（右键胶囊或托盘）：在这里改两张全局热键、主题（浅色/深色）、强调色、胶囊文字、面板字号、历史保留条数；
  点「保存并应用」后立即生效（热键会重新注册，外观立即刷新），不用重启。
- **历史记录…**（右键胶囊、托盘，或设置窗口里）：最近 N 条答案原文 + 截图副本；可复制答案、打开截图、清空历史。
  每次成功收到答案自动记一条；历史文件是 `history.json`，截图副本在 `history\` 目录。
- 热键默认仍是 `Alt+S` / `Alt+Shift+S`，可在设置里改成如 `Ctrl+Alt+Q`、`F9`（需至少一个修饰键，F1–F24 除外）。
- 主题目前作用于**胶囊、回答面板、右键菜单**；设置/历史窗口保持系统浅色。
- 这些 UI 字段存储在 `%USERPROFILE%\.dsh\shot-ask\config.json`，HUD 直接读它；其它字段（会话、askPrompt 等）仍由宿主在插件加载时读。

---

## 0.7.1：清除缓存

右键胶囊 →「清除缓存…」（托盘、设置窗口里也有）→ 确认后清掉：

- 历史记录：`history.json` + `history\` 下的截图副本
- 截图缓存：`_ask*.png`（`_ask.png`、`_ask-batch-*.png`，也包含旧版留下的 `_ask_YYYYMMDD_HHMM.png`；覆盖所有没发走/遗留的截图）
- 当前多张列表（内存里待发送的那几张）
- 临时状态：`ask.request` / `ask.text` / `answer-path` / `shot-state.json`

不会动：`config.json`（设置）、`ask.target`（已选会话）、日志、窗口位置。
正在等回答或正在框选时会拒绝清理，等答案回来 / 取消后再清；清完会显示删了多少文件、释放多少空间。

---

## 0.8.0：适配 DSH 0.4.0-rc.2

- `engines.dsh` 从 `^0.3.0-rc.2` 提到 **`^0.4.0-rc.2`**；0.3.x 用户请继续用 0.7.2（0.8.0 不伪装兼容 0.3）。
- 0.4.0-rc.2 实机验证通过：host 正常 apply、`sessions.json` 正常（9 段）、
  `sessionController.resolveAgent` → `agent.followup` 正常、`shot_answer` 工具正常注册并被模型调用、答案成功写回。
- 0.4 的 `workspace.json` 是 v3（`workspaces` 记录不再有 `path`，改为 `defaultEnvironmentId` + `environments` 表）：
  我们的读法只用 `title` / `sessionIds` / `global.archivedSessionIds`，这三个字段 v3 都在，会话→工作区名正常；
  `byPath` 兜底在 v3 下为空（DSH 也已规定成员归属不再取决于目录，这正是期望行为）。
- 投影缓存 `storages\session_projcache\sessions\*.json` 的路径与字段（`record.rows.title` / `sessionListMetadata.lastPromptAt`）未变，标题与"空会话"过滤正常。
- `webServer` 路由的默认鉴权是 `required`（0.4 前已如此）：未登录访问 `/dsh-shot-ask/*` 会 401。
  这些路由只是可选的调试入口（HUD 不走 HTTP），核心链路是 `ask.request` 文件总线，不受影响。

---

## 前置条件（缺一不可）

| 项 | 要求 |
|---|---|
| 系统 | **Windows 10/11**（`package.json` 里 `os: ["win32"]`） |
| DSH | 带 Web UI 的桌面版，**验证过 0.4.0-rc.2**（`engines.dsh: ^0.4.0-rc.2`）；0.3.0-rc.2 ~ rc.5 请用 0.7.2 |
| PowerShell | **5.1**（系统自带；脚本用了 WPF，pwsh 7 不行） |
| 目标会话的模型 | 必须**支持图片输入**（配置里该模型要有 `input: [text, image]`），且 agent 能调 `read_image`（0.6.0+ 答案由 `shot_answer` 工具回传，不再要求目标会话有写文件工具） |

---

## 安装

### 方式一：让 DSH 里的 agent 装（推荐）

把 zip 解压到任意目录，然后对 DSH 说：

```
把 <解压目录> 这个插件包装进我的 desktop profile，然后告诉我什么时候需要重启
```

agent 会调用 `plugin_manager install_bundle file:<解压目录>`，步骤见 `AGENTS.md`。

### 方式二：自己跑脚本

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\install.ps1
```

脚本会：在当前 profile 的 `node_modules` 里建目录联接、往 `package.json` 的依赖与
`dsh.profile.bundles` 里各加一条（改之前自动备份 `package.json`，不写 BOM）。

### 装完必须重启 DSH

bundle 只在启动时加载。重启后右下角出现胶囊即成功。

### 自查三件事

1. 右下角有胶囊，托盘里有图标
2. `%USERPROFILE%\.dsh\shot-ask\shot-hud.log` 里有 `RegisterHotKey Alt+S = True`
3. 右键胶囊 →「选择会话…」能列出你的会话（关得掉：点「取消」或按 Esc）

---

## 配置（可选）

`%USERPROFILE%\.dsh\shot-ask\config.json`（不存在就是全默认）

| 键 | 默认 | 干什么 |
|---|---|---|
| `askSession` | 空 | 固定发往哪段会话（会话 id）。**建议首次就配这个** |
| `autoPickNewest` | **false** | 没选会话时是否自动发往"最近活跃会话"。默认关＝安全失败 |
| `askPrompt` | 空 | 回答口径。留空用内置：「看图答题 / 看图排错」通用那句 |
| `pickWorkspaces` | `[]` | 选择框里只列这几个工作区，留空 = 全部 |
| `trustedHosts` | `[]` | DSH 部署在非回环地址时才要填 |
| `hotkeyAsk` | `Alt+S` | 截图提问主热键（设置窗口里改） |
| `hotkeySend` | `Alt+Shift+S` | 「发送本批」热键 |
| `theme` | `light` | 外观主题：`light` / `dark`（胶囊、面板、右键菜单） |
| `accent` | `#0F6CBD` | 强调色（#RRGGBB） |
| `capsuleText` | `截图提问` | 胶囊上显示的文字（≤16 字） |
| `panelFontSize` | `13` | 回答面板正文字号（11–18） |
| `historyMax` | `30` | 历史记录最多保留条数（5–100） |

环境变量同名覆盖：`DSHW_SHOT_ASK_SESSION` / `DSHW_SHOT_AUTO_PICK_NEWEST` / `DSHW_SHOT_ASK_PROMPT` / `DSHW_SHOT_PICK_WORKSPACES`。
UI 字段（hotkey*/theme/accent/capsuleText/panelFontSize/historyMax）没有环境变量，建议用「设置…」改。

`%USERPROFILE%\.dsh\shot-ask\hud.json` 记胶囊与面板的位置，删掉即复位。

---

## 注意 / 已知限制

- **会截整屏**：每次按热键冻一帧整个虚拟屏，写到 `%USERPROFILE%\.dsh\shot-ask\_ask.png`（下一张覆盖）。
- **截图会进那段会话的历史**：它会变成一条用户消息（含图片），占用该会话的上下文与额度。
  建议**专门开一段会话**给截图提问用。
- **答案回传**：0.6.0+ 由模型调用 `shot_answer` 工具提交，宿主写入目标会话 cwd 下的 `shot-answer.txt`；
  工具不可用时退回「模型自己写该文件」。模型既不调工具也不写文件 → 面板等 3 分钟后提示超时；这也可能在该工作目录留下 `shot-answer.txt`。
- **模型必须能看图**：链路是让 agent `read_image`，不走前端贴图检查，所以模型不支持时**不会弹提示**。
- **热键冲突**：默认 `Alt+S` 可能被别的软件先占；`shot-hud.log` 里 `RegisterHotKey ... = False` 就是没注册上 → 打开「设置…」换一个（保存后会重新注册并显示结果）。
- **拉起 PowerShell 子进程**（`-ExecutionPolicy Bypass`、无签名、WPF）→ 部分杀软/EDR 会拦。
- **依赖 DSH 内部接入点**：`sessionQuery.listSessions`、`agents.get`/`agent.followup`（兜底 `sessionController.resolveAgent`）、
  `@deepseek-ai/dsh-llm` 的 `createUserMessage`。0.4.0 的 webServer 路由默认要求宿主登录（`auth: 'required'`），未登录 401；HTTP 路由只是可选入口，核心链路走文件总线，不依赖它。
- 改代码后必须「重装/同步 + 重启 DSH」才生效。

---

## 排错

| 症状 | 看哪儿 |
|---|---|
| 没有胶囊 | `%USERPROFILE%\.dsh\shot-ask\shot-host.log` 找 `自动起球结果` / `ball-start spawned` |
| Alt+S 没反应 | `shot-hud.log` 找 `RegisterHotKey Alt+S = True/False` |
| 提示「还没选会话」 | 正常的安全默认。右键胶囊 →「选择会话…」选一段 |
| 选择框点了没反应 / 关不掉 | 已修；日志应有 `session picker shown (items=N)` 与 `picker closed` |
| 框选后没发出去 | `shot-host.log` 的 `ask.request seen` 与 `ask.request result ok=...` |
| 面板一直「正在思考…」 | `shot-host.log` 有没有 `ask diag: 拿到 agent` 和 `shot_answer: 已提交`；没有提交就看目标会话里模型有没有调 `shot_answer` 工具（apply 日志有没有 `shot_answer 工具已注册`）；3 分钟会自动超时 |

自检开关（改代码时用，不需要 DSH 在跑）：

```powershell
# 冻一帧 → 裁 700×460 → 存 PNG（顺带验证覆盖窗）
powershell -NoProfile -ExecutionPolicy Bypass -File .\assets\shot-hud.ps1 -Log -NoPidFile `
  -DataDir <临时目录> -SelfTestShot out.png -SelfTestOverlay
# 只渲染胶囊 / 回答面板
... -SelfTestPill
... -SelfTestPanel [-SelfTestPanelShort]
# 不碰鼠标跑一遍「截图→投递→面板」，并盯 8 秒看进程活不活
... -SelfTestAsk [-SelfTestAskSecs 30]
# 直接开会话选择框（2 秒后自动关）
... -SelfTestPicker
# 打开设置窗口并渲染截图（会模拟改值并点「保存并应用」→ 会改临时 DataDir 的 config.json）
... -SelfTestSettings
# 打开历史记录窗口并渲染截图（用临时 DataDir 里的 history.json）
... -SelfTestHistory
```

---

## 卸载

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\uninstall.ps1
```

删掉目录联接与 `package.json` 里那两条，**不动** `%USERPROFILE%\.dsh\shot-ask\`。
要连数据一起清：加 `-PurgeData`。卸完也要重启 DSH。

---

## 许可

MIT（见 `LICENSE`，Copyright (c) 2026 dsh-shot-ask contributors）。
外观语言参考 Fluent Design，不含任何微软素材。

---

## 多张模式（0.4.4）

一个问题的多个画面（跨页的题、题目 + 参考答案截图…）可以一次发，模型合起来答。

1. 右键胶囊 →「**多张模式**」（菜单里单张/多张带勾选，选完记住）
2. 按 `Alt+S` 一张张截，每张一个独立文件；面板显示「本批已收 N 张」+ 已选会话
3. 结束并发送，三选一：
   - **右键那个面板**
   - 面板右上角「**发送**」按钮
   - `Alt+Shift+S`
4. 不想要了：框选时按 `Esc`（取消这一张）；或右键胶囊 →「取消本批」

上限 **8 张**（到 8 张自动发送）。单张模式行为完全不变。

实现要点：多张走的还是"一条消息"，只是提示词里按序号列出 N 个图片路径，并要求模型
`read_image` **逐张读完**；答案回传、面板显示、单槽位逻辑都不变。
⚠️ 这条路径扩展了 `ask.request` 协议（带 `shots` 数组），**宿主与桌面端必须一起换、一起重启**——
只换一边会出现"旧宿主把新请求当普通文本、又自己整屏截一张"的错位（问三张只看到最后一张就是这个）。
