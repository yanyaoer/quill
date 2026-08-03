# Quill for macOS

**纯 Swift 菜单栏听写应用**，不依赖 Tauri/Rust。除可选的电池管理后台服务外，不需要 launchd/sudo。它在 macOS 上监听一个全局「长按」修饰键：

1. 按住快捷键开始录音（屏幕底部胶囊浮窗显示波形 + 实时识别文本）；
2. 松开快捷键停止录音（录音中按 `ESC` 取消：丢弃本次录音，不识别、不粘贴）；
3. 使用 Apple SpeechAnalyzer / SpeechTranscriber 识别音频；
4. 把文本写入剪贴板并模拟 `Cmd+V` 粘贴到当前光标位置。

**两种模式**（识别语言由菜单栏「识别语言」切换，默认简体中文）：

| 操作 | 行为 |
|------|------|
| 长按右 Cmd | 识别 → 直接粘贴原文 |
| 长按右 Cmd + Shift | 识别 → 走 backend 处理 → 粘贴处理结果 |

**四种可选 backend（+Shift 模式下生效，菜单栏切换）：**

| Backend | 延迟 | 质量 | 网络 |
|---------|------|------|------|
| Apple 翻译（默认） | ~50–200 ms | 中规中矩 | 完全离线 |
| Gemini API | ~1–2 s | 高 | 需联网 |
| 任意 shell 命令 | 取决于命令 | 取决于命令 | 取决于命令 |
| 不处理 | — | — | — |

**LLM 识别纠错（可选，OpenAI 兼容 API）**：识别完成后把转录文本交给 LLM 做**保守纠错**——只修明显的语音识别错误（中文谐音错字、英文术语被音译成中文如「配森」→「Python」、「杰森」→「JSON」），绝不润色/改写/删减，输入无误则原样返回；中英混杂场景收益最大。菜单栏 → LLM Refinement：启用开关 + 设置窗口（API Base URL / API Key / Model，附 Test 连通性测试；key 存 Keychain，留空兼容 ollama 等本地免鉴权服务）。API Key 填 `$VAR_NAME`（如 `$OPENAI_API_KEY`）表示引用环境变量：Keychain 只存引用，真实 key 从进程环境读取，读不到时退回登录 shell（`zsh -l`）查询一次并缓存——`.app` 形态只有 launchd 环境，shell rc 里 `export` 的变量靠这条兜底生效（Gemini key 同样支持 `$VAR` 引用）。启用后松开触发键，胶囊浮窗显示 `Refining…`，LLM 返回后再注入最终文本；失败/超时自动回退原始识别结果。纠错发生在 +Shift backend 之前，翻译吃到的是纠错后的文本。

**内置启动器（⌘Space 唤起，迁移自 WayLauncher）**：Alfred 式浮动搜索窗，索引 App / 快捷指令 / pass 密码库（含 TOTP），详见下文「启动器」。

**剪贴板历史（⇧⌘V 唤起，参考 Maccy 核心实现）**：后台记录复制过的文本/图片/文件，搜索选中后自动粘贴，详见下文「剪贴板历史」。

## 系统要求

- macOS 26.0+
- Xcode / Swift toolchain（本机 `swift build`）
- 权限：麦克风、语音识别、辅助功能（菜单栏状态行会提示缺哪个，授权后自动就绪）
- 首次使用某个识别语言时需要联网，等待 macOS 下载 Apple SpeechAnalyzer 语言资源

## 构建与安装

```bash
./scripts/build-app.sh
ditto dist/Quill.app /Applications/Quill.app
open /Applications/Quill.app
```

日常迭代一条命令（构建 → 杀旧实例并等其退出 → 替换 → 重启；直接 `killall && open` 会撞 Launch Services 的 -600 竞态）：

```bash
CODESIGN_ID="Quill Dev" ./scripts/build-app.sh --install
```

首次打开后：

1. 按提示授予「麦克风」「语音识别」权限（系统自动弹窗）；
2. 到 系统设置 → 隐私与安全性 → 辅助功能 勾选 Quill（菜单栏状态行会提示，授权后自动就绪，无需重启应用）；
3. 菜单栏 → 勾选「登录时启动」（`SMAppService`，系统设置 → 通用 → 登录项 可见）。
4. 如需充电管理，选择任一充电模式并按提示一次性安装后台服务；以后调整不会再弹管理员密码。
5. 如需 Safari 一级右键菜单，重启 Safari 后到 Safari → 设置 → 扩展，启用「Quill Bili 播放」。

### Safari：右键播放 Bilibili 链接

Quill.app 内置最小权限 Safari Web Extension。启用后，在 Bilibili 或 `b23.tv` 链接上右键会直接显示一级菜单「Bili 播放」。扩展只申请 `contextMenus` 和 `nativeMessaging`，不申请网页读取权限；链接会在扩展与 Quill 两端分别校验，然后由 Quill 以单个参数直接执行以下首个可用文件，不做 shell 命令拼接：

1. `~/mi/dotfiles/macos/bin/bili`
2. `/opt/homebrew/bin/bili`
3. `/usr/local/bin/bili`

Safari 不会自动启用新扩展。使用自签名或 ad-hoc 构建时，还需在 Safari 的「开发」菜单勾选「允许未签名扩展」；该选项可能在 Safari 重启后复位。Apple Development/Developer ID 签名则不需要这一步。

### 签名与授权稳定性（重要）

ad-hoc 签名（默认）没有稳定身份，**每次重新构建后**：辅助功能授权失效需重新勾选；Keychain 里的 Gemini key 因 ACL 绑定旧签名而读不出（弹密码确认框，拒绝则静默降级为贴原文）。一次性创建自签代码签名证书即可两者全免：

钥匙串访问 → 证书助理 → 创建证书 → 名称 `Quill Dev`、类型「代码签名」→ 存入登录钥匙串，之后固定用：

```bash
CODESIGN_ID="Quill Dev" ./scripts/build-app.sh
```

授权即可跨构建保持（bundle id、安装路径、签名身份三者不变即可）。静默电池后台服务也要求稳定签名；出于 IPC 验签安全考虑，ad-hoc 构建不能安装该服务。

### 崩溃不自动重启

登录项没有 launchd `KeepAlive` 的语义：应用异常退出后不会被自动拉起，需手动重开或下次登录时自动启动。这是 menubar 工具的常规行为。

## 配置

常用配置在菜单栏直接切换：**触发键**（6 种修饰键）、**识别语言**（英语 / 简体中文 / 繁体中文 / 日语 / 韩语，默认简体中文，切换后后台预下载语言资源）、**+Shift 处理** backend、**Gemini API Key**（存 Keychain）、**充电管理**、**登录时启动**。

自由文本配置走 `defaults write`（改完即生效，无需重启）：

```bash
defaults write com.yanyao.quill locale zh-CN           # 识别语言（兼翻译源语言；菜单表外的 locale 也可在此设置）
defaults write com.yanyao.quill translateTarget en-US  # Apple 翻译目标语言
defaults write com.yanyao.quill geminiModel gemini-3.5-flash
defaults write com.yanyao.quill geminiThinking -int 0  # 0=minimal, -1=dynamic, N=token 预算
defaults write com.yanyao.quill geminiPrompt 'Translate ... $1'   # $1 = 识别文本
defaults write com.yanyao.quill postExecCommand "agy -p 'polish: \$1'"  # $1 务必用单引号包裹
defaults write com.yanyao.quill llmRefine -bool true   # LLM 识别纠错（等同菜单栏开关）
defaults write com.yanyao.quill llmBaseURL https://api.openai.com/v1
defaults write com.yanyao.quill llmModel gpt-4o-mini
defaults write com.yanyao.quill batteryChargeMode range70To80  # off|hold80|range70To80|custom
defaults write com.yanyao.quill batteryChargeLowerLimit -int 70
defaults write com.yanyao.quill batteryChargeUpperLimit -int 80
```

支持的触发键：`right-command`（默认）/ `left-command` / `right-option` / `left-option` / `right-control` / `left-control`。

## 充电管理

菜单栏「充电管理」内置 AppleSMC 读写，不依赖 `batt`、`battery`、AlDente 或其他外部组件。首次选择充电模式时，Quill 会请求一次管理员权限，安装 root 所有的受限 launchd helper。之后 Quill 每 60 秒通过 XPC 请求 helper 检查电量：低于下限时恢复电源输入并恢复充电，达到上限时停止充电并断开电源输入，让电池放电回到区间内；整个轮询和调整过程不再弹密码。

| 选项 | 行为 |
|------|------|
| 停用 | 停止 Quill 的轮询，并恢复正常充电 |
| 维持电量在 80% | 低于 80% 允许充电，达到 80% 停止充电 |
| 维持在 70–80% | 低于 70% 允许充电，达到 80% 停止充电 |
| 自定义范围… | 输入整数百分比，要求 `10 <= 下限 < 上限 <= 100` |

helper 只接受固定的 `ping` / `maintain` 请求，不执行任意命令；XPC 双方还会校验精确的签名标识、同一签名证书和安装者 UID。实现使用 AppleSMC key：优先 Tahoe/macOS 26 的 `CHTE`，否则回退旧固件的 `CH0B`/`CH0C` 控制充电；使用 `CH0I` 控制电源输入以主动放电；电量读取使用 `BUIC`。如果当前 MacBook 固件不暴露这些 key，或后台服务未安装，菜单会显示错误。断开电源输入等效于逻辑拔掉电源适配器，合盖外接屏场景可能导致系统睡眠。

请避免同时开启 AlDente、Apple 原生充电限制、`batt`、`battery` 等多个充电控制器，防止它们互相覆盖 SMC 状态。Quill 必须保持运行才能维持区间控制；可在菜单栏开启「登录时启动」。

## 启动器

菜单栏「打开启动器」或全局热键 **⌘Space**（默认）唤起 Alfred 式浮动搜索窗：

- **App**：索引 `/Applications`、`~/Applications`、系统应用目录，回车用 `NSWorkspace` 打开；
- **Chrome (debug)**：以 `--remote-debugging-port=9222` 启动 Chrome；
- **快捷指令**：`/usr/bin/shortcuts` 列出/运行，不可用时回退 Shortcuts Events AppleScript（首次触发「自动化」授权弹窗）；
- **pass 密码库**：列出 `~/.password-store`（或 `PASSWORD_STORE_DIR`）条目；选中后只显示字段名（Username / Password / OTP），回车把值复制到剪贴板。`pass`/`gpg`/`fd` 可用时优先调用，缺失时进程内兜底（含 otpauth:// TOTP 生成）。
- **实时计算**：输入 `calc 1+2`，搜索框内联补全 `=3`；支持 `+ - * / % ^`、括号、科学计数法与 `pi/e`。`calc 100 USD to CNY` 会从 Frankfurter 获取最新汇率后内联显示结果；
- **英译中**：输入 `translate what you want to do`，通过 `deeplx.mingming.dev` 返回内联译文。计算/翻译结果均可按回车复制。

**键盘**：输入即过滤；`↓` 进候选（`↑` 落到最后一个）；回车执行/复制；`ESC` 或失焦收起。

**热键**：菜单栏「启动器快捷键」可选 `⌘Space` / `⌥Space` / `⌃Space` / `⇧⌘Space` / 停用（`defaults write com.yanyao.quill launcherHotkey cmd-space` 亦可，改后需重启或经菜单切换一次生效）。热键走系统级注册（Carbon `RegisterEventHotKey`，与 Alfred/Raycast 同机制）——这是唯一能让后台 app 的面板合法接管键盘的通道（macOS 的 cooperative activation 只对「用户按下本进程注册的热键」授予焦点豁免；event tap 吞按键拿不到豁免，面板会显示但无法输入）。因此**若组合已被系统占用则收不到事件**：`⌘Space` 默认绑定 Spotlight 或「选择上一个输入源」，请先到 系统设置 → 键盘 → 键盘快捷键 → 聚焦/输入法 中取消该绑定，或换用未被占用的组合（如 `⌥Space`）。录音持键期间（如按住右 Cmd）敲 Space 不会触发启动器（录音优先）。

**候选索引**缓存于 `~/Library/Caches/Quill/candidates.sqlite`：打开先读缓存，超过 2 小时后台整体刷新（generation 事务，刷新失败沿用上一代）。调试：`.build/debug/quill --dump-candidates` 打印索引后退出。

### Backend 说明

- **Apple 翻译**：全端侧，不走网络。源语言取 `locale`（即「识别语言」），目标取 `translateTarget`。首次使用某语言对需在 系统设置 → 通用 → 语言与地区 → 翻译语言 中添加，未安装时报错并粘贴原文。注意：识别语言选英语而 `translateTarget` 仍为默认 `en-US` 时，en→en 不受支持，+Shift 会回退粘贴原文。
- **Gemini API**：key 存 Keychain（菜单栏 → 设置 Gemini API Key…），经 `x-goog-api-key` 请求头发送，不落日志。模型/提示词/thinking 预算见上方 defaults。
- **shell 命令**：`postExecCommand` 中 `$1` 替换为识别文本（单引号已转义，**模板里请用单引号包裹 `$1`**）；命令 stdout 取代识别文本被粘贴；exit≠0 或输出为空时回退原文；60s 超时，SIGTERM 2s 后 SIGKILL 兜底。子进程走 `/bin/zsh -l -c`，`.zprofile` 等的 PATH 可用。

## 剪贴板历史

全局热键 **⇧⌘V**（或菜单栏「打开剪贴板历史」）唤起与启动器同款的浮动面板：输入即过滤，回车把选中条目写回剪贴板并模拟 `⌘V` 粘贴到当前光标位置。监听机制参考 Maccy：0.5s 轮询 `NSPasteboard.changeCount`（macOS 没有剪贴板变更通知）；另借既有 event tap 监听 `⌘C`/`⌘X` 按键即时触发检查，把捕获延迟压到 ~150ms（右键「拷贝」等非键盘复制仍由轮询兜底）。

- **记录类型**：文本（纯文本，不存 rtf/html，并剥离常见终端控制序列）、图片（tiff 统一转 png 存储）、文件（Finder 复制的路径）。
- **面板快捷键**（均参考 Maccy）：单击或回车即粘贴选中条目；`⌘1`–`⌘9` 直选前 9 条并粘贴（行内有编号提示）；`⌥P` 置顶/取消置顶；`⌥⌫` 删除选中条目；`⌥⌘⌫` 清空未置顶历史（按两次确认，置顶保留）。
- **置顶**：置顶条目始终排列在前，且不占条数配额、不受非文本 TTL 影响；重复复制不掉 pin。
- **隐私**：带 `org.nspasteboard.ConcealedType` / `TransientType` / `AutoGeneratedType` 标记的复制不记录（密码管理器约定，本应用 pass 复制的密码/OTP 同样带此标记）；菜单栏可随时停用。
- **容量控制**（SQLite 库在 `~/Library/Application Support/Quill/clipboard.sqlite`）：
  - 重复复制去重（内容哈希），只更新时间与次数；
  - 条数上限默认 500（`defaults write com.yanyao.quill clipboardMaxItems -int 500`）；
  - **非文本（图片/文件）默认仅保留 7 天**（`defaults write com.yanyao.quill clipboardNonTextTTLDays -int 7`），文本不受限；
  - 单条超过 10 MB 不入库；删除后 `incremental_vacuum` 归还磁盘空间。
- **注意**：⇧⌘V 是系统级热键，启用期间会盖过各 app 内的「粘贴并匹配样式」快捷键；菜单栏「启用剪贴板历史」取消勾选即归还（同时停止记录，已存历史保留）。

## 调试（裸二进制）

```bash
swift build
swift test                                                          # LauncherKit + ClipboardKit 单元测试（匹配/TOTP/索引/pass 解析/剪贴板存储）
.build/debug/quill --once /path/to/test.wav --locale zh-CN   # 文件识别后退出；预热权限与语言资源
.build/debug/quill                                           # 终端前台运行（日志直接可见）
.build/debug/quill --help
```

裸二进制与 .app 共用同一 bundle id（`com.yanyao.quill`，经 linker `-sectcreate` 嵌入 Info.plist），因此 `defaults` 配置两种形态通用；但 TCC 权限（麦克风/辅助功能）按可执行路径/签名分别记账，终端调试时权限可能归属终端应用。

## ASR 语言资源说明

Quill 使用 Apple 官方 `SpeechAnalyzer` / `SpeechTranscriber`，**不需要自带 ASR 模型**。每种语言首次使用时 macOS 会自动下载语音资源（日志 `[asr] 正在安装/更新 SpeechAnalyzer 语言资源`），完成后可离线识别。可用 `--once` 提前触发下载。

## 从 OpenLess / 旧版 launchd CLI 迁移

改名后 Quill 使用新的 bundle id（`com.yanyao.quill`）、Keychain service、缓存目录和数据目录；macOS 会把它视为新应用，首次运行需重新授权麦克风、语音识别和辅助功能。

旧版以 LaunchAgent + `/usr/local/bin` 二进制方式安装，请清理：

```bash
launchctl unload ~/Library/LaunchAgents/com.openless.cli.plist 2>/dev/null
rm -f ~/Library/LaunchAgents/com.openless.cli.plist
sudo rm -f /usr/local/bin/openless-cli
```

然后到 系统设置 → 隐私与安全性 → 辅助功能 移除旧的 `openless-cli` 条目，按上文安装 Quill.app 并重新授权。旧版 `GEMINI_API_KEY` 环境变量/`--gemini-key` 参数改为菜单栏写入 Keychain；旧 Keychain 项不会自动迁移，请在 Quill 菜单中重新设置。
