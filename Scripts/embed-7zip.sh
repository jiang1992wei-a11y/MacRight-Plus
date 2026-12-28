#!/bin/bash
# 仅构建时下载官方 ARM64 发行包。运行时不依赖 Homebrew、PATH 或网络。
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
contents=${1:?Missing bundle Contents path}
cache="$root/build/dependencies"
file=7z2606-mac.tar.xz
digest=b6f17920b4240940461dac8ef4009891881ac44d2a5ead625ede2ec8472185dd
mkdir -p "$cache" "$contents/MacOS" "$contents/Resources/7-Zip"
archive="$cache/$file"
tmp=$(mktemp -d "$cache/prepare.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
verify_7zip() {
  [[ "$(/usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d' ' -f1)" = "$digest" ]]
}
if [[ ! -f "$archive" ]] || ! verify_7zip "$archive"; then
  echo '==> Downloading 7-Zip 26.06 for Apple Silicon...'
  /usr/bin/curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --retry 2 \
    "https://github.com/ip7z/7zip/releases/download/26.06/$file" -o "$tmp/$file"
  verify_7zip "$tmp/$file" || { echo "Invalid 7-Zip SHA-256" >&2; exit 1; }
  mv "$tmp/$file" "$archive"
fi
/usr/bin/tar -xf "$archive" -C "$tmp" 7zz
[[ "$(lipo -archs "$tmp/7zz")" = arm64 ]]
# 命令行回归测试没有沙盒宿主，直接使用校验后的发行包原件。
if [[ "${2:-}" != --test ]]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --entitlements "$root/Scripts/7zz.entitlements" "$tmp/7zz"
fi
/usr/bin/install -m 755 "$tmp/7zz" "$contents/MacOS/7zz"
/usr/bin/codesign --verify --strict "$contents/MacOS/7zz"
/usr/bin/install -m 644 "$root"/ThirdParty/7-Zip/*.txt "$contents/Resources/7-Zip/"
