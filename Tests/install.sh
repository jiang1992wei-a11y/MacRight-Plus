#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/../Scripts/install.sh"
STATE="$1/transactions"
DEST="$1/Installed.app"
LEGACY="$1/Legacy.app"
PENDING="$STATE/pending"
PREVIOUS="$STATE/previous"
mkdir -p "$STATE" "$1/Source.app"
echo next > "$1/Source.app/version"
stop_extension() { :; }
host_running() { return 1; }
sleep() { :; }
# 模拟注册延迟和首次启用未生效，必须等到安装路径下的记录真正变为 +。
(
  open() { :; }
  pgrep() { return 0; }
  pluginkit() {
    case "$1" in
      -mv)
        if [[ ! -f "$STATE/registered" ]]; then
          touch "$STATE/registered"
        elif [[ -f "$STATE/retried" ]]; then
          echo "+ $ID $DEST/$PLUGIN"
        else
          echo "- $ID $DEST/$PLUGIN"
        fi ;;
      -e)
        [[ -f "$STATE/registered" ]] || exit 1
        if [[ -f "$STATE/requested" ]]; then touch "$STATE/retried"; fi
        touch "$STATE/requested" ;;
    esac
  }
  activate
  [[ -f "$STATE/retried" ]]
)
echo 'PASS: delayed extension registration and enable retry'
pluginkit() { echo "$*" >> "$STATE/commands"; }
plutil() { echo com.macright.app; }
verify_bundle() { test -f "$1/version"; }
activate() { [[ "$(cat "$DEST/version")" != failing ]]; }
(install_main "$1/Source.app")
[[ "$(cat "$DEST/version")" == next ]]
# 拒绝、超时或有新任务时，不能先拆扩展，也不能覆盖安装包。
cp "$STATE/commands" "$STATE/before-stop"
set +e
(set -e; prepare_host() { return 1; }; install_main "$1/Source.app")
blocked=$?
set -e
[[ $blocked != 0 && ! -e "$PENDING" && "$(cat "$DEST/version")" == next ]]
cmp "$STATE/commands" "$STATE/before-stop"
echo 'PASS: interrupted or refused quit keeps application, registration and tasks untouched'
echo failing > "$1/Source.app/version"
set +e
(set -e; install_main "$1/Source.app")
status=$?
set -e
[[ $status != 0 && "$(cat "$DEST/version")" == next ]]
echo newest > "$1/Source.app/version"
(install_main "$1/Source.app")
[[ "$(cat "$DEST/version")" == newest && "$(cat "$PREVIOUS/version")" == next ]]
set +e
(set -e; prepare_host() { return 1; }; install_main --rollback)
blocked=$?
set -e
[[ $blocked != 0 && "$(cat "$DEST/version")" == newest && "$(cat "$PREVIOUS/version")" == next ]]
echo 'PASS: rollback also waits for normal application shutdown'
(install_main --rollback)
[[ "$(cat "$DEST/version")" == next && "$(cat "$PREVIOUS/version")" == newest ]]
mkdir "$PENDING"
mv "$DEST" "$PENDING/old"
recover
[[ "$(cat "$DEST/version")" == next ]]
grep -q -- "-e ignore -i $ID" "$STATE/commands"
grep -q -- "-r $DEST/$PLUGIN" "$STATE/commands"
mkdir "$PENDING"
touch "$PENDING/detaching"
recover
[[ ! -d "$PENDING" && "$(cat "$DEST/version")" == next ]]
echo 'PASS: simulated initial install, failed activation, upgrade, rollback, interruption'

# Migration from MacRight.app to MacRight+.app must preserve the previous build.
mv "$DEST" "$LEGACY"
(install_main "$1/Source.app")
[[ ! -e "$LEGACY" && "$(cat "$DEST/version")" == newest && "$(cat "$PREVIOUS/version")" == next ]]
echo 'PASS: MacRight to MacRight+ bundle migration'
