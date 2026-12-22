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
stop_macright() { :; }
sleep() { :; }
pluginkit() { echo "$*" >> "$STATE/commands"; }
plutil() { echo com.macright.app; }
verify_bundle() { test -f "$1/version"; }
activate() { [[ "$(cat "$DEST/version")" != failing ]]; }
(install_main "$1/Source.app")
[[ "$(cat "$DEST/version")" == next ]]
echo failing > "$1/Source.app/version"
set +e
(set -e; install_main "$1/Source.app")
status=$?
set -e
[[ $status != 0 && "$(cat "$DEST/version")" == next ]]
echo newest > "$1/Source.app/version"
(install_main "$1/Source.app")
[[ "$(cat "$DEST/version")" == newest && "$(cat "$PREVIOUS/version")" == next ]]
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
