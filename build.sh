#!/bin/bash
set -euo pipefail

TARGET=arm64-apple-macosx13.0

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
# 某些 Command Line Tools 缺少新版 SDK 的 SwiftUIMacros 插件。
# 实际展开 @State，避免仅凭 SDK 版本判断兼容性。
supports_swiftui() {
  swiftc -sdk "$1" -target "$TARGET" -typecheck - <<'SWIFT'
import SwiftUI
struct Probe: View {
    @State private var enabled = false
    var body: some View { Toggle("Test", isOn: $enabled) }
}
SWIFT
}

select_sdk() {
  local preferred candidate
  preferred=$(xcrun --sdk macosx --show-sdk-path) || return 1
  if supports_swiftui "$preferred" 2>/dev/null; then
    echo "$preferred"
    return 0
  fi

  echo "==> Default SDK failed SwiftUI check: $preferred. Trying alternatives..." >&2
  while IFS= read -r candidate; do
    [[ -d "$candidate" && ! -L "$candidate" && ! "$candidate" -ef "$preferred" ]] || continue
    [[ -f "$candidate/SDKSettings.plist" ]] || continue
    if supports_swiftui "$candidate" 2>/dev/null; then
      echo "$candidate"
      return 0
    fi
  done < <(printf '%s\n' "$(dirname "$preferred")"/MacOSX[0-9]*.sdk | sort -Vr)

  echo "No compatible macOS SDK found. Check Xcode or Command Line Tools. Default SDK diagnostics:" >&2
  supports_swiftui "$preferred" >&2 || true
  return 1
}

install_macright() {
  local cache="$HOME/Library/Caches/com.macright.installer"
  mkdir -p "$cache"
  MACRIGHT_INSTALL_SDK="${SDK_PATH:-}" /usr/bin/lockf -t 0 "$cache/install.lock" /bin/bash "$PROJECT_DIR/Scripts/install.sh" "$1"
}

if [[ "${1:-}" == "--rollback" ]]; then
  install_macright --rollback
  exit 0
fi

SDK_PATH=$(select_sdk)
echo "==> Using SDK: $SDK_PATH"
SWIFT_FLAGS=(-sdk "$SDK_PATH" -target "$TARGET")
ARCHIVE_SOURCES=(
  "$PROJECT_DIR/MacRight/ArchiveTypes.swift"
  "$PROJECT_DIR/MacRight/ArchiveEngine.swift"
  "$PROJECT_DIR/MacRight/ArchiveModel.swift"
  "$PROJECT_DIR/MacRight/ArchiveQueue.swift"
  "$PROJECT_DIR/MacRight/ArchiveBrowser.swift"
  "$PROJECT_DIR/MacRight/ArchiveCatalog.swift"
  "$PROJECT_DIR/MacRight/ArchiveDrop.swift"
  "$PROJECT_DIR/MacRight/ArchiveAssociations.swift"
  "$PROJECT_DIR/MacRight/ImageInterface.swift"
  "$PROJECT_DIR/MacRight/DiskImageClient.swift"
  "$PROJECT_DIR/MacRight/DiskImageEngine.swift"
  "$PROJECT_DIR/MacRight/MountedContents.swift"
)

if [[ "${1:-}" == --test ]]; then
  TMPDIR=${TMPDIR:-/tmp}
  TEST_DIR=$(mktemp -d "${TMPDIR%/}/MacRightTests.XXXXXX")
  trap 'rm -rf "$TEST_DIR"' EXIT
  cp -R "$PROJECT_DIR/FinderSyncExtension/Resources/Templates" "$TEST_DIR/"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR/Shared/Constants.swift" "$PROJECT_DIR/Shared/Preferences.swift" "$PROJECT_DIR/Shared/Backup.swift" "$PROJECT_DIR/Shared/MenuPresentation.swift" "$PROJECT_DIR/Shared/ArchiveRequest.swift" "$PROJECT_DIR/FinderSyncExtension/MenuCache.swift" "$PROJECT_DIR/FinderSyncExtension/Actions/FileCreator.swift" \
    "$PROJECT_DIR/MacRight/MenuOverview.swift" "$PROJECT_DIR/Tests/main.swift" -o "$TEST_DIR/test"
  "$TEST_DIR/test" "$TEST_DIR" "$PROJECT_DIR"
  /bin/bash "$PROJECT_DIR/Scripts/embed-7zip.sh" "$TEST_DIR/Contents" --test
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR/Shared/ArchiveScratch.swift" "$PROJECT_DIR/MacRight/ArchiveTypes.swift" "$PROJECT_DIR/MacRight/ArchiveEngine.swift" \
    "$PROJECT_DIR/Tests/ArchiveEngineTests.swift" -o "$TEST_DIR/archives"
  "$TEST_DIR/archives" "$TEST_DIR/Contents/MacOS/7zz"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR/Shared/ArchiveScratch.swift" "$PROJECT_DIR/MacRight/ArchiveTypes.swift" "$PROJECT_DIR/MacRight/ArchiveEngine.swift" \
    "$PROJECT_DIR/MacRight/MountedContents.swift" "$PROJECT_DIR/Tests/MountedContentsTests.swift" -o "$TEST_DIR/mounted"
  "$TEST_DIR/mounted"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR/Shared/ArchiveScratch.swift" "$PROJECT_DIR/MacRight/ArchiveTypes.swift" "$PROJECT_DIR/MacRight/DiskImageEngine.swift" \
    "$PROJECT_DIR/Tests/DiskImageTests.swift" -o "$TEST_DIR/images"
  "$TEST_DIR/images"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR"/Shared/*.swift "${ARCHIVE_SOURCES[@]}" \
    "$PROJECT_DIR/Tests/ArchiveQueueTests.swift" -o "$TEST_DIR/queue"
  "$TEST_DIR/queue" "$TEST_DIR/Contents/MacOS/7zz"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR"/Shared/*.swift "${ARCHIVE_SOURCES[@]}" \
    "$PROJECT_DIR/Tests/ArchiveBrowserTests.swift" -o "$TEST_DIR/browser"
  "$TEST_DIR/browser"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR"/Shared/*.swift "${ARCHIVE_SOURCES[@]}" \
    "$PROJECT_DIR/MacRight/Views/ArchiveDragSource.swift" "$PROJECT_DIR/Tests/ArchiveDragTests.swift" -o "$TEST_DIR/drag"
  "$TEST_DIR/drag" "$TEST_DIR/Contents/MacOS/7zz"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR"/Shared/*.swift "${ARCHIVE_SOURCES[@]}" \
    "$PROJECT_DIR/MacRight/Views/ArchiveQuickLook.swift" "$PROJECT_DIR/Tests/ArchiveInteractionTests.swift" -o "$TEST_DIR/interactions"
  "$TEST_DIR/interactions" "$TEST_DIR/Contents/MacOS/7zz"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR/Shared/ArchiveScratch.swift" "$PROJECT_DIR/Tests/ArchiveScratchTests.swift" -o "$TEST_DIR/scratch"
  "$TEST_DIR/scratch"
  swiftc "${SWIFT_FLAGS[@]}" -typecheck "$PROJECT_DIR/Scripts/prepare-install.swift"
  swiftc "${SWIFT_FLAGS[@]}" "$PROJECT_DIR"/Shared/*.swift "$PROJECT_DIR/MacRight/ArchiveAssociations.swift" \
    "$PROJECT_DIR/Tests/ArchiveAssociationTests.swift" -o "$TEST_DIR/associations"
  "$TEST_DIR/associations" "$PROJECT_DIR/MacRight/Info.plist"
  bash "$PROJECT_DIR/Tests/install.sh" "$TEST_DIR"
  exit 0
fi

VERSION=$(awk '/^MARKETING_VERSION / {print $3}' "$PROJECT_DIR/Version.xcconfig")
BUILD_NUMBER=$(awk '/^CURRENT_PROJECT_VERSION / {print $3}' "$PROJECT_DIR/Version.xcconfig")
if [[ -n "${1:-}" ]]; then VERSION=${1#v}; fi
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
  echo "Invalid version, expected x.y.z and a positive build number" >&2
  exit 1
fi
echo "==> MacRight+ $VERSION ($BUILD_NUMBER)"
BUILD_DIR="$PROJECT_DIR/build"
APP="$BUILD_DIR/MacRight+.app"
PLUGIN=Contents/PlugIns/FinderSyncExtension.appex
APP_DIR="$APP/Contents"
EXT_DIR="$APP/$PLUGIN/Contents"

rm -rf "$APP"
echo "==> Creating bundle structure..."
mkdir -p "$APP_DIR/MacOS" "$APP_DIR/Resources"
mkdir -p "$EXT_DIR/MacOS" "$EXT_DIR/Resources/Templates"

HOST_SOURCES=(
  "$PROJECT_DIR/Shared/ArchiveRequest.swift"
  "$PROJECT_DIR/Shared/ArchiveScratch.swift"
  "${ARCHIVE_SOURCES[@]}"
  "$PROJECT_DIR/MacRight/Views/ArchiveView.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveTasksView.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveBrowserView.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveDragSource.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveMenuBar.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveProgressPanel.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveQuickLook.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveOpeningView.swift"
  "$PROJECT_DIR/MacRight/Views/ArchiveMaintenanceView.swift"
  "$PROJECT_DIR/Shared/Constants.swift"
  "$PROJECT_DIR/Shared/Preferences.swift"
  "$PROJECT_DIR/Shared/Backup.swift"
  "$PROJECT_DIR/Shared/MenuPresentation.swift"
  "$PROJECT_DIR/MacRight/MacRightApp.swift"
  "$PROJECT_DIR/MacRight/Views/ContentView.swift"
  "$PROJECT_DIR/MacRight/Views/BackupView.swift"
  "$PROJECT_DIR/MacRight/MenuOverview.swift"
  "$PROJECT_DIR/MacRight/Views/MenuPreview.swift"
  "$PROJECT_DIR/MacRight/Views/MenuWorkspace.swift"
  "$PROJECT_DIR/MacRight/Views/SettingsView.swift"
)

EXT_SOURCES=(
  "$PROJECT_DIR/Shared/ArchiveRequest.swift"
  "$PROJECT_DIR/Shared/Constants.swift"
  "$PROJECT_DIR/Shared/Preferences.swift"
  "$PROJECT_DIR/Shared/Backup.swift"
  "$PROJECT_DIR/Shared/MenuPresentation.swift"
  "$PROJECT_DIR/FinderSyncExtension/FinderSync.swift"
  "$PROJECT_DIR/FinderSyncExtension/MenuCache.swift"
  "$PROJECT_DIR/FinderSyncExtension/Actions/FileCreator.swift"
  "$PROJECT_DIR/FinderSyncExtension/Actions/TerminalLauncher.swift"
  "$PROJECT_DIR/FinderSyncExtension/Actions/CmuxLauncher.swift"
)

echo "==> Compiling MacRight+ and Finder Sync Extension (arm64)..."
swiftc "${SWIFT_FLAGS[@]}" -O -module-name MacRight -emit-executable \
  -o "$APP_DIR/MacOS/MacRight" "${HOST_SOURCES[@]}"
swiftc "${SWIFT_FLAGS[@]}" -O -module-name FinderSyncExtension -emit-executable \
  -Xlinker -e -Xlinker _NSExtensionMain \
  -o "$EXT_DIR/MacOS/FinderSyncExtension" "${EXT_SOURCES[@]}"

echo "==> Copying resources..."
ICONSET="$BUILD_DIR/MacRight.iconset"
mkdir -p "$ICONSET"
cp "$PROJECT_DIR/MacRight/Assets.xcassets/AppIcon.appiconset/"*.png "$ICONSET/"
iconutil -c icns "$ICONSET" -o "$APP_DIR/Resources/AppIcon.icns"
for ext in docx xlsx pptx; do
  cp "$PROJECT_DIR/FinderSyncExtension/Resources/Templates/blank.$ext" "$EXT_DIR/Resources/Templates/"
done

# 与 Xcode 共用版本配置和 Info.plist。发布标签可覆盖显示版本。
for target in MacRight FinderSyncExtension; do
  if [[ $target == MacRight ]]; then
    plist="$APP_DIR/Info.plist"
    bundleID=com.macright.app
  else
    plist="$EXT_DIR/Info.plist"
    bundleID=com.macright.app.FinderSyncExtension
  fi
  cp "$PROJECT_DIR/$target/Info.plist" "$plist"
  plutil -replace CFBundleExecutable -string "$target" "$plist"
  plutil -replace CFBundleIdentifier -string "$bundleID" "$plist"
  plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$plist"
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$plist"
  plutil -insert NSPrincipalClass -string NSApplication "$plist"
  plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$plist"
done
plutil -insert CFBundleIconFile -string AppIcon.icns "$APP_DIR/Info.plist"
plutil -insert NSHighResolutionCapable -bool YES "$APP_DIR/Info.plist"
plutil -insert CFBundleDevelopmentRegion -string en "$EXT_DIR/Info.plist"
plutil -insert CFBundleSupportedPlatforms -json '["MacOSX"]' "$EXT_DIR/Info.plist"
plutil -replace NSExtension.NSExtensionPrincipalClass -string FinderSyncExtension.FinderSync "$EXT_DIR/Info.plist"
echo -n "APPL????" > "$APP_DIR/PkgInfo"

echo "==> Signing and verifying..."
/bin/bash "$PROJECT_DIR/Scripts/embed-7zip.sh" "$APP_DIR"
/bin/bash "$PROJECT_DIR/Scripts/embed-images.sh" "$APP_DIR" "$SDK_PATH" "$VERSION" "$BUILD_NUMBER"
codesign --force --sign - --entitlements "$PROJECT_DIR/FinderSyncExtension/FinderSyncExtension.entitlements" "$APP/$PLUGIN"
codesign --force --sign - --entitlements "$PROJECT_DIR/MacRight/MacRight.entitlements" "$APP"
codesign --verify --deep --strict "$APP"

if [[ "${CI:-}" == true ]]; then
  echo "==> Build verified: $APP"
  exit 0
fi

install_macright "$APP"
