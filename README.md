<p align="center">
  <img src="docs/images/icon.png" width="96" alt="cc-bar icon">
</p>

<h1 align="center">cc-bar</h1>

<p align="center">
  轻量的 macOS 菜单栏 / Windows 悬浮球工具：实时查看 <b>Claude Code / Codex / Antigravity</b> 的额度与成本，并支持<b>多账号一键切换</b>。<br>
  <sub>A lightweight macOS menu bar app and Windows floating widget that shows live quotas (5-hour / weekly / reset time), token cost, and one-click account switching for Claude Code, Codex and Antigravity.</sub>
</p>

<p align="center">
  <img src="docs/images/claude-light.png" width="300" alt="Claude">
  <img src="docs/images/codex-light.png" width="300" alt="Codex">
  <img src="docs/images/antigravity-dark.png" width="300" alt="Antigravity">
</p>

<sub>截图使用演示数据（`scripts/snapshots.sh` 生成）。</sub>

## 功能

- **实时额度**：每个 AI 分开显示 5 小时额度、每周额度（以及 Opus 周额度、代码审查额度、Antigravity 模型组额度等），已用百分比、多久后重置、具体重置时间。
- **节奏线**：进度条上的竖线表示「匀速消耗时此刻应处的位置」，一眼看出是否用得太快。
- **成本估算**：扫描本地会话日志，按 API 价格折算今天 / 近 7 天 / 近 30 天花费、30 天每日柱状图（悬停查看当天明细）、累计金额与总 token 数、各模型占比。
- **多账号**：
  - CLI 当前登录的账号会被**自动保存**；
  - 添加新账号**不需要先退出**旧账号——点「添加账号」，在弹出的终端里完成官方登录即可。登录在独立的临时目录里进行，CLI 当前的账号完全不受影响（Antigravity 支持直接用 Google 账号登录，或从 Antigravity Tools 导入）；
  - 之后在菜单里**一键切换**，其它账号的额度也能同时看到，方便挑一个还有余量的号；
  - 某个账号的登录失效了（例如在 CLI 里 logout 过），会标出「登录已失效」，点「重新登录」即可恢复，原来的备注名保留。
- **Codex 工作区**：同一个 ChatGPT 账号如果同时有个人 Plus 和 Business（Team）/ Enterprise 工作区，各工作区的额度会分开显示，一键切换，不需要重新登录；当前额度用完时会提示切换到还有余量的账号或工作区。
- **菜单栏图标**：每个 AI 两条小横条（上：5 小时，下：本周），可选显示百分比；可设为自动（显示用量最高的）、全部或指定某个 AI。
- **额度提醒**：用量超过 80% / 95%、以及高用量窗口重置时发送系统通知。
- **轻量**：原生 Swift（AppKit + SwiftUI），无第三方依赖，App 约 1.6 MB（通用包 2.9 MB），空闲时内存约 20 MB；成本统计增量扫描，日常刷新只读新增的日志。

## 支持的服务

| | 额度来源 | 账号凭据位置 | 成本统计 |
|---|---|---|---|
| **Claude Code** | `api.anthropic.com/api/oauth/usage`（5 小时 / 本周 / Opus·Sonnet 周 / 额外用量） | 钥匙串 `Claude Code-credentials` + `~/.claude.json` | `~/.claude/projects/**/*.jsonl` |
| **Codex** | `chatgpt.com/backend-api/wham/usage`（5 小时 / 本周 / 代码审查 / Credits，按工作区分别查询） | `~/.codex/auth.json` | `~/.codex/sessions/**/*.jsonl(.zst)` |
| **Antigravity** | 当前账号：直接取 `agy -p /usage`（与 agy 里看到的一致：Gemini 模型组与 Claude / GPT 模型组各自的 5 小时 / 本周，缓存 4 分钟）；其它账号：cloudcode-pa `retrieveUserQuotaSummary` + `fetchAvailableModels`，Gemini 只能拿到当前最紧张的那个窗口 | 钥匙串 `gemini` / `antigravity`（agy CLI） | 暂不支持（本地无 token 日志） |

## Windows 版

Windows 上没有顶部菜单栏，所以换成了**托盘图标 + 圆形悬浮球**：

- 悬浮球就是 cc-bar 的 logo，三条彩色进度条分别是 Claude / Codex / Antigravity 当前账号的实时用量（取 5 小时与本周中较高者），默认置顶、可随意拖动，位置会记住。
- 点一下悬浮球，面板从它下方展开（下方放不下时向上展开）；内容与 macOS 版一致：额度、节奏线、重置时间、其它账号与工作区、成本估算、添加 / 切换 / 管理账号。
- 在悬浮球上**右键**：置顶显示 / 隐藏悬浮球 / 立即刷新 / 设置 / 退出。隐藏后可以从右下角托盘图标重新显示，托盘图标同样能打开面板。
- 轻量：单个 exe 约 2 MB，无需安装。面板用系统自带的 WebView2 渲染，只在打开时创建、关闭 2 分钟后释放，平时常驻的只有一个约 30 MB 的进程。

**安装**：从 [Releases](https://github.com/snozzz/cc-bar/releases) 下载 `cc-bar-vX.Y.Z-windows-x64.exe`，双击运行即可，无需安装（需要 Windows 10/11，WebView2 运行时一般已自带；首次运行如出现 SmartScreen 提示，点「更多信息 → 仍要运行」）。设置里可以打开「开机自动启动」。

与 macOS 版的差异：

| | Windows 上的位置 |
|---|---|
| Claude Code 凭据 | `%USERPROFILE%\.claude\.credentials.json`（或 `CLAUDE_CONFIG_DIR`） |
| Codex 凭据 | `%USERPROFILE%\.codex\auth.json`（或 `CODEX_HOME`） |
| agy 凭据 | Windows 凭据管理器 `gemini:antigravity` |
| cc-bar 数据 | `%APPDATA%\cc-bar`（账号凭据用 DPAPI 加密），缓存与日志在 `%LOCALAPPDATA%\cc-bar` |

- 网络请求走 WinINet，自动使用系统代理 / PAC 设置。
- 目前只读取 Windows 本机安装的 CLI；在 WSL 里运行的 Claude Code / Codex 暂不支持。
- 自行构建：`cd windows && cargo build --release`（MSVC 工具链，WebView2 加载器静态链接进 exe）。

## 安装（macOS）

需要 macOS 14+、Xcode 16 / Swift 6 工具链。

```bash
git clone https://github.com/snozzz/cc-bar.git
cd cc-bar
INSTALL=1 scripts/build-app.sh     # 构建并安装到 /Applications，随后自动启动
```

- 只构建不安装：`scripts/build-app.sh`，产物在 `build/cc-bar.app`
- 通用包（arm64 + x86_64）：`UNIVERSAL=1 scripts/build-app.sh`
- 也可以在 [Releases](https://github.com/snozzz/cc-bar/releases) 下载 `cc-bar-vX.Y.Z-macos.dmg`，打开后把 cc-bar 拖进「应用程序」。App 为 ad-hoc 签名，首次打开请右键 → 打开；如仍被拦截，执行 `xattr -dr com.apple.quarantine /Applications/cc-bar.app` 或在「系统设置 → 隐私与安全性」中允许。

启动后在设置里可打开「开机自动启动」。

**打开后看不到图标？** 菜单栏图标太多时，macOS 会把放不下的图标直接藏到刘海后面（前台 App 菜单很长时也会挤掉）。这时 cc-bar 会在启动时直接弹出窗口，可以在窗口里一键「改用紧凑图标」；也可以按住 ⌘ 把不常用的菜单栏图标拖走。任何时候在启动台 / 访达里再次打开 cc-bar，都会显示这个窗口。

## 多账号是怎么工作的

1. 每次刷新时，cc-bar 读取 CLI 当前的登录凭据，识别账号身份（Claude 用 profile 接口，Codex 用 id_token，Antigravity 用邮箱），保存或更新到 cc-bar 的账号库。
2. **添加账号**：在终端里用一个**临时的独立配置目录**运行官方登录命令（Claude：`CLAUDE_CONFIG_DIR` + `CLAUDE_SECURESTORAGE_CONFIG_DIR`；Codex：`CODEX_HOME`），登录完成后 cc-bar 读取并保存新账号，然后删除临时目录和临时钥匙串项。CLI 当前的登录不会被改动。
3. **切换账号**：先把当前账号的最新凭据（CLI 可能刚刷新过 token）存回账号库，确认目标账号的登录仍然有效，再把它的凭据写回 CLI 的位置。之后**新开**的 CLI 会话即使用新账号；已经在运行的会话需要重启。
4. 非当前账号的 token 过期时，cc-bar 会自动刷新并保存，所以长时间不用的账号也能正常查看额度、随时切换。
5. **正在运行的会话**：切换只影响之后新开的会话。agy 的旧会话每小时刷新 token 时会把它自己的登录写回钥匙串，cc-bar 会在 30 秒内发现「登录被改回了切换前的账号」并恢复为你选定的账号，同时提醒你重启这些会话。在 agy 里重新登录（全新的 token）或用其它工具切到别的账号，cc-bar 都会当作你的主动选择，不做干预。

### Codex 的工作区（个人 Plus + Business 等）

同一个 ChatGPT 登录可以属于多个工作区，**每个工作区的额度是独立的**，Codex 只使用当前选中的那个工作区（`auth.json` 里的 `tokens.account_id`），**用完了也不会自动改用另一个工作区**。

- cc-bar 会列出该登录可访问的所有工作区（`/backend-api/wham/accounts/check`），分别显示额度。
- 切换工作区与 Codex 官方的实现一致：用当前 access token 换取目标工作区的 access token（`/backend-api/accounts/switch-workspace-token`），写入 `tokens.account_id`，refresh token 保持不变，所以不需要重新登录，也不会影响登录本身。新开的 Codex 会话即使用新工作区。
- 需要 SSO 单独登录的企业工作区无法直接切换，会标注出来。
- 注意：不同工作区可用的模型可能不同（管理员可以限制）；切换后如果 Codex 报 `model_not_in_accessible_catalog`，换一个模型即可。

### 关于 logout

Claude Code 和 Codex 的 logout 都会**在服务端吊销**当前的登录（Claude Code 的 `/logout`、`claude auth logout`；Codex 的 `codex logout`。另外 `codex login` 在登录前也会先吊销当前账号）。被吊销后，cc-bar 保存的同一份凭据也就失效了——这是 CLI 的行为，任何「保存凭据再写回」的切换工具都绕不开。

- **推荐**：换号用 cc-bar 的「切换」；添加新账号用 cc-bar 的「添加账号」（独立目录登录，不会吊销当前账号）。Claude Code 里直接 `/login` 换号也不会吊销旧账号。
- **万一 logout 了**：只影响被 logout 的那一个账号，其它账号照常可用。cc-bar 会把它标为「登录已失效」，点「重新登录」登录同一个账号即可，原条目（备注名等）会自动更新。CLI 处于未登录状态时，也可以直接在 cc-bar 里切换到任意已保存的账号，相当于免浏览器登录。

## 成本是怎么算的

- 只读取本机日志，统计的是**这台电脑上所有账号**的用量合计（日志不区分账号）。
- Claude：按 `message.id + requestId` 去重，区分输入 / 输出 / 缓存读 / 5 分钟与 1 小时缓存写。
- Codex：使用 `token_count` 事件的累计值做差分，模型取自 `turn_context`；已被 Codex 压缩的历史会话（`.jsonl.zst`）需要安装 `zstd`（`brew install zstd`）。
- 价格：内置一份价格表兜底，并每天从 [LiteLLM](https://github.com/BerriAI/litellm) 的公开价格表更新。金额是「如果按 API 计费大概要花多少」，不是订阅的实际扣费。
- CLI 会定期清理旧日志，cc-bar 的缓存会保留已统计的结果，所以「累计」不会因此变少。设置里可以「重新统计」。

## 隐私与安全

- 所有数据只在本机处理；网络请求只发往各服务的官方接口，以及读取 LiteLLM 价格表（GitHub raw）。
- 账号凭据以 AES-GCM 加密保存在 `~/Library/Application Support/cc-bar/secrets/`，主密钥存放在钥匙串 `cc-bar.master`。
- 读写 Claude / agy 的钥匙串项时通过系统自带的 `/usr/bin/security`，与这些 CLI 自身的方式一致，因此不会弹出钥匙串授权对话框。
- 仓库中不包含任何第三方 OAuth 客户端密钥：刷新 Antigravity token 所需的客户端信息在运行时从本机已安装的 Antigravity（agy / Antigravity Tools / Antigravity.app）中读取。

## 调试

```bash
swift run CCBar --probe   # 在终端打印各服务当前账号的额度
swift run CCBar --cost    # 打印本地日志统计出的成本
scripts/snapshots.sh      # 用演示数据离屏渲染界面截图到 docs/images
swift test                # 单元测试（CCBAR_LIVE_TESTS=1 运行依赖本机环境的测试）
```

## 项目结构

```
Sources/CCBarCore/        纯逻辑，不依赖 UI
  Providers/              Claude / Codex / Antigravity 额度与凭据适配
  Accounts/               账号库、切换、Google OAuth 登录
  Cost/                   增量日志扫描、价格表
  Support/                钥匙串、HTTP、进程、加密等工具
Sources/CCBar/            菜单栏 App（AppKit 状态栏 + SwiftUI 面板）
windows/                  Windows 版（Rust：Win32 悬浮球与托盘 + WebView2 面板）
scripts/                  打包、截图、图标脚本
```

## 致谢

灵感与思路参考了 [CodexBar](https://github.com/steipete/CodexBar)。本项目为独立实现，与 Anthropic、OpenAI、Google 无关。

## License

[MIT](LICENSE)
