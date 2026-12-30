# MacRight+ 架构设计文档

## 1. 项目概述

MacRight+ 是一款 macOS Finder 右键菜单扩展工具，为 Finder 添加以下功能：
- 新建文本文件 (.txt)
- 新建 Word 文档 (.docx)
- 新建 Excel 表格 (.xlsx)
- 新建 PowerPoint 演示 (.pptx)
- 在当前目录打开终端 (Terminal / iTerm)

macOS 长期缺少类似 Windows 的「新建文件」右键菜单功能，MacRight 填补了这一空白。

---

## 2. 技术选型

| 决策项 | 选择 | 理由 |
|--------|------|------|
| 核心 API | Finder Sync Extension | Apple 唯一官方支持的 Finder 右键菜单扩展方案 |
| 开发语言 | Swift 5.9+ | Apple 主力语言，类型安全，现代语法 |
| 宿主 App UI | SwiftUI | 宿主 App 功能简单（状态展示+设置），SwiftUI 开发效率高 |
| 扩展 UI | AppKit (NSMenu) | Finder Sync API 强制要求使用 NSMenu |
| 最低系统版本 | macOS 13.0 (Ventura) | SwiftUI 功能成熟，覆盖主流 Mac 用户 |
| 构建工具 | swiftc + shell 脚本 | 无需完整 Xcode，仅需 Command Line Tools |
| 项目管理 | xcodegen + project.yml | 声明式项目配置，可在有 Xcode 时生成 .xcodeproj |
| 文件创建方案 | 模板复制 | 内置最小空白 Office 模板文件，复制+重命名，简单可靠 |
| 第三方依赖 | 无 | Foundation + FinderSync + SwiftUI 覆盖所有需求 |
| 签名方式 | Ad-hoc (开发) / Developer ID (发布) | 扩展必须签名才能被系统发现 |
| 分发方式 | DMG 直接分发 | 「打开终端」功能在 App Store 沙盒下受限 |

### 2.1 为什么选择 Finder Sync Extension

macOS 上扩展 Finder 右键菜单有以下方案，对比如下：

| 方案 | 右键菜单 | 文件系统集成 | App Store 兼容 | 稳定性 |
|------|----------|-------------|---------------|--------|
| **Finder Sync Extension** | 直接添加到右键菜单 | 完整目录监听 | 是 | 高（Apple 官方 API） |
| Services Menu | 在子菜单「服务」中 | 有限 | 是 | 中 |
| Automator Quick Actions | 操作较笨重 | 有限 | 否 | 低（逐渐废弃） |
| AppleScript/Shell Hack | 脆弱、无官方支持 | 无 | 否 | 极低（跨版本易失效） |

Finder Sync Extension 是唯一能**直接在右键菜单顶层添加菜单项**的官方 API。

---

## 3. 整体架构

```
┌─────────────────────────────────────────────────────────────┐
│                     MacRight+.app (宿主应用)                   │
│  ┌────────────────────────────────────────────────────────┐  │
│  │ SwiftUI App                                            │  │
│  │ - ContentView: 扩展状态、启用引导                        │  │
│  │ - SettingsView: 偏好设置（终端选择、文件类型开关）         │  │
│  └────────────────────────────────────────────────────────┘  │
│                                                              │
│  ┌────────────────────────────────────────────────────────┐  │
│  │ FinderSyncExtension.appex (Finder Sync 扩展)           │  │
│  │                                                        │  │
│  │ FinderSync.swift ──── menu(for:) 提供右键菜单           │  │
│  │       │                                                │  │
│  │       ├── FileCreator ──── 复制模板创建文件              │  │
│  │       │       └── Resources/Templates/ (空白模板)       │  │
│  │       │                                                │  │
│  │       └── TerminalLauncher ──── NSWorkspace 打开终端    │  │
│  └────────────────────────────────────────────────────────┘  │
│                                                              │
│  ┌────────────────────────────────────────────────────────┐  │
│  │ Shared/ (共享代码)                                      │  │
│  │ - Constants.swift: App Group ID 等常量                   │  │
│  │ - Preferences.swift: 菜单配置与模板存储                   │  │
│  └────────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────┘

配置目录 ~/Library/Application Support/MacRight/
```

### 3.1 双 Target 架构

项目包含两个编译目标：

**Target 1: MacRight+ (宿主应用)**
- 类型：macOS Application (.app)
- 框架：SwiftUI
- 职责：
  - 显示扩展启用状态
  - 引导用户在系统设置中启用扩展
  - 提供偏好设置界面
- Bundle ID: `com.macright.app`

**Target 2: FinderSyncExtension (Finder Sync 扩展)**
- 类型：App Extension (.appex)
- 框架：AppKit + FinderSync
- 职责：
  - 向 Finder 右键菜单注入菜单项
  - 执行文件创建、终端打开等操作
- Bundle ID: `com.macright.app.FinderSyncExtension`
- 嵌入位置：`MacRight+.app/Contents/PlugIns/FinderSyncExtension.appex`

### 3.2 为什么需要宿主 App

macOS 要求 App Extension 必须嵌入在一个宿主 App 中，不能独立分发。宿主 App 的作用：
1. 作为扩展的载体（.appex 放在 .app 的 PlugIns 目录下）
2. 让系统发现和注册扩展
3. 提供用户界面（设置、引导）
4. 通过本地配置文件与扩展共享菜单和模板

---

## 4. 目录结构

```
MacRight-Plus/
├── MacRight+.xcodeproj/                    # Xcode 项目（xcodegen 生成）
├── project.yml                            # xcodegen 声明式配置
├── build.sh                               # 一键构建+签名+安装脚本
│
├── MacRight/                              # TARGET 1: 宿主 App
│   ├── MacRightApp.swift                  # @main SwiftUI 入口
│   ├── Views/
│   │   ├── ContentView.swift              # 主界面
│   │   └── SettingsView.swift             # 偏好设置
│   ├── Assets.xcassets/                   # 图标和颜色资源
│   ├── Info.plist                         # App 元数据
│   └── MacRight.entitlements              # App 权限声明
│
├── FinderSyncExtension/                   # TARGET 2: Finder Sync 扩展
│   ├── FinderSync.swift                   # 核心：FIFinderSync 子类
│   ├── Actions/
│   │   ├── FileCreator.swift              # 文件创建逻辑
│   │   └── TerminalLauncher.swift         # 终端启动逻辑
│   ├── Resources/Templates/               # 空白 Office 模板
│   │   ├── blank.docx                     # 1.2 KB
│   │   ├── blank.xlsx                     # 1.5 KB
│   │   └── blank.pptx                     # 3.6 KB
│   ├── Info.plist                         # 扩展元数据
│   └── FinderSyncExtension.entitlements   # 扩展权限声明
│
├── Shared/                                # 两个 Target 共享代码
│   ├── Constants.swift                    # 常量定义
│   └── Preferences.swift                  # 偏好设置封装
│
├── Scripts/
│   └── create_templates.py                # 模板文件生成脚本
│
├── build/                                 # 构建输出（git ignored）
│   └── MacRight+.app/
└── dist/                                  # 分发包输出
    └── MacRight-1.0.0.dmg
```

---

## 5. 核心模块详解

### 5.1 FinderSync.swift — 扩展核心

这是整个项目最核心的文件，继承自 `FIFinderSync`。

Finder 启动时由系统加载 Finder Sync 扩展。打开或保存文件的对话框也可能有独立实例。每个实例自行预热，不依赖 MacRight+ 主窗口或登录项。

1. 在初始化时先注册 `/` 和 `/Volumes`，再从后台枚举挂载卷。挂载、卸载、改名及唤醒会触发更新。保留十分钟兜底检查。
2. 主队列预先生成一次基础菜单，触发 AppKit 初始化。后台查询已安装应用和图标，先发布可用应用，再发布图标。查询尚未完成时仍可使用基础命令；应用入口可能稍后才出现。
3. `MenuCache.swift` 监听配置目录并以文件号、修改时间和大小兜底检测原子替换。每次右键按当前选择生成独立菜单，复用已解析配置、路由和图标。卷变化、唤醒及距离上次查询超过一分钟后的下一次菜单请求会触发后台刷新。
4. 用以下命令查看初始化、预热、首次菜单和慢菜单（至少 50 ms）的记录。按进程号区分多个扩展实例。日志仅包含耗时、状态和数量。`age_ms` 是从初始化到菜单回调的间隔，包括用户等待时间；`build_ms` 只度量扩展构建菜单的耗时，不包含访达展示和进程间通信。

```sh
/usr/bin/log show --last 30m --style compact --predicate 'subsystem == "com.macright.app.FinderSyncExtension"'
```

**外置卷与侧边栏**

只注册 `/Volumes` 在本机无法覆盖外置 APFS 卷。因此保留挂载卷的异步注册，宿主 `MacRight/Info.plist` 在 `CFBundleIcons.CFBundlePrimaryIcon` 下声明应用图标 `AppIcon` 和系统侧边栏符号 `externaldrive`。不要向卷写入自定义图标。验证时分别检查选中和未选中状态、卷根菜单、深层目录文件创建及冷启动日志。

**关于 Action 路由**：
Finder Sync 扩展的菜单项 **不能** 设置 `item.target = self`。Finder 通过自己的 responder chain 将 action 分发到 FIFinderSync 子类。设置了 target 反而会导致 action 无法触发。

### 5.2 FileCreator.swift — 文件创建

**文件类型定义**：

| 类型 | 扩展名 | 默认文件名 | 创建方式 |
|------|--------|-----------|---------|
| txt | .txt | 未命名文本.txt | 创建空文件 |
| docx | .docx | 未命名文档.docx | 复制模板 |
| xlsx | .xlsx | 未命名表格.xlsx | 复制模板 |
| pptx | .pptx | 未命名演示.pptx | 复制模板 |
| md | .md | 未命名文档.md | 空文件 |
| sh | .sh | 未命名脚本.sh | Bash 首行，无执行权限 |
| sql | .sql | 未命名查询.sql | 空文件 |
| json | .json | 未命名数据.json | 空对象 |
| yaml | .yaml | 未命名配置.yaml | 空文件 |

用户也可输入单个自定义文件名创建空文件。成功后通过 `activateFileViewerSelecting` 在访达中选中新文件。使用 `.withoutOverwriting` 排他写入，重名时从 2 开始追加编号并重试。其他错误由扩展弹窗说明，日志仅记录错误类别。

“新建同级文件夹”只用于项目右键菜单。程序取所选项目的共同直接父目录，在其中创建一个空的“未命名文件夹”。选中文件夹时也在它旁边创建。多选跨目录时隐藏该命令。创建使用 `withIntermediateDirectories: false`，与文件共用重名编号和自动选中设置。

**模板文件**：
- 内置于扩展 Bundle 的 `Resources/Templates/` 目录
- 由 `Scripts/create_templates.py` 一次性生成
- 是最小有效的 Office Open XML 文件（ZIP 格式包含必要的 XML）
- 总计仅 ~6 KB，不会影响 App 体积

### 5.3 TerminalLauncher.swift — 终端启动

使用 `NSWorkspace.shared.open(_:withApplicationAt:configuration:)` API：

```
open(at: directory, using: app)
  │
  ├── 1. NSWorkspace.urlForApplication(withBundleIdentifier:)
  │       └── 查找终端 App 的路径
  │
  └── 2. NSWorkspace.shared.open([directory], withApplicationAt:, configuration:)
          └── 用指定终端 App 打开目录
          └── Terminal.app 原生支持打开文件夹时自动 cd
```

支持的终端：
- Terminal.app (`com.apple.Terminal`)
- iTerm2 (`com.googlecode.iterm2`)

### 5.4 Preferences.swift — 菜单和模板

主程序和扩展使用 `~/Library/Application Support/MacRight/`。主程序的沙盒读写例外仅覆盖此目录。首次未找到配置时，尝试从旧 App Group 偏好读取终端和三个 Office 开关。

- `Menu-v1.plist` 保存有序菜单项、所属分组、开关和终端偏好。内置项使用固定 ID，自定义项使用 UUID。扩展用 NSMenuItem.tag 映射持久 ID，分发不依赖名称。文件名保持兼容，schemaVersion 标记配置格式。
- 读取 v1、v2 配置及历史备份时补入 `newFolder`，读取 v1 至 v3 时补入压缩菜单，读取 v4 时补入分别压缩命令和偏好。v6 为旧配置补充压缩包工具与磁盘映像命令，保留原有顺序、开关与模板。正常的 v2 至 v5 配置在首次编辑前保持原样，首次写入 v6 时将原件保存在 `Preserved/`。旧版应用无法直接读取 v6 配置。
- `Template-<UUID>` 保存模板字节。先写新副本，再原子替换配置，历史记录引用独立的 Vault 副本。最后一个引用消失后，Retired 记录清理起点，至少 24 小时后才回收。
- 扩展在打开菜单时读取配置，仅在执行模板命令时读取内容。应用按 Bundle ID 解析，找不到时不显示。

### 5.5 压缩与解压

菜单显示只用选择场景与文件名后缀，扩展不链接压缩引擎。点击命令后，扩展将所选文件名和父目录书签写入用户共享目录下的 `ArchiveRequests/`。唤起链接仅携带随机编号，主程序读取后删除请求并检查时效。目录授权不足时通过系统选择器确认。密码只在主程序输入，使用匿名管道送给 7zz。

`ArchiveModel` 校验选区和目录授权，按合并、分别压缩或批量解压构造任务。`ArchiveQueue` 按提交顺序调度，默认并行两项，暂停保留名额，等待密码让出名额。共用密码只限本次提交的任务。记录只在进程内保存，退出前取消未完成任务并等待清理。

每项任务使用独立的 `ArchiveEngine` 和同卷临时目录，先校验清单再解压，按编号排他重命名，失败或取消时清理。分卷按整套文件避让同名冲突，最后发布首卷。仅当唯一顶层文件夹与包名匹配时智能解压才去掉一层。沙盒已有的隔离标记不可覆盖。所有归档处理均在访达扩展外执行。

构建使用 `Scripts/embed-7zip.sh` 校验官方 ARM64 包和签名，授权声明为沙盒继承。仅在有沙盒宿主时运行这个辅助程序。命令行测试使用同一份发行包中的原始可执行文件，安装后还需在访达验证目录授权和解压写入。

`ArchiveBrowser` 在主程序后台队列中按需加载目录，切换输入后丢弃过期响应。`ArchiveCatalog` 以路径前缀索引目录，按叶子项记录勾选。提取前重新检查清单和选择范围，提交前核对实际展开的路径。格式转换使用独立的源和目标密码，中间内容放在应用临时目录，完成后清理。

### 5.6 磁盘映像

主程序和访达扩展保留 App Sandbox。主程序通过系统 `hdiutil` 生成和验证映像。加密前的内容和读写型临时映像存放在应用临时目录。系统挂载需要沙盒外的设备访问，应用按需启动同一用户权限的内嵌 XPC 服务，无需管理员或常驻守护进程。

`ImageService` 核对连接的用户与宿主可执行文件路径，只接受挂载、查询、推出及为新建的临时读写映像预留固定空间这四种请求。挂载密码通过进程间消息和标准输入传递。推出前根据当前用户的映像路径匹配挂载点，不强制推出。读取挂载卷和提取前都复核映像与挂载点的对应关系。

### 5.7 双击打开与默认应用

宿主在 `CFBundleDocumentTypes` 中以 Viewer 和 Alternate 声明具体的归档与磁盘映像类型。进入压缩偏好时才通过 `NSWorkspace` 读取关联。逐项保存原应用的路径和 Bundle ID，等待系统完成更改后回读。恢复前核对当前处理程序，不覆盖用户后来指定的其他应用。文件关联、双击操作和用户主动记住的目录书签仅保存在本机，不写入访达共享菜单配置或导出包。

`ArchiveAppDelegate` 在 `application(_:open:)` 中接收文件和扩展交接链接。同一次打开事件中的文件作为一个批次处理，选择目录期间收到的其他事件排队等待。应用激活可能早于文件事件，隐式打开主窗口的请求可以被后到的文件请求取消。`ArchiveInput` 只消费一次访达交接链接并确定是否需要主窗口。

宿主通过 `LSUIElement` 以后台模式启动，仅在显示主窗口时切换为 `.regular`。双击直接解压、右键直接解压与快速 ZIP 压缩使用临时 `ArchiveModel` 和应用级任务队列。按父目录处理授权，全部确认后再提交。已记住的目录提供访问权限，解压到同名文件夹时仍要选择本次输出位置。取消或提交后不主动恢复设置窗口。预览、询问和磁盘映像仍使用主窗口。

`ArchiveProgressPanel` 订阅任务队列，用独立的 `NSPanel` 显示压缩、解压进度和密码请求。`ArchivePanelSession` 按尝试编号筛选任务，关闭浮窗只隐藏当前尝试，后续密码请求、失败或重试可再次显示。所有可见任务成功或取消后延迟 1.2 秒收起，期间有新任务则取消收起。任务中心仍可手动打开。

访达扩展无需读取文件关联或目录书签。普通 GZ、BZ2、XZ 只展开单文件数据流，以源文件名生成输出名，忽略流内声明的路径。

### 5.8 大文件处理和中断恢复

仅在无法直接克隆且需要复制时，归档引擎先检查加密需求。重试快照只属于一个任务，重新使用前核对每个源分卷和副本的身份、长度及时间戳。正式解压仍校验快照清单。容量检查区分工作卷和目标卷，合并同卷占用，压缩率未知时区分最低要求和估计值。

`ArchiveScratch` 将新工作目录登记在宿主的私有目录中。每个活动记录持有独占文件锁，任务结束时释放。异常恢复仅处理能取得锁、标识和目录身份一致的工作目录。启动时后台检查登记表，只自动回收应用私有临时目录中的残留，其他目录由用户逐项确认。该模块不链接进 Finder 扩展。

已结束任务保留最近 100 条记录。批次汇总独立于界面历史，重试建立新批次。压缩包搜索在独立任务中进行，输入防抖 180 毫秒，勾选不重复搜索。仅在宿主浏览映像时监听挂载变化，刷新时按路径延续同一卷内仍有效的选择。

### 5.9 拖放、快速查看和任务入口

拖放入口位于宿主主窗口。`ArchiveDropReader` 只请求本地文件 URL，保留输入顺序，在后台检查路径与类型。新请求使旧回调失效。`ArchiveDropPlan` 决定表单模式，不调用双击解压的自动提交路径。Finder 扩展继续使用原来的菜单缓存和请求协议。

`ArchiveCatalog` 根据已有清单汇总容量和文件数，并按搜索结果替换、添加或移除选择。快速查看只准备一个不超过 64 MiB 的文件，通过 `QLPreviewView` 显示，关闭时释放临时内容。拖出使用 `NSFilePromiseProvider`，每个独立项目对应一个承诺，接收方给出目标后再提取。目标冲突时禁止覆盖，取消或退出时清理未交付的内容。

菜单栏和任务中心共享同一 `ArchiveQueue` 和批量操作控件。确认弹窗记录任务和尝试次数，防止误操作弹出后新增或已重试的任务。宿主运行时始终显示菜单栏入口，原有偏好只控制进度文字，默认关闭，不依赖 Finder 扩展或额外的登录项。

没有主窗口时收到文件打开请求，宿主进入临时运行模式。队列空闲且进度面板收起后，应用委托短暂等待并复核打开请求、模态窗口、拖出传输和升级状态，再正常退出。新请求取消待执行的退出，显示主窗口则结束临时模式。

## 6. App Bundle 结构

最终产物 `MacRight+.app` 的内部结构：

```
MacRight+.app/
└── Contents/
    ├── Info.plist                          # App 元数据
    ├── PkgInfo                            # 包类型标识 "APPL????"
    ├── MacOS/
    │   ├── MacRight                       # 宿主 App 可执行文件
    │   └── 7zz                            # 压缩引擎
    ├── Resources/                         # 图标和 7-Zip 许可文件
    ├── XPCServices/DiskImages.xpc/        # 按需启动的磁盘映像服务
    └── PlugIns/
        └── FinderSyncExtension.appex/     # Finder Sync 扩展
            └── Contents/
                ├── Info.plist             # 扩展元数据 (含 NSExtension 声明)
                ├── MacOS/
                │   └── FinderSyncExtension # 扩展可执行文件
                └── Resources/
                    └── Templates/
                        ├── blank.docx
                        ├── blank.xlsx
                        └── blank.pptx
```

### 6.1 关键 Info.plist 字段

**扩展 Info.plist 中的 NSExtension**：
```xml
<key>NSExtension</key>
<dict>
    <key>NSExtensionPointIdentifier</key>
    <string>com.apple.FinderSync</string>          <!-- 扩展类型 -->
    <key>NSExtensionPrincipalClass</key>
    <string>FinderSyncExtension.FinderSync</string> <!-- 入口类 -->
</dict>
```

**扩展二进制类型**：
- 必须是 `Mach-O executable`（不是 bundle）
- 入口点使用 `_NSExtensionMain`（通过 `-Xlinker -e -Xlinker _NSExtensionMain` 指定）

---

## 7. 沙盒与权限模型

### 7.1 为什么需要沙盒

macOS Sequoia (15.x) 要求 Finder Sync Extension **必须声明 App Sandbox**，否则 `pluginkit` 拒绝注册：

```
rejecting; Ignoring mis-configured plugin: plug-ins must be sandboxed
```

### 7.2 权限声明 (Entitlements)

**扩展权限**：
```xml
com.apple.security.app-sandbox                    = true   <!-- 必须 -->
com.apple.security.files.user-selected.read-write = true   <!-- 用户选择的文件 -->
com.apple.security.files.home-relative-path.read-write = ["/"]  <!-- 主目录 -->
com.apple.security.files.downloads.read-write     = true   <!-- 下载目录 -->
com.apple.security.application-groups             = ["group.com.macright.app"]
```

### 7.3 权限限制

| 目录 | 能否创建文件 | 原因 |
|------|-------------|------|
| ~/Desktop | 可以 | 用户主目录子目录 |
| ~/Documents | 可以 | 用户主目录子目录 |
| ~/Downloads | 可以 | 用户主目录子目录 |
| ~/任意子目录 | 可以 | 用户主目录范围内 |
| /Users | 不可以 | 系统目录，非 root 无写入权限 |
| /Applications | 不可以 | 需要管理员权限 |
| 其他用户目录 | 不可以 | 无权限 |

> 临时签名安装后需在目标系统验证主程序保存和扩展读取两端。

---

## 8. 构建流程

### 8.1 构建脚本 (build.sh)

```
build.sh 执行流程：

1. 检测 arm64 SwiftUI 编译兼容性，清理上次的 build/MacRight+.app
2. 创建 App Bundle 目录结构
3. swiftc 编译宿主 App → MacRight 可执行文件
4. swiftc 编译扩展 → FinderSyncExtension 可执行文件
   └── 特殊标志：-Xlinker -e -Xlinker _NSExtensionMain (入口点)
5. 复制 Office 模板到扩展，使用 iconutil 打包宿主应用图标
6. 生成 Info.plist (App + Extension)
7. Ad-hoc 代码签名 (带 entitlements)
8. 验签，CI 构建到此结束
9. 暂存并校验新应用，取消开发副本的扩展注册
10. 备份旧版并安装，注册 /Applications 下的扩展
11. 启动应用，核对进程及扩展启用状态，升级失败时恢复备份
```

安装器由 build.sh 加锁调用 Scripts/install.sh。在同一卷暂存应用，校验签名和标识。`Scripts/prepare-install.swift` 只向目标路径的宿主请求正常退出，确认退出后再解绑扩展并替换。选择等待时仍能继续、解锁和取消原有任务，暂停接收新任务。安装器停止响应后应用解除等待。通过激活检查后保留一个 previous 副本。未完成事务在退出或下次运行安装器时处理。测试脚本用隔离目录模拟安装，不启动真实系统插件。

### 8.2 为什么不用 xcodebuild

当前开发环境只有 Command Line Tools，没有完整 Xcode。`swiftc` 可以直接编译 Swift 代码并链接框架，`codesign` 处理签名。整个构建流程无需 Xcode。

---

## 9. 分发方案

### 9.1 当前方案 (Ad-hoc)

```
构建 → Ad-hoc 签名 → DMG 打包 → 直接分发
```

限制：用户首次打开时 macOS 会提示「无法验证开发者」，需右键选择「打开」。

### 9.2 正式发布方案

```
构建 → Developer ID 签名 → xcrun notarytool 公证 → xcrun stapler 装订 → DMG 打包
```

需要：
1. Apple Developer Program 账号 ($99/年)
2. Developer ID Application 证书
3. 公证通过后 macOS Gatekeeper 自动信任

---

## 10. 已知限制与踩坑记录

### 10.1 子菜单兼容性

分组可平铺或放入单层子菜单。若系统提前关闭子菜单，请在该组切回平铺。

### 10.2 菜单项 Action 不能设置 target

Finder Sync 扩展的菜单项通过 Finder 的 responder chain 分发 action，**不能** 设置 `item.target = self`，否则 action 不会被调用。

### 10.3 扩展必须沙盒化

macOS Sequoia 的 `pluginkit` 强制要求扩展声明 `com.apple.security.app-sandbox = true`，否则拒绝注册。

### 10.4 临时签名和配置共享

在本机临时签名下，App Group 容器可定位但写入被拒绝。应用改用专属 Application Support 目录，保留沙盒。通过真实的模板保存和访达创建验证两端访问。

### 10.5 Bundle.main 在扩展中指向扩展自身

在 Finder Sync Extension 中，`Bundle.main` 指向 `.appex` Bundle，不是宿主 App。因此模板文件必须打包在扩展 Bundle 中。

### 10.6 build/ 和 /Applications 双副本导致菜单重复

安装时使用 `pluginkit -r` 取消开发副本的注册，保留两份完整的签名。用 `pluginkit -mAv -i com.macright.app.FinderSyncExtension` 检查实际路径。
