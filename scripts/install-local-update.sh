#!/bin/bash
set -euo pipefail

check_only=false
allow_signing_change=false
case "${1:-}" in
    --check) check_only=true; shift ;;
    --allow-signing-change) allow_signing_change=true; shift ;;
esac
if [[ $# != 1 || ! -d "$1" ]]; then
    echo "用法: $0 [--check | --allow-signing-change] /path/to/DropPoint.app" >&2
    exit 2
fi

installed=/Applications/DropPoint.app
bundle_id=io.github.sanbu3.droppoint.macos
plist_buddy=/usr/libexec/PlistBuddy
if [[ -e "$installed" && "$1" -ef "$installed" ]]; then
    echo "请选择单独构建的安装包。" >&2
    exit 2
fi
if [[ "$("$plist_buddy" -c 'Print CFBundleIdentifier' "$1/Contents/Info.plist")" != "$bundle_id" ]]; then
    echo "安装包的 Bundle ID 不匹配。" >&2
    exit 1
fi

/usr/bin/codesign --verify --deep --strict "$1"
if [[ -d "$installed" ]]; then
    requirement=$(/usr/bin/codesign -d -r- "$installed" 2>&1 | /usr/bin/sed -n 's/^designated => //p')
    if [[ -z "$requirement" ]] || ! /usr/bin/codesign --verify --all-architectures -R "=$requirement" "$1" 2>/dev/null; then
        if ! "$allow_signing_change"; then
            echo "新版未通过旧版签名身份检查，安装已中止。请用与旧版相同的身份重新签名。" >&2
            exit 1
        fi
        echo "正在迁移签名身份，macOS 可能要求重新授予权限。" >&2
    else
        echo "新版符合当前安装版的签名要求。"
    fi
fi
if "$check_only"; then exit 0; fi

if /usr/bin/pgrep -f '^/Applications/DropPoint\.app/Contents/MacOS/DropPoint([[:space:]]|$)' >/dev/null; then
    echo "请先退出正在运行的 DropPoint。" >&2
    exit 1
fi

stage=$(mktemp -d /Applications/.DropPoint-update.XXXXXX)
next="$stage/DropPoint.app"
previous="$stage/Previous-DropPoint.app"
archive=""
cleanup() {
    if [[ -d "$previous" ]]; then
        if [[ ! -e "$installed" ]]; then mv "$previous" "$installed"; fi
        if [[ -n "$archive" ]]; then echo "旧版备份: $archive"; fi
    fi
    if [[ -d "$next" ]]; then /usr/bin/trash "$next"; fi
    if [[ ! -d "$previous" ]]; then rmdir "$stage"; fi
}
trap cleanup EXIT

/usr/bin/ditto --norsrc --noextattr "$1" "$next"
/usr/bin/codesign --verify --deep --strict "$next"
if [[ -d "$installed" ]]; then
    backup_root="$HOME/Library/Application Support/DropPoint/Update Backups"
    mkdir -p "$backup_root"
    backup=$(mktemp -d "$backup_root/update.XXXXXX")
    /usr/bin/ditto -c -k --keepParent "$installed" "$backup/Previous-DropPoint.zip"
    /usr/bin/unzip -tq "$backup/Previous-DropPoint.zip"
    archive="$backup/Previous-DropPoint.zip"
    mv "$installed" "$previous"
fi
mv "$next" "$installed"
if ! /usr/bin/open "$installed"; then
    mv "$installed" "$next"
    exit 1
fi
if [[ -n "$archive" ]]; then
    /usr/bin/trash "$previous"
    echo "旧版备份: $archive"
fi
