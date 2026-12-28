#!/bin/bash
# 随主程序签名的应用专属 XPC 服务，无需安装守护进程或提权。
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
contents=${1:?Missing bundle Contents path}
sdk=${2:-${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}}
# Xcode 的主程序 Info.plist 可能尚未生成。命令行构建显式传入标签覆盖后的版本。
version=${3:-${MARKETING_VERSION:?Missing marketing version}}
build=${4:-${CURRENT_PROJECT_VERSION:?Missing build number}}
bundle="$contents/XPCServices/DiskImages.xpc"
mkdir -p "$bundle/Contents/MacOS"
cp "$root/ImageService/Info.plist" "$bundle/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$bundle/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build" "$bundle/Contents/Info.plist"
swiftc -sdk "$sdk" -target arm64-apple-macosx13.0 -O -module-name DiskImages \
    "$root/MacRight/ImageInterface.swift" "$root/MacRight/ArchiveTypes.swift" \
    "$root/Shared/ArchiveScratch.swift" "$root/MacRight/DiskImageEngine.swift" "$root/ImageService/Service.swift" \
    -o "$bundle/Contents/MacOS/DiskImages"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$bundle"
codesign --verify --strict "$bundle"
