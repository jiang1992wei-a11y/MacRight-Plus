# MacRight+

![MacRight+](MacRight/Assets.xcassets/AppIcon.appiconset/icon_128x128.png)

> Extend macOS Finder right-click menu with quick file creation and terminal access.

[中文文档](README_CN.md)

---

macOS has long lacked a built-in "New File" option in Finder's context menu — something Windows users take for granted. **MacRight+** fills this gap with a lightweight Finder Sync Extension.

## Features

- **Archive tools** — Create and extract ZIP, 7Z, TAR, TAR.GZ, TAR.BZ2 and TAR.XZ. RAR is extraction-only. ZIP and 7Z support AES-256.
- **Archive browser** — Search paths, extract selected items, convert archives and test integrity.
- **Disk images** — Create, browse, extract, verify, mount and eject DMG and ISO images. DMG supports AES-256.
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

Right-click a single archive to browse its contents. Selection persists across folders and searches. Select All applies to the entire archive. Integrity tests produce no extracted files. Format conversion repacks all entries into a new archive and needs local staging space. The source password is independent of the output password. Enable password protection to encrypt the new archive.

Saving menu or archive preferences upgrades older configurations to schema v6. Export settings before upgrading if you plan to restore them in older versions.

## Drag and drop, Quick Look and batch controls

- Drop files from Finder onto the main window. Items from one folder default to compression, archives to extraction and a single DMG or ISO to image browsing. Review the options before starting. A single archive respects the selected preview or conversion mode.
- In the archive browser, click a filename and press Space or click the eye icon to preview a file up to 64 MiB. Enter a password first for encrypted contents. The info button shows item counts, expanded and selected sizes, and available compression, volume and encryption details.
- Search across paths and replace, extend or reduce your selection using the matches. Drag a row handle or **拖出所选** to Finder. Each drag accepts up to 256 separate items. Descendants inside selected folders do not count toward that limit. Use **提取所选项目** for larger selections.
- Pause, resume, cancel or retry failed jobs in the task center. Image creation can be paused only while queued. Confirm cancellation and retries, then enter any required passwords separately.
- While MacRight+ is running, click its menu bar icon to manage tasks, open settings or quit. Enable progress text next to the icon under Archive Preferences → Tasks.
- Direct extraction and Finder quick compression run temporarily when the main window is closed. After you cancel the destination picker or the last task ends and the panel closes, MacRight+ quits and its menu bar icon disappears. Open settings or the task center to keep the app running.

## Default apps and double-click extraction

In Archive Preferences, enable individual types or choose **全部关联** to associate all ten archive types. macOS may ask for confirmation for each type. DMG and ISO are separate opt-ins. **恢复原有默认应用** restores recorded handlers only for types that still open in MacRight+.

Double-clicking an archive in the default mode or choosing **解压到同名文件夹** in Finder opens the destination picker directly, even if the source folder was previously authorized. Confirm to extract into a matching folder in the background, or cancel to skip the job. You can also extract in place, preview the contents or review the extraction options each time. Clear saved folder access in Archive Preferences.

Direct extraction and Finder’s **快速压缩为 ZIP** run without opening Settings or adding a running app icon to the Dock. A movable progress panel appears near the top right of the screen containing the pointer. Use it to pause, resume, cancel, enter passwords or retry failed jobs. The panel hides after success or cancellation. Closing it leaves running jobs available in the task center.

TAR.GZ, TAR.BZ2 and TAR.XZ share system file types with GZ, BZ2 and XZ respectively. MacRight+ handles both TAR archives and single compressed files. Use the context menu or file picker for the first part of a split archive. The app does not claim the generic `.001` extension.

## Large files and recovery

MacRight+ checks free space on the volumes used by a task. Compression estimates are advisory when the output size is unknown. Password retries reuse a verified, unchanged archive copy within the same task. The task center keeps the last 100 completed, failed or cancelled jobs. Retrying a job reveals only the new results.

In Archive Preferences, add or remove individual folder grants and review interrupted tasks. The app reclaims registered work in its private temporary directory at startup. Cleanup elsewhere requires confirmation and checks the directory identity and active lock.

When installing or rolling back with `build.sh` while version 1.5.1 or later is running, you can wait for ongoing tasks, cancel the upgrade or cancel the tasks and upgrade. Resume paused jobs and provide pending passwords in the task center. For manual upgrades, finish your tasks and quit the app first.

## Disk images

Create a compressed read-only, uncompressed read-only or read/write DMG. Read/write images include about 64 MiB of extra space. ISO images use ISO 9660 and Joliet and are read-only without encryption.

Right-click a single image to browse and extract files. For encrypted DMGs or file systems that cannot be read directly, mount the image and choose the mounted volume in the browser. macOS may request access to the volume. Mounted extraction skips links, special files and system volume metadata. Verification checks structure and readability for ISOs and images without embedded checksums. Eject the volume from the image browser when done.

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

- **Menu** — Click group headings to expand or collapse them. Counts show enabled items out of the group total. Click an item name to edit it or use the ellipsis menu to rename, reorder or move it. Names must be unique.
- **Groups** — Choose inline sections or one level of submenus. Removing a group moves its entries to the top level.
- **Templates** — Enter a menu title and filename, then type text or import a local file. The app stores a copy, including binary content.
- **Applications** — Choose an installed app to open the selected item or its containing folder. Removing an entry leaves the app installed.
- **General** — Choose a terminal, toggle menu icons and automatic selection of new files and folders, or reset the layout while retaining custom apps and templates.

## Menu workspace

Drag a group icon or an item handle to reorder. Drop an item on a group heading to move it into the group or on the bottom target to return it to the top level. Searching and filtering by state temporarily expand matching groups and suspend reordering. Batch actions affect visible selections only. Collapsing a group leaves Finder unchanged. Disabling a group preserves individual switches.

Open Finder Preview to try sample files, archives, disk images or custom filenames. It uses the same six selection contexts and filename rules as Finder. All selected files must match the configured extensions. Group filters also apply to children. Use the item or group editor to change visibility or choose an icon. Installed applications use their own icons by default. Imported thumbnails are embedded in configuration backups. General settings include System, Light and Dark appearance.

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
