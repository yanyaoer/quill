# OpenLess for macOS

**纯 Swift 菜单栏听写应用**，不依赖 Tauri/Rust、不需要 launchd/sudo。它在 macOS 上监听一个全局「长按」修饰键：

1. 按住快捷键开始录音（屏幕底部胶囊浮窗显示波形 + 实时识别文本）；
2. 松开快捷键停止录音；
3. 使用 Apple SpeechAnalyzer / SpeechTranscriber 识别音频；
4. 把文本写入剪贴板并模拟 `Cmd+V` 粘贴到当前光标位置。

**两种模式：**

| 操作 | 行为 |
|------|------|
| 长按右 Cmd | zh-CN 识别 → 直接粘贴原文 |
| 长按右 Cmd + Shift | zh-CN 识别 → 走 backend 处理 → 粘贴处理结果 |

**四种可选 backend（+Shift 模式下生效，菜单栏切换）：**

| Backend | 延迟 | 质量 | 网络 |
|---------|------|------|------|
| Apple 翻译（默认） | ~50–200 ms | 中规中矩 | 完全离线 |
| Gemini API | ~1–2 s | 高 | 需联网 |
| 任意 shell 命令 | 取决于命令 | 取决于命令 | 取决于命令 |
| 不处理 | — | — | — |

## 系统要求

- macOS 26.0+
- Xcode / Swift toolchain（本机 `swift build`）
- 权限：麦克风、语音识别、辅助功能（菜单栏状态行会提示缺哪个，授权后自动就绪）
- 首次使用某个识别语言时需要联网，等待 macOS 下载 Apple SpeechAnalyzer 语言资源

## 构建与安装

```bash
./scripts/build-app.sh
ditto dist/OpenLess.app /Applications/OpenLess.app
open /Applications/OpenLess.app
```

首次打开后：

1. 按提示授予「麦克风」「语音识别」权限（系统自动弹窗）；
2. 到 系统设置 → 隐私与安全性 → 辅助功能 勾选 OpenLess（菜单栏状态行会提示，授权后自动就绪，无需重启应用）；
3. 菜单栏 → 勾选「登录时启动」（`SMAppService`，系统设置 → 通用 → 登录项 可见）。

### 签名与授权稳定性（重要）

ad-hoc 签名（默认）没有稳定身份，**每次重新构建后**：辅助功能授权失效需重新勾选；Keychain 里的 Gemini key 因 ACL 绑定旧签名而读不出（弹密码确认框，拒绝则静默降级为贴原文）。一次性创建自签代码签名证书即可两者全免：

钥匙串访问 → 证书助理 → 创建证书 → 名称 `OpenLess Dev`、类型「代码签名」→ 存入登录钥匙串，之后固定用：

```bash
CODESIGN_ID="OpenLess Dev" ./scripts/build-app.sh
```

授权即可跨构建保持（bundle id、安装路径、签名身份三者不变即可）。

### 崩溃不自动重启

登录项没有 launchd `KeepAlive` 的语义：应用异常退出后不会被自动拉起，需手动重开或下次登录时自动启动。这是 menubar 工具的常规行为。

## 配置

常用配置在菜单栏直接切换：**触发键**（6 种修饰键）、**+Shift 处理** backend、**Gemini API Key**（存 Keychain）、**登录时启动**。

自由文本配置走 `defaults write`（改完即生效，无需重启）：

```bash
defaults write com.openless.cli locale zh-CN           # 识别语言（兼翻译源语言）
defaults write com.openless.cli translateTarget en-US  # Apple 翻译目标语言
defaults write com.openless.cli geminiModel gemini-3.5-flash
defaults write com.openless.cli geminiThinking -int 0  # 0=minimal, -1=dynamic, N=token 预算
defaults write com.openless.cli geminiPrompt 'Translate ... $1'   # $1 = 识别文本
defaults write com.openless.cli postExecCommand "agy -p 'polish: \$1'"  # $1 务必用单引号包裹
```

支持的触发键：`right-command`（默认）/ `left-command` / `right-option` / `left-option` / `right-control` / `left-control`。

### Backend 说明

- **Apple 翻译**：全端侧，不走网络。源语言取 `locale`，目标取 `translateTarget`。首次使用某语言对需在 系统设置 → 通用 → 语言与地区 → 翻译语言 中添加，未安装时报错并粘贴原文。
- **Gemini API**：key 存 Keychain（菜单栏 → 设置 Gemini API Key…），经 `x-goog-api-key` 请求头发送，不落日志。模型/提示词/thinking 预算见上方 defaults。
- **shell 命令**：`postExecCommand` 中 `$1` 替换为识别文本（单引号已转义，**模板里请用单引号包裹 `$1`**）；命令 stdout 取代识别文本被粘贴；exit≠0 或输出为空时回退原文；60s 超时，SIGTERM 2s 后 SIGKILL 兜底。子进程走 `/bin/zsh -l -c`，`.zprofile` 等的 PATH 可用。

## 调试（裸二进制）

```bash
swift build
.build/debug/openless-cli --once /path/to/test.wav --locale zh-CN   # 文件识别后退出；预热权限与语言资源
.build/debug/openless-cli                                           # 终端前台运行（日志直接可见）
.build/debug/openless-cli --help
```

裸二进制与 .app 共用同一 bundle id（`com.openless.cli`，经 linker `-sectcreate` 嵌入 Info.plist），因此 `defaults` 配置两种形态通用；但 TCC 权限（麦克风/辅助功能）按可执行路径/签名分别记账，终端调试时权限可能归属终端应用。

## ASR 语言资源说明

OpenLess 使用 Apple 官方 `SpeechAnalyzer` / `SpeechTranscriber`，**不需要自带 ASR 模型**。每种语言首次使用时 macOS 会自动下载语音资源（日志 `[asr] 正在安装/更新 SpeechAnalyzer 语言资源`），完成后可离线识别。可用 `--once` 提前触发下载。

## 从旧版（launchd CLI）迁移

旧版以 LaunchAgent + `/usr/local/bin` 二进制方式安装，请清理：

```bash
launchctl unload ~/Library/LaunchAgents/com.openless.cli.plist 2>/dev/null
rm -f ~/Library/LaunchAgents/com.openless.cli.plist
sudo rm -f /usr/local/bin/openless-cli
```

然后到 系统设置 → 隐私与安全性 → 辅助功能 移除旧的 `openless-cli` 条目，按上文安装 OpenLess.app 并重新授权（.app 是新的 TCC 身份，麦克风/语音识别会自动重新弹窗）。旧版 `GEMINI_API_KEY` 环境变量/`--gemini-key` 参数改为菜单栏写入 Keychain。
