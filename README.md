# MacRight+

![MacRight+](MacRight/Assets.xcassets/AppIcon.appiconset/icon_128x128.png)

> Extend macOS Finder right-click menu with quick file creation and terminal access.

[中文文档](README_CN.md)

---

macOS has long lacked a built-in "New File" option in Finder's context menu — something Windows users take for granted. **MacRight+** fills this gap with a lightweight Finder Sync Extension.

## Features

- **Archive tools** — Create and extract ZIP, 7Z, TAR, TAR.GZ, TAR.BZ2 and TAR.XZ. RAR is extraction-only. ZIP and 7Z support AES-256.
- **New Sibling Folder** — When the list fills the window, right-click any file or folder and choose “新建同级文件夹”. This creates one empty folder alongside the selection and leaves the selected items in place. Finder's own New Folder command remains available on the background.
- **New Text File** — Create an empty `.txt` file in the current directory
- **New Word Document** — Create a blank `.docx` file
- **New Excel Spreadsheet** — Create a blank `.xlsx` file
- **New PowerPoint Presentation** — Create a blank `.pptx` file
- **Open Terminal Here** — Launch Terminal.app or iTerm2 at the current directory
- **Copy Full Path** — Copy the current folder or selected items, one path per line.
- **New Developer File** — Create Markdown, Shell, SQL, JSON or YAML files. Shell scripts start with a Bash shebang and are non-executable. JSON starts with `{}`.
- **New Custom File** — Enter a filename such as `README`, `.env` or `example.swift` to create an empty file. Paths are rejected.
- **Open in Editor** — Open the current folder or a selected item in VS Code or IntelliJ IDEA. Only installed editors appear.

By default, Finder selects the new file or folder. Press Return to rename it. Multiple selections offer Copy Full Path and, when all items share a parent directory, New Sibling Folder. Editors and custom apps can opt into multiple selection.

## Archive tools

Right-click items in one folder to create one archive or a separate archive per item. Encrypted creation defaults to 7Z with hidden names. ZIP keeps names visible and requires printable ASCII passwords. Use 7Z for Unicode passwords. ZIP and 7Z can be split into volumes of 1–65536 MiB. Keep all parts together and select just the first volume (`.zip.001` or `.7z.001`) to extract.

Select multiple archives to extract them together or into individual folders. Smart extraction avoids nesting a single matching top-level folder inside a second folder of the same name. The task center supports pause, resume, cancel, retry, batch password prompts and result selection. Configure 1–3 simultaneous jobs (default 2), default formats and locations, metadata filtering and completion notifications in archive preferences. The app may request folder access.

Originals are retained and collisions get a numbered suffix. Archives with unsafe paths, symbolic links, hard links or special files are rejected. Extraction checks for up to 200,000 entries, 256 path components and 256 GiB of declared data, subject to available disk space. Compressed TAR formats need space for an intermediate TAR.

Saving menu or archive preferences upgrades older configurations to schema v5. Export settings before upgrading if you plan to restore them in older versions.

## Screenshots

<!-- Add screenshots here -->
<!-- ![Right-click Menu](docs/screenshots/context-menu.png) -->
<!-- ![Host App](docs/screenshots/host-app.png) -->

## Requirements

- macOS 13.0 (Ventura) or later
- Apple Silicon only (arm64)

## Installation

### Option 1: Download ZIP

Download the latest `.zip` from [Releases](../../releases), open it, and drag **MacRight+.app** to `/Applications`.

### Option 2: Build from Source

```bash
# Clone the repository
git clone https://github.com/jiang1992wei-a11y/MacRight-Plus.git
cd MacRight-Plus

# Generate blank Office templates
python3 Scripts/create_templates.py

# Optional file creation tests in a temporary directory
./build.sh --test

# Build, sign, install, and launch
./build.sh
```

> Use Xcode Command Line Tools (`xcode-select --install`). The first build or test downloads and verifies 7-Zip 26.06 for Apple Silicon in `build/dependencies/`. The installed app includes the tool and runs offline without Homebrew. See [third-party notices and source](ThirdParty/7-Zip/README.txt).

### Enable the Extension

The installer tries to enable the extension. If it remains disabled, follow these steps.

1. Open **System Settings**
2. Go to **General** → **Login Items & Extensions**
3. Click **Added Extensions**
4. Find **MacRight+** and enable the **Finder Extension**

Or launch MacRight+.app and click the "Open System Settings" button.

## Usage

1. Right-click (or Control-click) in any Finder window
2. You'll see MacRight+'s menu items in the context menu
3. Click to create a file, create a sibling folder or open a terminal. You can also use Finder's own `⇧⌘N` shortcut to create a folder.

Created files use auto-incrementing names to avoid conflicts:
`Untitled.docx` → `Untitled 2.docx` → `Untitled 3.docx`

## Configuration

Open MacRight+ to customize Finder. Changes apply the next time you open a context menu.

- **Menu** — Toggle visibility, drag siblings or use the arrows to reorder them. Use the pencil to rename an entry or assign it to a group. Names must be unique.
- **Groups** — Choose inline sections or one level of submenus. Removing a group moves its entries to the top level.
- **Templates** — Enter a menu title and filename, then type text or import a local file. The app stores a copy, including binary content.
- **Applications** — Choose an installed app to open the selected item or its containing folder. Removing an entry leaves the app installed.
- **General** — Choose a terminal, toggle menu icons and automatic selection of new files and folders, or reset the layout while retaining custom apps and templates.

## Menu workspace

Drag a handle onto a group to move an item or onto the bottom target to return it to the top level. Double-click a title to rename. Search, collapse groups, enable or move selected items in bulk and undo recent edits. The preview uses the same six selection contexts and filename rules as Finder. All selected files must match the configured extensions. Group filters also apply to children.

Use the pencil to change visibility or choose an icon. Installed applications use their own icons by default. Imported thumbnails are embedded in configuration backups. General settings include System, Light and Dark appearance.

## Backup and recovery

Export a `.macright` file in Configuration Management to transfer current preferences, menu entries, app identifiers and template contents. The file is not encrypted. Import only trusted packages. Imports and restores preserve the previous configuration. History retains 10 revisions by default, configurable to 5, 10, 20 or 50. To preserve local history too, back up `~/Library/Application Support/MacRight/`.

Startup checks templates and attempts recovery from a separate copy or retained history. Use Check and Repair to repeat the checks. Newer, incompatible schemas are left untouched.

Version settings live in `Version.xcconfig`. Run `./build.sh --rollback` to swap back to the previous installed app. This does not revert user settings.

## Architecture

```
MacRight+.app (Host App — SwiftUI settings UI)
└── Contents/PlugIns/
    └── FinderSyncExtension.appex (Finder Sync Extension — context menu)
```

- **Host App**: Displays extension status, provides settings UI, guides users to enable the extension
- **Extension**: Registers with Finder via `FIFinderSync`, builds context menu, handles file creation and terminal launching
- **Communication**: An atomically saved local configuration read when the menu opens

For detailed architecture, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Tech Stack

| Component | Technology |
|-----------|-----------|
| Language | Swift 5.9+ |
| Host App UI | SwiftUI |
| Extension | FinderSync framework (AppKit) |
| Build | `swiftc` CLI + shell script (no Xcode required) |
| File Templates | Minimal Office Open XML (ZIP-based) |
| Dependencies | None (pure Apple frameworks) |

## Development

See the full [Development Guide](docs/DEVELOPMENT.md) for:

- Environment setup
- Build system details
- Debugging techniques
- How to add new file types or menu items
- App Sandbox & entitlements
- Packaging & distribution

### Quick Start

```bash
# Build and install
./build.sh

# View extension logs
log stream --predicate 'subsystem == "com.macright.app.FinderSyncExtension"'

# Check extension registration
pluginkit -m -p com.apple.FinderSync
```

## Known Limitations

- **Submenus** — Switch a group to inline mode if your macOS version dismisses submenus prematurely.
- **System directories** — Sandbox restrictions prevent file creation in system directories like `/Users` or `/Applications`. This is expected macOS behavior.
- **Ad-hoc signing** — Without a Developer ID, other users need to right-click → Open to bypass Gatekeeper on first launch.

## License

[MIT](LICENSE)

Based on [AgentBuff/MacRight](https://github.com/AgentBuff/MacRight). The original MIT license and copyright notices are preserved.

## Acknowledgments

Built with Swift and Apple's FinderSync framework. No third-party dependencies.
