# OpenLess CLI for macOS

这是一个**纯 Swift CLI 后台进程**，不依赖 Tauri/Rust。它在 macOS 上监听一个全局「长按」修饰键：

1. 按住快捷键开始录音；
2. 松开快捷键停止录音；
3. 使用 Apple SpeechAnalyzer / SpeechTranscriber 识别音频；
4. 默认把文本写入剪贴板并模拟 `Cmd+V` 粘贴到当前光标位置。

**两种模式：**

| 操作 | 行为 |
|------|------|
| 长按右 Cmd | zh-CN 识别 → 直接粘贴原文 |
| 长按右 Cmd + Shift | zh-CN 识别 → 走 backend 处理 → 粘贴处理结果 |

**三种可选 backend（+Shift 模式下生效）：**

| Backend | 选项 | 延迟 | 质量 | 网络 |
|---------|------|------|------|------|
| Apple Translation （默认） | `--translate-to en-US` | ~50–200 ms | 中规中矩 | 完全离线 |
| Gemini API | `--gemini-key sk-...` | ~1–2 s | 高 | 跨太平洋 |
| 任意 shell 命令 | `--post-exec '... $1 ...'` | 取决于命令 | 取决于命令 | 取决于命令 |

多个同时传时优先级： `--post-exec` > `--gemini-key` > Apple Translation。`--no-post-exec` 可以完全关闭，让 +Shift 也只粘贴原文。

## 系统要求

- macOS 26.0+
- Xcode / Swift toolchain（本机 `swift build`）
- 权限：麦克风、语音识别、辅助功能
- 首次使用某个识别语言时需要网络连接，以便 macOS 下载 Apple SpeechAnalyzer 语言资源

## 构建

```bash
cd macos-cli
swift build -c release
```

生成的二进制：

```bash
.build/release/openless-cli
```

## 安装为后台自动运行

推荐使用内置子命令：

```bash
cd macos-cli
swift build -c release
sudo .build/release/openless-cli install
```

`install` 会做两件事：

1. 将当前正在运行的二进制安装到默认路径：
   ```text
   /usr/local/bin/openless-cli
   ```
2. 写入 LaunchAgent plist：
   ```text
   ~/Library/LaunchAgents/com.openless.cli.plist
   ```

默认安装配置：

- 识别语言：`zh-CN`
- 触发键：`right-command`（右 Cmd）
- 组合键：右 Cmd + Shift → 触发 `post-exec`（默认 `agy` 翻译）
- 登录后自动启动：`RunAtLoad = true`
- 异常退出后自动拉起：`KeepAlive = true`

自定义触发键：

```bash
sudo .build/release/openless-cli install --hotkey right-control
```

自定义语言：

```bash
sudo .build/release/openless-cli install --locale en-US
```

自定义二进制安装路径：

```bash
sudo .build/release/openless-cli install --binary-path /opt/openless/openless-cli
```

自定义 plist 写入路径（调试或给 LaunchControl 管理时有用）：

```bash
.build/release/openless-cli install --plist-path /tmp/com.openless.cli.plist --no-load
```

只写文件、不自动 `launchctl load`：

```bash
sudo .build/release/openless-cli install --no-load
```

注意：如果使用 `sudo install`，命令会把 plist 写入原登录用户的 `~/Library/LaunchAgents`，但不会以 root 身份自动加载用户 LaunchAgent。安装完成后按终端提示回到普通用户 shell 执行 `launchctl load ...`。

## 运行

```bash
# 默认：长按右 Cmd 录音，松开后识别并粘贴
.build/release/openless-cli

# 换成右 Control
.build/release/openless-cli --hotkey right-control

# 指定识别语言
.build/release/openless-cli --locale zh-CN

# 只打印，不粘贴
.build/release/openless-cli --print-only

# 调试：识别一个已有音频文件后退出
.build/release/openless-cli --once /path/to/audio.wav --locale zh-CN

# 默认：Apple 端侧翻译，zh → en-US
.build/release/openless-cli

# 换目标语言
.build/release/openless-cli --translate-to ja-JP

# 改用 Gemini API（也可设环境变量 GEMINI_API_KEY）
.build/release/openless-cli --gemini-key AIza... --gemini-model gemini-2.5-flash-lite

# 自定义 shell 命令（$1 替换为识别文本）
.build/release/openless-cli --post-exec 'agy -p "polish: $1"'

# 关闭 +Shift backend：组合键模式也直接粘贴原文
.build/release/openless-cli --no-post-exec
```

支持的 hotkey：

- `right-command`（默认）
- `left-command`
- `right-option`
- `left-option`
- `right-control`
- `left-control`

## 组合键 + backend

按住主热键的同时**任何时刻**按下 Shift（顺序无关），松开主热键时识别结果会被传给当前选中的 backend 处理。

### Apple Translation （默认）

- 全端侧，~50–200 ms，不走网络，不依赖任何 API key。
- 源语言取自 `--locale`（默认 `zh-CN`），目标语言取自 `--translate-to`（默认 `en-US`）。
- 首次使用某个语言对时，需要在 系统设置 → 通用 → 语言与地区 → 翻译语言 中添加安装，未安装时会报错并保留原文。
- 完全使用苹果 `Translation.framework`，macOS 26 提供的 `TranslationSession(installedSource:target:)` 启动不需 SwiftUI 宿主，适合后台进程。

### Gemini API

- 传 `--gemini-key`（或设环境变量 `GEMINI_API_KEY`）启用。
- 默认模型 `gemini-3.5-flash`，thinking 预算 `0`（“minimal”，不走扩展思考），低延迟取向。
- 可用 `--gemini-model` 换模型，`--gemini-thinking minimal|dynamic|<整数>` 调 thinking 预算。
- 默认提示词是中→英母语者风格翻译，可用 `--gemini-prompt` 自定义（`$1` 替换为识别文本）。
- 调用 `https://generativelanguage.googleapis.com/v1beta/models/<model>:generateContent`，跨太平洋延迟典型 1–2 s。

### 任意 shell 命令

- `--post-exec '<cmd with $1>'`：子进程走 `/bin/zsh -l -c`，会加载 `.zshrc` / `.zprofile`，`~/.local/bin`、homebrew 等 PATH 自动可用。
- `$1` 替换为识别文本（单引号已自动转义）。
- 命令 stdout 取代原始识别文本被粘贴；exit≠0 或输出为空时回退到原文。
- 默认 60s 超时，超时会 SIGTERM 子进程。

调用示例（复现之前的 agy 默认）：

```bash
openless-cli --post-exec "agy -p 'Translate the following Chinese to natural native-speaker English. Output ONLY the single translated sentence as plain text. No alternatives, no explanations, no markdown, no quotes, no prefixes.\n\n\$1'"
```

### 优先级

同时传多个 backend 标志时： `--no-post-exec` > `--post-exec` > `--gemini-key` > Apple Translation（默认）。

### 日志识别

```
[post-exec:apple] elapsed=120ms        # Apple Translation 耗时
[post-exec:apple] hello there          # 输出结果
[post-exec:gemini:gemini-2.5-flash-lite] elapsed=1342ms
[post-exec:command] 执行：agy -p '...'
[shell] start pid=NNNN                 # 子进程启动
[shell] exit=0 elapsed=7.79s ...
[shell] timeout 60s, terminating ...
[post-exec] 失败：<error>，使用原始识别结果
```

## ASR 语言资源 / 模型下载说明

OpenLess CLI 使用 Apple 官方的 `SpeechAnalyzer` / `SpeechTranscriber`，**不需要用户下载本项目自带的 ASR 模型**，也不依赖 OpenLess 桌面版里的本地 Qwen / Whisper 模型文件。

不过，Apple SpeechAnalyzer 对每种语言会使用 macOS 管理的语音识别资源。首次使用某个语言（例如 `zh-CN`）时，如果本机还没有对应资源，CLI 会自动触发 Apple 的资源安装流程：

```text
[asr] 正在安装/更新 SpeechAnalyzer 语言资源：zh-CN
```

这时用户需要联网等待下载完成。资源安装完成后，后续使用同一个语言通常不需要再次下载，并且在资源已安装的情况下可以离线识别。

常见场景：

- **第一次在新机器上使用 `zh-CN`**：可能需要联网下载 Apple 语言资源。
- **语言资源已经安装**：直接识别，无需额外下载。
- **切换到新语言，如 `en-US` / `ja-JP`**：该语言首次使用时也可能触发一次下载。
- **分发给其他用户**：不需要随 CLI 打包 ASR 模型；只需提醒用户首次使用时保持网络可用。

可以用文件识别模式提前触发资源安装和验证识别链路：

```bash
openless-cli --once /path/to/test.wav --locale zh-CN
```

如果是通过 LaunchAgent 后台运行，建议先在终端直接运行一次上面的命令，让 macOS 弹出语音识别权限并完成语言资源下载，再启用后台常驻。

## 权限说明

第一次运行会请求「麦克风」和「语音识别」。全局快捷键监听和自动粘贴需要「辅助功能」权限：

系统设置 → 隐私与安全性 → 辅助功能 → 添加当前终端（Terminal/iTerm）或 `openless-cli`。

如果你从终端启动，macOS 有时会把权限归到终端应用；如果你把二进制做成 LaunchAgent，建议先直接运行一次二进制并授予权限。

## 手动安装 / LaunchControl 模板

通常直接用 `openless-cli install` 即可。仓库也提供可直接导入 LaunchControl 的模板：

```text
macos-cli/launchd/com.openless.cli.plist
```

默认配置：

- 二进制路径：`/usr/local/bin/openless-cli`
- 识别语言：`zh-CN`
- 触发键：`right-command`（右 Cmd）
- 登录后自动启动：`RunAtLoad = true`
- 异常退出后自动拉起：`KeepAlive = true`

手动安装示例：

```bash
cd macos-cli
swift build -c release
sudo cp .build/release/openless-cli /usr/local/bin/openless-cli
mkdir -p ~/Library/LaunchAgents
cp launchd/com.openless.cli.plist ~/Library/LaunchAgents/com.openless.cli.plist
launchctl load ~/Library/LaunchAgents/com.openless.cli.plist
```

如果你的二进制不放在 `/usr/local/bin/openless-cli`，把 plist 里 `ProgramArguments` 的第一项改成实际绝对路径。

### 自定义触发键

修改 plist 中的环境变量：

```xml
<key>EnvironmentVariables</key>
<dict>
  <key>OPENLESS_HOTKEY</key>
  <string>right-command</string>
</dict>
```

可选值：

- `right-command`（默认，右 Cmd）
- `left-command`
- `right-option`
- `left-option`
- `right-control`
- `left-control`

也可以不用环境变量，直接在命令行传参覆盖：

```bash
openless-cli --hotkey right-control --locale zh-CN
```

重载配置：

```bash
launchctl unload ~/Library/LaunchAgents/com.openless.cli.plist
launchctl load ~/Library/LaunchAgents/com.openless.cli.plist
```

卸载：

```bash
launchctl unload ~/Library/LaunchAgents/com.openless.cli.plist
rm ~/Library/LaunchAgents/com.openless.cli.plist
```
