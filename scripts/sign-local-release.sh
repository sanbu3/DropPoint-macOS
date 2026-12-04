#!/bin/bash
set -euo pipefail

if [[ $# != 1 || ! -d "$1" ]]; then
    echo "用法: $0 /path/to/DropPoint.app" >&2
    exit 2
fi

app="$1"
installed=/Applications/DropPoint.app
script_dir=$(cd "$(dirname "$0")" && pwd)
if [[ -e "$installed" && "$app" -ef "$installed" ]]; then
    echo "请签名单独构建的应用，避免覆盖正在使用的签名。" >&2
    exit 2
fi
identity="${DROPPOINT_SIGNING_IDENTITY:-}"
if [[ -z "$identity" && -d "$installed" ]]; then
    identity=$(/usr/bin/codesign -dvv "$installed" 2>&1 | /usr/bin/sed -n 's/^Authority=//p' | /usr/bin/head -n 1)
fi
if [[ -z "$identity" || "$identity" == "-" ]]; then
    echo "请通过 DROPPOINT_SIGNING_IDENTITY 指定有效的 Apple 签名身份。" >&2
    exit 1
fi

/usr/bin/codesign --force --options runtime --sign "$identity" "$app"
"$script_dir/install-local-update.sh" --check "$app"
