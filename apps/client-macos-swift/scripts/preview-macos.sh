#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
preview_app="$build_dir/preview/Gday Meetings UI Preview.app"
require_stopped_app "$preview_app"
/bin/bash "$client_dir/scripts/build-macos.sh"
mkdir -p "$(dirname "$preview_app")"
/usr/bin/ditto "$app_path" "$preview_app"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.gdaymeetings.macos.preview' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName Gday Meetings UI Preview' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :GdayUIPreview bool true' "$preview_app/Contents/Info.plist"
preview_revision="${GDAY_BUILD_REVISION:-$(git -C "$client_dir" rev-parse --short HEAD 2>/dev/null || printf 'local')}"
/usr/libexec/PlistBuddy -c "Add :GdayPreviewRevision string $preview_revision" "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :GdayPreviewBuiltAt string $(date -u '+%Y-%m-%d %H:%M UTC')" "$preview_app/Contents/Info.plist"
source "$(dirname "${BASH_SOURCE[0]}")/codesign-identity.sh"
identity=$(gday_codesign_identity)
/usr/bin/codesign --force --sign "$identity" "$preview_app"
/usr/bin/codesign --verify --strict "$preview_app"
printf 'UI preview ready: %s\n' "$preview_app"
