# MacRight+

![MacRight+](MacRight/Assets.xcassets/AppIcon.appiconset/icon_128x128.png)

> 扩展 macOS Finder 右键菜单，快速新建文件、打开终端。

[English](README.md)

---

macOS 的 Finder 一直缺少"新建文件"的右键菜单选项——这在 Windows 上是最基本的功能。**MacRight+** 通过轻量级的 Finder Sync Extension 填补了这一空白。

## 功能

- **新建同级文件夹** — 列表占满窗口时，右击任意文件或文件夹即可在它旁边创建空文件夹。选中同一目录的多个项目也只创建一个，原有项目留在原处。空白处沿用访达自带的“新建文件夹”。
- **新建文本文件** — 在当前目录创建空白 `.txt` 文件
- **新建 Word 文档** — 在当前目录创建空白 `.docx` 文件
- **新建 Excel 表格** — 在当前目录创建空白 `.xlsx` 文件
- **新建 PowerPoint 演示** — 在当前目录创建空白 `.pptx` 文件
- **在此打开终端** — 在当前目录启动 Terminal.app 或 iTerm2
- **复制完整路径** — 在空白处复制当前目录，选中文件或文件夹后复制所选项目。多选时每行一条路径。
- **新建开发文件** — 支持 Markdown、Shell、SQL、JSON 和 YAML。Shell 包含 Bash 首行，默认无执行权限。JSON 初始内容为 `{}`。
- **新建自定义文件** — 输入完整文件名，例如 `README`、`.env` 或 `接口示例.swift`，创建空文件。不能输入路径。
- **使用编辑器打开** — 自动显示已安装的 VS Code 和 IntelliJ IDEA。右键空白处可打开当前目录，右键文件可打开该文件。

默认情况下，访达会选中新建的文件或文件夹，按回车即可重命名。多选时可复制完整路径，在同一目录内还可新建同级文件夹。编辑器和自定义应用可按需开启多选。

## 截图

<!-- 在此添加截图 -->
<!-- ![右键菜单](docs/screenshots/context-menu.png) -->
<!-- ![宿主应用](docs/screenshots/host-app.png) -->

## 系统要求

- macOS 13.0 (Ventura) 或更高版本
- 仅支持 Apple Silicon（arm64）

## 安装

### 方式一：下载 ZIP

从 [Releases](../../releases) 下载最新的 `.zip` 文件，打开后将 **MacRight+.app** 拖入 `/Applications`。

### 方式二：从源码构建

```bash
# 克隆仓库
git clone https://github.com/jiang1992wei-a11y/MacRight-Plus.git
cd MacRight-Plus

# 生成空白 Office 模板文件
python3 Scripts/create_templates.py

# 可选，在临时目录测试文件创建
./build.sh --test

# 一键构建、签名、安装并启动
./build.sh
```

> 只需安装 Xcode Command Line Tools（`xcode-select --install`），不需要完整的 Xcode。

### 启用扩展

脚本会尝试自动启用扩展。若仍显示未启用，请按以下步骤操作。

1. 打开 **系统设置**
2. 进入 **通用** → **登录项与扩展**
3. 点击 **已添加的扩展**
4. 找到 **MacRight+**，启用 **Finder 扩展**

也可以打开 MacRight+.app，点击"打开系统设置 - 扩展"按钮直达设置页面。

## 使用方法

1. 在任意 Finder 窗口中右键（或 Control + 点击）
2. 在右键菜单中可以看到 MacRight+ 的菜单项
3. 点击即可创建文件、创建同级文件夹或打开终端。也可直接按 `⇧⌘N` 使用访达自带的新建文件夹快捷键。

创建文件时自动处理重名冲突：
`未命名文档.docx` → `未命名文档 2.docx` → `未命名文档 3.docx`

## 设置

打开 MacRight+ 即可管理菜单。设置自动保存，下次打开访达右键菜单时生效。

- **右键菜单** — 用开关显示或隐藏操作，拖动左侧手柄可排序，放在组名上可移组，放在底部可移到一级菜单。双击改名，点击铅笔编辑。菜单名称须唯一。
- **分组** — 选择“新建分组”，再编辑项目的“所属分组”。每组可切换平铺或单层子菜单。空组不显示，删除分组会将其内容移至一级菜单。
- **文件模板** — 新建模板，填写菜单名称和新文件名，再输入文本或导入文件副本。支持二进制文件。删除模板不影响原件和已生成的文件。
- **应用管理** — 选择本机应用，设置菜单名称和打开目标。可打开所选项目，也可始终打开其所在目录。移除入口不会卸载应用。
- **通用设置** — 选择 Terminal 或 iTerm2，控制菜单图标及新建后是否选中文件或文件夹。恢复默认布局会保留自定义模板和应用。

## 菜单编辑与实时预览

- 搜索支持菜单名、应用标识、模板文件名及后缀。可折叠分组，批量启用、停用或移组。搜索时暂停拖动，以免误排隐藏项目。
- 点击铅笔编辑「显示条件」。分别设置空白处、单个文件、文件夹及支持的多选场景。后缀可填 `java, xml, tar.gz`。多选时每个文件都必须匹配，文件夹不受后缀限制。分组条件和子项条件同时生效。
- 应用默认显示本机图标。在「图标」中选择系统符号，或导入图片。缩略图保存在配置和导出包中。
- 实时预览与访达共用筛选逻辑。可切换场景、输入示例文件名并展开子菜单。窄窗口使用预览按钮切换视图。
- 菜单页支持撤销最近 12 次本次会话内的设置修改。重新读取或恢复配置后清空撤销记录。通用设置可选择跟随系统、浅色或深色。

## 配置管理

- **导出与导入** — 选择“导出配置”生成 `.macright` 文件，其中包含当前布局、应用标识、偏好和模板原文。文件未加密，请妥善保管。导入会替换当前配置，导入前自动保留一份本机记录。只导入可信文件。
- **自动备份** — 默认在更改前保存最近 10 份，可选 5、10、20 或 50 份。调小上限会清理超额历史。关闭自动备份仍保留最近可用副本。
- **检查并修复** — 启动时自动检查，也可手动检查。配置损坏时按最近可用副本、历史记录的顺序恢复，原异常文件保留在 Preserved。若没有可用副本，可导入备份或重建默认配置。遇到新版配置时请升级程序。
- **模板** — 主程序后台处理导入，扩展分块创建文件并校验内容。旧副本在不再被当前配置或历史引用至少一天后才会清理。

本地配置在 `~/Library/Application Support/MacRight/`。导出包不包含历史版本，迁移全部历史时需另行备份整个目录。

版本由 `Version.xcconfig` 管理。运行 `./build.sh` 构建并安装，`./build.sh --rollback` 切回上一版应用。回退应用不回退配置，跨版本操作前请先导出配置。

## 架构

```
MacRight+.app（宿主 App — SwiftUI 设置界面）
└── Contents/PlugIns/
    └── FinderSyncExtension.appex（Finder Sync 扩展 — 右键菜单功能）
```

- **宿主 App**：显示扩展状态、提供设置界面、引导用户启用扩展
- **扩展**：通过 `FIFinderSync` 向 Finder 注册、构建右键菜单、处理文件创建和终端启动
- **通信方式**：主程序原子写入配置文件，扩展在创建菜单时读取

详细架构设计请参阅 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 技术栈

| 组件 | 技术方案 |
|------|----------|
| 语言 | Swift 5.9+ |
| 宿主 App UI | SwiftUI |
| 扩展 | FinderSync 框架 (AppKit) |
| 构建 | `swiftc` 命令行 + Shell 脚本（无需 Xcode） |
| 文件模板 | 最小化 Office Open XML（基于 ZIP） |
| 第三方依赖 | 无（纯 Apple 原生框架） |

## 开发

查看完整的 [开发手册](docs/DEVELOPMENT.md) 了解：

- 环境搭建
- 构建系统详解
- 调试技巧
- 如何添加新文件类型或菜单项
- App Sandbox 与权限
- 打包与分发

### 快速上手

```bash
# 构建并安装
./build.sh

# 查看扩展日志
log stream --predicate 'subsystem == "com.macright.app.FinderSyncExtension"'

# 检查扩展注册状态
pluginkit -m -p com.apple.FinderSync
```

## 已知限制

- **子菜单兼容性** — 部分 macOS 版本可能提前关闭子菜单，可逐组切换为平铺。
- **系统目录** — 沙盒限制下无法在 `/Users`、`/Applications` 等系统目录创建文件，这是 macOS 的正常行为。
- **Ad-hoc 签名** — 没有 Developer ID 签名时，其他用户首次打开需右键 → 打开来绕过 Gatekeeper。

## 许可证

[MIT](LICENSE)

基于 [AgentBuff/MacRight](https://github.com/AgentBuff/MacRight) 开发，沿用 MIT 许可证，保留原始版权声明。

## 致谢

使用 Swift 和 Apple FinderSync 框架构建，无任何第三方依赖。
