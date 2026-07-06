# Launcher 重构技术方案：提取 LauncherKit

状态：已实施（Phase 1–3 一次交付）｜ 2026-07-06

## 背景与问题

launcher 从 WayLauncher 单文件迁移而来（`Launcher.swift` 553 行 UI+控制器+执行，
`LauncherCore.swift` 785 行六个互不相关的模块），边界是「文件级」而非「职责级」：

1. **执行逻辑长在 ViewController 上**：`activateMainItem` / `runShellCommand` /
   `launchChromeDebug` / pass 字段读取都在 UI 层，无法单测、无法被 CLI 复用
   （`--dump-candidates` 只覆盖了索引一角）。
2. **主线程同步阻塞**：pass 字段解密（gpg，秒级）同步跑在主线程；候选刷新是
   `DispatchQueue` 回调金字塔 + 手写 `loadGeneration` 防串号。
3. **匹配朴素**：小写子串 AND 过滤，无评分排序、无使用频率——候选 500+ 时
   输入两个字母命中一堆，目标项不在前排。
4. **踩坑经验只活在注释里**：Carbon 热键、nonactivating panel、cell 配置这些
   来之不易的结论散落各处，重构时极易被「顺手简化」掉。
5. 诊断遗留：`launcherDiag` 往 `/tmp` 写文件，属临时排障手段。

## 目标

- 核心逻辑（候选、索引、匹配、执行）提取为**独立 library target `LauncherKit`**，
  零 AppKit 窗口依赖，可 `swift test`、可被 CLI/未来其他前端复用。
- UI 层只剩「面板 + 列表 + 键盘路由」，所有动作委托给 Kit。
- 行为不回退：现有功能（Apps/Shortcuts/pass+TOTP/Chrome debug、SQLite 索引、
  ⌘Space、ESC、失焦收窗）全部保持。

## 架构

```
Package: openless-cli
├── LauncherKit（新 library target；允许 AppKit 的非窗口 API——NSWorkspace/
│   NSPasteboard/NSAppleScript，禁止任何视图/窗口/事件）
│   ├── Candidate.swift        // Candidate / CandidateKind / CandidateAction（值类型）
│   ├── CandidateSource.swift  // protocol CandidateSource { var id: String; func fetch() async -> [Candidate] }
│   ├── Sources/
│   │   ├── AppSource.swift        // 目录扫描（现 AppCatalog）
│   │   ├── ShortcutsSource.swift  // shortcuts CLI + Shortcuts Events 兜底
│   │   ├── PassSource.swift       // pass/gpg/fd + 进程内兜底 + 字段解析
│   │   └── SpecialSource.swift    // Chrome (debug) 等静态项
│   ├── Matcher.swift          // 评分排序（见下）
│   ├── Frecency.swift         // 使用频率记录（SQLite metadata 表）
│   ├── Index.swift            // SQLite 持久索引（现 CandidateStore，generation 事务保留）
│   ├── ActionRunner.swift     // 执行：open app / run shortcut / copy pass field / shell
│   ├── TOTP.swift             // otpauth 解析 + HMAC（纯函数，重点单测对象）
│   └── ProcessRunner.swift    // 现 LauncherShell
├── OpenLessCLICore → OpenLessCLI（现 executable target，依赖 LauncherKit）
│   └── Launcher/
│       ├── LauncherPanel.swift       // NSPanel 封装（全部防坑约束集中于此，见「不变量」）
│       ├── LauncherViewController.swift  // 列表/键盘路由，动作全部转发 Kit
│       └── LauncherController.swift  // show/hide + Carbon 热键装配
└── LauncherKitTests（新 test target）
    ├── MatcherTests / TOTPTests / IndexTests / PassParsingTests
```

数据流：`LauncherService`（Kit 的门面，actor）持有 Index + Sources + Frecency：

```swift
public actor LauncherService {
    public func candidates() -> [Candidate]              // 缓存立即返回
    public func refreshIfStale() async -> [Candidate]?   // 过期后台刷新，AsyncStream 或回调通知 UI
    public func query(_ text: String) -> [Candidate]     // Matcher + Frecency 排序
    public func perform(_ action: CandidateAction) async throws -> ActionOutcome
    public func recordUse(_ candidate: Candidate)
}
```

UI 侧 `applyFilter` 变成一行 `service.query(text)`；`activateSelected` 变成
`try await service.perform(item.action)` + 按 `ActionOutcome`（dismiss / enterPassFields /
showError）驱动界面。`loadGeneration` 手工防串号删除，由 actor 顺序性天然保证。

### Matcher（Phase 3）

评分制替换布尔过滤：前缀命中 > 每词首字母命中（"gc" → Google Chrome）>
连续子串 > 离散子串；乘 Frecency 权重（近期使用衰减计数）。纯函数，表驱动单测。

## 不变量（本次踩坑的固化，重构不得破坏）

以下结论均有实验/实测支撑，集中写进 `LauncherPanel.swift` 头注释并逐条对应代码：

1. **全局热键必须 Carbon `RegisterEventHotKey`**。cooperative activation 只对
   「用户真实按下本进程注册的系统级热键」授予键盘焦点豁免；event tap 吞键、
   合成事件、`NSApp.activate`（新旧 API）、policy 切换、子进程、LS 启动新 app
   在真后台下全部被拒（2026-07 实验矩阵）。被 Spotlight/输入法占用的组合收
   不到事件，只能引导用户去系统设置释放。
2. **面板 = `NSPanel` + `[.borderless, .nonactivatingPanel]` + `canBecomeKey=true`
   + `canBecomeMain=false` + `hidesOnDeactivate=false`**（accessory app 永不
   active，默认 true 会把 panel 藏掉）。
3. **替换 NSControl 的 cell 后必须显式补 `isEditable/isSelectable` 等编辑配置**
   ——新建 cell 默认不可编辑，`makeFirstResponder` 会静默失败，症状是
   「按键到窗即止」。
4. **show() 保留降级链**：nonactivating makeKey（零打扰）→ 0.1s 后未成 key 则
   `NSApp.activate(ignoringOtherApps:)` + 记录/归还 previousApp（菜单路径无热键豁免）。
5. **resignKey 收窗 + gpg pinentry 期间 suppress**；执行/ESC/失焦一律 hide，
   常驻进程绝不 terminate。

## 实施步骤（每步独立可交付、可回退）

- **Phase 1 — 提取**：Package.swift 加 LauncherKit/LauncherKitTests target；
  现有代码按上图重组搬运（行为不变），执行逻辑从 VC 移入 ActionRunner；
  `--dump-candidates` 改走 LauncherService；补 Matcher（先保持现过滤逻辑）/
  TOTP / Index / pass 解析单测。
- **Phase 2 — async 化**：Sources 全部 async；pass 解密移出主线程（UI 转
  「加载中」态）；刷新通知改 AsyncStream；删 loadGeneration。
- **Phase 3 — 匹配升级**：评分 Matcher + Frecency 落库；诊断日志收敛
  （保留 makeFirstResponder 失败告警与热键注册失败告警，删 /tmp 文件写入）。

## 验证

- `swift test`：Matcher（表驱动）、TOTP（RFC 6238 测试向量）、Index（临时库
  增改删 + generation 回滚）、pass 内容解析。
- `swift run openless-cli --dump-candidates`：输出与重构前 diff 一致。
- 手工回归清单：⌘Space 唤起即可输入；↑↓/回车/ESC；打开 App 焦点交接；
  pass 三字段复制；失焦收窗；gpg pinentry 不误收窗；听写全流程不受影响。
