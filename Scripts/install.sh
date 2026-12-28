#!/bin/bash
# build.sh 持有安装锁。应用与临时目录位于同一卷，移动无需二次复制。
set -euo pipefail
umask 077
DEST=/Applications/MacRight+.app
LEGACY=/Applications/MacRight.app
STATE="/Applications/.MacRight-$(id -u)"
PLUGIN=Contents/PlugIns/FinderSyncExtension.appex
ID=com.macright.app.FinderSyncExtension
PENDING="$STATE/pending"
PREVIOUS="$STATE/previous"
INSTALL_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prepare-install.swift"

host_running() {
  local app="${1//+/[+]}"
  pgrep -f "^${app}/Contents/MacOS/MacRight( |$)" >/dev/null
}

prepare_host() {
  local app=$1
  if host_running "$app"; then
    xcrun swift -sdk "${MACRIGHT_INSTALL_SDK:-$(xcrun --sdk macosx --show-sdk-path)}" "$INSTALL_HELPER" "$app" || return 1
    if host_running "$app"; then
      echo "MacRight+ 仍在运行，已停止安装。" >&2
      return 1
    fi
  fi
}

stop_extension() {
  pkill -f '^/Applications/MacRight[+]?[.]app/Contents/PlugIns/FinderSyncExtension[.]appex/Contents/MacOS/FinderSyncExtension( |$)' || true
}

verify_bundle() {
  [[ -x "$1/Contents/MacOS/MacRight" && -x "$1/$PLUGIN/Contents/MacOS/FinderSyncExtension" ]]
  [[ "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" == com.macright.app ]]
  [[ "$(plutil -extract CFBundleIdentifier raw "$1/$PLUGIN/Contents/Info.plist")" == "$ID" ]]
  codesign --verify --deep --strict "$1"
}

# Finder 可能保留旧的宿主连接。先让它卸载旧扩展，再移动应用。
detach_extension() {
  touch "$PENDING/detaching"
  pluginkit -e ignore -i "$ID" || true
  sleep 2
  pluginkit -r "$DEST/$PLUGIN" || true
  sleep 1
}

activate() {
  pluginkit -a "$DEST/$PLUGIN"
  open "$DEST"
  local attempt registration
  for attempt in {1..12}; do
    sleep 1
    registration=$(pluginkit -mv -i "$ID" || true)
    # 注册和应用启动都是异步的。过早启用可能在记录更新后仍为停用。
    [[ "$registration" == *"$DEST/$PLUGIN"* ]] || continue
    if [[ "$registration" != "+"* ]]; then
      case "$attempt" in
        1|2|4|8|11) pluginkit -e use -i "$ID" || true ;;
      esac
    elif pgrep -f '^/Applications/MacRight[+]?[.]app/Contents/MacOS/MacRight( |$)' >/dev/null; then
      return 0
    fi
  done
  echo "MacRight+ launch or extension activation failed: $registration" >&2
  return 1
}

recover() {
  [[ -d "$PENDING" ]] || return 0
  if [[ -f "$PENDING/verified" ]]; then
    if [[ -d "$PENDING/old" && ! -f "$PENDING/same-version" ]]; then
      rm -rf "$PREVIOUS"
      mv "$PENDING/old" "$PREVIOUS"
    fi
  elif [[ -d "$PENDING/old" ]]; then
    echo "==> Restoring interrupted installation..."
    if [[ -d "$DEST" ]]; then prepare_host "$DEST" || return 1; detach_extension; fi
    stop_extension
    if [[ -d "$DEST" ]]; then mv "$DEST" "$PENDING/failed"; fi
    mv "$PENDING/old" "$DEST"
    activate
  elif [[ -f "$PENDING/detaching" && -d "$DEST" ]]; then
    # 在旧版被移动之前中断，仍须恢复其注册状态。
    activate
  elif [[ -f "$PENDING/first" && ! -d "$PENDING/new.app" && -d "$DEST" ]]; then
    prepare_host "$DEST" || return 1
    stop_extension
    pluginkit -r "$DEST/$PLUGIN" 2>/dev/null || true
    mv "$DEST" "$PENDING/failed"
  fi
  rm -rf "$PENDING"
}

finish_install() {
  local status=$?
  trap - EXIT HUP INT TERM
  recover
  exit "$status"
}

install_main() {
  local source=$1
  if [[ ! -e "$STATE" ]]; then mkdir -m 700 "$STATE"; fi
  [[ -d "$STATE" && ! -L "$STATE" && -O "$STATE" && ! -L "$DEST" ]] || exit 1
  recover
  if [[ "$source" == --rollback ]]; then
    if [[ ! -d "$PREVIOUS" ]]; then echo "No previous MacRight+ version available" >&2; exit 1; fi
    source="$PREVIOUS"
  fi
  echo "==> Staging and verifying MacRight+..."
  mkdir "$PENDING"
  trap finish_install EXIT
  trap 'exit 1' HUP INT TERM
  ditto "$source" "$PENDING/new.app"
  verify_bundle "$PENDING/new.app"
  if [[ -d "$DEST" ]]; then prepare_host "$DEST" || return 1; fi
  if [[ "$source" != "$PREVIOUS" ]]; then pluginkit -r "$source/$PLUGIN" 2>/dev/null || true; fi
  # 仅迁移本项目旧版，避免同一个 Finder 扩展被两个应用同时注册。
  if [[ ! -e "$DEST" && -d "$LEGACY" && ! -L "$LEGACY" ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw "$LEGACY/Contents/Info.plist")" == com.macright.app ]]
    verify_bundle "$LEGACY"
    prepare_host "$LEGACY" || return 1
    stop_extension
    pluginkit -r "$LEGACY/$PLUGIN" 2>/dev/null || true
    touch "$PENDING/legacy"
    mv "$LEGACY" "$DEST"
  fi
  if [[ -d "$DEST" ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist")" == com.macright.app ]]
    if [[ -d "$PREVIOUS" && "$source" != "$PREVIOUS" && ! -f "$PENDING/legacy" ]] &&
       [[ "$(plutil -extract CFBundleVersion raw "$DEST/Contents/Info.plist")" == "$(plutil -extract CFBundleVersion raw "$PENDING/new.app/Contents/Info.plist")" ]] &&
       [[ "$(plutil -extract CFBundleShortVersionString raw "$DEST/Contents/Info.plist")" == "$(plutil -extract CFBundleShortVersionString raw "$PENDING/new.app/Contents/Info.plist")" ]]; then
      touch "$PENDING/same-version"
    fi
    detach_extension
    stop_extension
    # 防止确认后又被双击唤起。如有新进程，由退出陷阱恢复原有注册。
    if host_running "$DEST"; then echo "MacRight+ 已重新启动，安装已取消。" >&2; return 1; fi
    mv "$DEST" "$PENDING/old"
  else
    touch "$PENDING/first"
  fi
  mv "$PENDING/new.app" "$DEST"
  verify_bundle "$DEST"
  activate
  touch "$PENDING/verified"
  echo "==> Installed and enabled: $DEST"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then install_main "$1"; fi
