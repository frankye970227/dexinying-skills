#!/bin/bash
# Verified OSS release installation using only tools included with macOS.
set -euo pipefail

OSS_ROOT=https://dexinying-app-downloads.oss-cn-hangzhou.aliyuncs.com/mac-hot-corner
ASSET=MacHotCorner-macos-arm64.zip
MANIFEST=app-release.json
BUNDLE_ID=org.dexinying.MacHotCorner
EXECUTABLE=MacHotCorner
PRODUCT_NAME='Mac触发角'
APP_NAME="$PRODUCT_NAME.app"
VERSION=''
DESTINATION=''
ALLOW_PREVIEW=0
NO_OPEN=0
CHECK_ONLY=0
WORK=''
STAGE=''
LOCK=''
OWNS_LOCK=0
ROLLBACK_PENDING=0
NEW_INSTALLED=0
NEW_INODE=''
KEEP_STAGE=0
COMPLETED=0
QUIT_INODE=''

say() { printf '%s\n' "$*"; }
die() { printf 'Mac触发角：%s\n' "$*" >&2; exit 1; }
usage() {
    cat <<EOF
用法：bash "$0" [选项]
  --version v...         指定 OSS 上的版本标签，默认最新正式版
  --allow-preview        正式版不存在时允许查询最新已发布预览版；也可配合 --version
  --destination /绝对路径/Mac触发角.app
                        默认系统 Applications；不可写时使用用户 Applications
  --no-open             安装后不打开应用（更新时仍会正常退出旧版）
  --check               仅检查本机安装与运行状态，不联网、不改文件
  --help                显示帮助

支持 Apple Silicon、macOS 13+。仅从阿里云 OSS 的同一版本目录
获取 ZIP、app-release.json 和 SHA256SUMS。
先比较版本号和构建号。已是最新版时不下载应用包，也不改变运行状态。
已有标准位置副本会复用，不会静默安装第二份或退回旧版本。
仅在新版校验通过且需要替换时请求目标 App 正常退出，无法退出就保留原版。
不会清除隔离标记、调用 sudo、修改钥匙串、隐私权限、登录项或用户设置。
如果首次打开需要确认，请查看 macOS 的实际提示。
EOF
}

# Treat a failed process lookup as unsafe to replace a running bundle.
app_running() {
    local status=0
    pgrep -x "$EXECUTABLE" >/dev/null 2>&1 || status=$?
    [ "$status" != 1 ]
}

# A development build can share both the bundle ID and the process name.
# Match one process owned by this user, then verify both paths in AppKit.
target_state() {
    local action="$1" pid status=0
    pid="$(pgrep -x "$EXECUTABLE")" || status=$?
    if [ "$status" = 1 ]; then say stopped; return; fi
    if [ "$status" != 0 ] || ! [[ "$pid" =~ ^[0-9]+$ ]] \
        || [ "$(pgrep -x -u "$EUID" "$EXECUTABLE")" != "$pid" ]; then
        say other
        return
    fi
    osascript -l JavaScript - "$BUNDLE_ID" "$DESTINATION" "$EXECUTABLE" "$action" "$pid" <<'JXA'
ObjC.import('AppKit')
function run(args) {
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(args[0])
    if (Number(apps.count) !== 1) return 'other'
    const app = apps.objectAtIndex(0)
    if (app.processIdentifier !== Number(args[4]) ||
        ObjC.unwrap(app.bundleURL.path) !== args[1] ||
        ObjC.unwrap(app.executableURL.path) !== args[1] + '/Contents/MacOS/' + args[2]) return 'other'
    if (!app.finishedLaunching) return 'starting'
    if (args[3] === 'quit') return app.terminate ? 'requested' : 'denied'
    return 'running'
}
JXA
}

quit_for_update() {
    local state attempt inode
    if ! app_running; then return; fi
    [ -d "$DESTINATION" ] || die '另一个位置的触发角正在运行。请先正常退出该副本，本次未安装。'
    inode="$(stat -f '%d:%i' "$DESTINATION")"
    state="$(target_state quit)" || die '无法核对或退出应用。请从菜单栏正常退出后重试。'
    case "$state" in
        stopped) return ;;
        requested) ;;
        other) die '运行中的副本与安装位置不符，或有多个进程。未退出应用或覆盖原版。' ;;
        *) die '未能请求正常退出。请从菜单栏退出后重试，原版已保留。' ;;
    esac
    for ((attempt=0; attempt<60; attempt++)); do
        if ! app_running; then QUIT_INODE="$inode"; return; fi
        sleep 0.25
    done
    die '应用尚未退出。请处理保存任务或退出提示后重试，原版已保留。'
}

request_open() {
    local error
    if error="$(open "$DESTINATION" 2>&1)"; then return 0; fi
    # Launch Services can briefly retain the just-terminated process (-600).
    if [ -n "$QUIT_INODE" ] && [[ "$error" =~ -600([^0-9]|$) ]]; then
        sleep 1
        if ! app_running; then open "$DESTINATION"; return; fi
    fi
    say "$error" >&2
    return 1
}

open_and_report() {
    local state attempt
    state="$(target_state status)" || state=unknown
    case "$state" in
        running) say '已确认应用正在运行。'; return ;;
        stopped) request_open || { say '应用已安装，启动请求失败。请查看 macOS 提示。' >&2; return; } ;;
        starting) ;;
        *) say '应用已安装，运行中的副本或路径无法确认。请核对后从安装位置打开。' >&2; return ;;
    esac
    for ((attempt=0; attempt<20; attempt++)); do
        sleep 0.25
        state="$(target_state status)" || break
        if [ "$state" = running ]; then say '已确认应用正在运行。'; return; fi
    done
    say "应用已安装，尚未确认启动。请查看 macOS 提示或手动打开：$DESTINATION" >&2
}

cleanup() {
    local result=$?
    trap - EXIT
    set +e
    if [ "$result" = 0 ] && [ "$COMPLETED" = 0 ]; then result=1; fi
    if [ "$ROLLBACK_PENDING" = 1 ]; then
        say '安装未完成，正在恢复安装前状态。' >&2
        if app_running; then
            KEEP_STAGE=1
            say '应用已在运行，暂不更改应用包。请正常退出后人工恢复下方备份。' >&2
        else
            if [ "$NEW_INSTALLED" = 1 ]; then
                if [ ! -L "$DESTINATION" ] && [ -d "$DESTINATION" ] \
                    && [ "$(stat -f '%d:%i' "$DESTINATION" 2>/dev/null)" = "$NEW_INODE" ]; then
                    rm -rf "$DESTINATION" || KEEP_STAGE=1
                elif [ -e "$DESTINATION" ] || [ -L "$DESTINATION" ]; then
                    KEEP_STAGE=1
                fi
            fi
            if [ -e "$STAGE/previous.app" ]; then
                if [ ! -e "$DESTINATION" ] && [ ! -L "$DESTINATION" ]; then
                    mv "$STAGE/previous.app" "$DESTINATION" || KEEP_STAGE=1
                else
                    KEEP_STAGE=1
                fi
            fi
        fi
        if [ "$KEEP_STAGE" = 1 ]; then
            say "自动恢复未完成，保留恢复目录：${STAGE}（旧版为 previous.app）。" >&2
            result=1
        fi
    fi
    if [ "$result" != 0 ] && [ -n "$QUIT_INODE" ] && [ "$KEEP_STAGE" = 0 ] \
        && [ ! -L "$DESTINATION" ] && [ "$(stat -f '%d:%i' "$DESTINATION" 2>/dev/null)" = "$QUIT_INODE" ] \
        && ! app_running; then
        say '更新未完成，正在重新打开原版。' >&2
        request_open || say '请从原安装位置手动打开。' >&2
    fi
    if [ -n "$WORK" ] && ! rm -rf "$WORK"; then
        say "临时下载未能清理，请稍后人工检查：$WORK" >&2
    fi
    if [ -n "$STAGE" ] && [ "$KEEP_STAGE" = 0 ] && ! rm -rf "$STAGE"; then
        say "安装结果已保留；暂存目录未能清理：${STAGE}（若有旧版，位于 previous.app）。不会调用 sudo。" >&2
    fi
    if [ "$OWNS_LOCK" = 1 ]; then
        rm -f "$LOCK/pid"
        if ! rmdir "$LOCK" 2>/dev/null; then say "本次安装锁未能清理，请人工检查：$LOCK" >&2; fi
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; COMPLETED=1; exit 0 ;;
        --version|--destination)
            [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 需要参数。"
            if [ "$1" = --version ]; then VERSION="$2"; else DESTINATION="$2"; fi
            shift 2 ;;
        --allow-preview) ALLOW_PREVIEW=1; shift ;;
        --no-open) NO_OPEN=1; shift ;;
        --check) CHECK_ONLY=1; shift ;;
        *) die "未知参数：${1}（使用 --help 查看用法）。" ;;
    esac
done
valid_tag() { [[ "$1" =~ ^v[0-9][A-Za-z0-9._+-]*$ ]]; }
valid_number() { [[ "$1" =~ ^[0-9]{1,9}$ ]]; }
valid_macos() { [[ "$1" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; }
[ -z "$VERSION" ] || valid_tag "$VERSION" || die '版本必须是 v 开头的安全 Release tag。'
[ "$(uname -s)" = Darwin ] || die '仅支持 macOS。'
case "$(uname -m)" in
    arm64) ;;
    x86_64|i386)
        if [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" = 1 ]; then
            die '检测到 Rosetta 转译环境，请改用 Apple Silicon（M 系列）Mac 的原生环境重试；未下载或安装应用。'
        fi
        die '仅支持 Apple Silicon（M 系列）Mac，不支持 Intel（英特尔）Mac；未下载或安装应用。'
        ;;
    *) die '无法识别或不支持当前处理器架构；仅支持 Apple Silicon（M 系列）Mac，未下载或安装应用。' ;;
esac
SYSTEM_VERSION="$(sw_vers -productVersion)"
valid_macos "$SYSTEM_VERSION" && [ "${SYSTEM_VERSION%%.*}" -ge 13 ] || die '需要 macOS 13 或更新版本。'
for command in curl cmp plutil shasum tar unzip zipinfo codesign spctl file pgrep osascript open ditto mktemp stat; do
    command -v "$command" >/dev/null 2>&1 || die "缺少系统工具：$command"
done

SYSTEM_APP="/Applications/$APP_NAME"
USER_APP="$HOME/Applications/$APP_NAME"
if [ -z "$DESTINATION" ]; then
    if { [ -e "$SYSTEM_APP" ] || [ -L "$SYSTEM_APP" ]; } \
        && { [ -e "$USER_APP" ] || [ -L "$USER_APP" ]; }; then
        die '系统和用户 Applications 都有副本，请先人工保留一份；不会猜测应更新哪份。'
    elif [ -e "$SYSTEM_APP" ] || [ -L "$SYSTEM_APP" ]; then
        DESTINATION="$SYSTEM_APP"
    elif [ -e "$USER_APP" ] || [ -L "$USER_APP" ]; then
        DESTINATION="$USER_APP"
    elif [ -w /Applications ]; then
        DESTINATION="$SYSTEM_APP"
    else
        DESTINATION="$USER_APP"
    fi
fi
case "$DESTINATION" in /*/"$APP_NAME") ;; *) die "--destination 必须是以 /$APP_NAME 结尾的绝对路径。" ;; esac
case "$DESTINATION" in *//*|*/./*|*/../*|/System/*|/usr/*|/bin/*|/sbin/*|/Library/*)
    die '安装路径含有不安全片段或位于系统目录。' ;; esac
if LC_ALL=C printf '%s' "$DESTINATION" | LC_ALL=C grep -q '[[:cntrl:]]'; then die '安装路径不能包含控制字符。'; fi
for existing in "$SYSTEM_APP" "$USER_APP"; do
    if [ "$existing" != "$DESTINATION" ] && { [ -e "$existing" ] || [ -L "$existing" ]; }; then
        die "已有标准位置副本：${existing}。请使用该路径，避免创建第二份。"
    fi
done
PARENT="${DESTINATION%/*}"
[ -n "$PARENT" ] || die '不能安装到文件系统根目录。'
assert_safe_path() {
    local ancestor="$DESTINATION"
    while [ "$ancestor" != / ]; do
        [ ! -L "$ancestor" ] || die "安装路径不能经过符号链接：$ancestor"
        ancestor="${ancestor%/*}"
        [ -n "$ancestor" ] || ancestor=/
    done
}
assert_safe_path
WRITABLE_PARENT="$PARENT"
while [ ! -e "$WRITABLE_PARENT" ]; do
    WRITABLE_PARENT="${WRITABLE_PARENT%/*}"
    [ -n "$WRITABLE_PARENT" ] || WRITABLE_PARENT=/
done
plist_value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
check_identity() {
    local plist="$1/Contents/Info.plist"
    [ "$(plist_value "$plist" CFBundleIdentifier)" = "$BUNDLE_ID" ] \
        && [ "$(plist_value "$plist" CFBundleExecutable)" = "$EXECUTABLE" ] \
        && [ "$(plist_value "$plist" CFBundleName)" = "$PRODUCT_NAME" ] \
        && [ "$(plist_value "$plist" CFBundleDisplayName)" = "$PRODUCT_NAME" ]
}
check_existing() {
    EXISTING_VERSION=''
    EXISTING_BUILD=''
    if [ -e "$DESTINATION" ]; then
        [ -d "$DESTINATION" ] && [ ! -L "$DESTINATION" ] || die '现有目标不是普通 App 目录，拒绝覆盖。'
        check_identity "$DESTINATION" || die '已有 App 身份不匹配，拒绝覆盖。'
        codesign --verify --strict --deep --all-architectures "$DESTINATION" >/dev/null 2>&1 \
            || die '已有 App 签名无效，拒绝覆盖未知或已修改的副本。'
        EXISTING_VERSION="$(plist_value "$DESTINATION/Contents/Info.plist" CFBundleShortVersionString)" || die '已有 App 缺少版本。'
        valid_macos "$EXISTING_VERSION" || die '已有 App 版本无法安全比较，拒绝覆盖。'
        EXISTING_BUILD="$(plist_value "$DESTINATION/Contents/Info.plist" CFBundleVersion)" || die '已有 App 缺少构建号。'
        valid_number "$EXISTING_BUILD" || die '已有 App 构建号无法安全比较，拒绝覆盖。'
    fi
}

report_status() {
    case "$(target_state status)" in
        stopped) say '触发角未运行。' ;;
        running) say '目标应用正在运行。' ;;
        starting) say '目标应用正在启动。' ;;
        *) say '检测到其他副本或无法确认进程路径。' ;;
    esac
}
check_existing
if [ "$CHECK_ONLY" = 1 ]; then
    if [ -n "$EXISTING_VERSION" ]; then
        say "当前版本：${EXISTING_VERSION}（构建号 ${EXISTING_BUILD}）"
        say "安装位置：$DESTINATION"
    else
        say '未在目标位置找到 Mac触发角。'
    fi
    report_status
    COMPLETED=1
    exit 0
fi
if [ -z "$EXISTING_VERSION" ] && app_running; then
    die '目标位置没有已安装的应用，但检测到其他副本或无法确认运行状态。请核对原安装路径，本次未下载应用包。'
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mac-hot-corner-download.XXXXXX")"
# Use fixed OSS paths only. A redirect must not change the download source.
fetch_oss() {
    local key="$1" output="$2" status timeout=30
    if [ "${key##*/}" = "$ASSET" ]; then timeout=300; fi
    if ! status="$(curl -q --silent --show-error --proto '=https' --tlsv1.2 \
        --retry 2 --connect-timeout 10 --max-time "$timeout" --write-out '%{http_code}' \
        --output "$output" "$OSS_ROOT/$key")"; then
        die "无法从 OSS 下载 ${key}，请检查网络后重试。"
    fi
    case "$status" in
        200) [ -s "$output" ] || die "OSS 返回空文件：$key" ;;
        404) return 1 ;;
        *) die "OSS 请求 $key 返回 HTTP ${status}，已停止安装。" ;;
    esac
}

if [ -n "$VERSION" ]; then
    TAG="$VERSION"
else
    CHANNEL=stable
    if ! fetch_oss latest.json "$WORK/latest.json"; then
        [ "$ALLOW_PREVIEW" = 1 ] || die 'OSS 上没有可用的正式版，未授权预览版。'
        CHANNEL=preview
        fetch_oss latest-preview.json "$WORK/latest.json" || die 'OSS 上没有可用的预览版。'
    fi
    [ "$(plutil -extract channel raw -expect string -o - "$WORK/latest.json" 2>/dev/null)" = "$CHANNEL" ] \
        || die 'OSS 最新版本清单损坏或渠道不符。'
    TAG="$(plutil -extract tag raw -expect string -o - "$WORK/latest.json" 2>/dev/null)" || die 'OSS 最新版本清单缺少版本标签。'
    valid_tag "$TAG" || die 'OSS 版本标签无效。'
fi
BASE="releases/$TAG"
fetch_oss "$BASE/$MANIFEST" "$WORK/$MANIFEST" || die "OSS 缺少 $TAG 的版本清单。"
manifest_value() { plutil -extract "$1" raw -expect "$2" -o - "$WORK/$MANIFEST" 2>/dev/null; }
if [ -z "$VERSION" ]; then
    # The publisher copies the immutable release manifest to latest.json last.
    cmp -s "$WORK/latest.json" "$WORK/$MANIFEST" || die 'OSS 最新清单与对应版本清单不一致，请稍后重试。'
else
    CHANNEL="$(manifest_value channel string)" || die 'OSS 版本清单缺少发布渠道。'
    case "$CHANNEL" in
        stable) ;;
        preview) [ "$ALLOW_PREVIEW" = 1 ] || die '指定预览版还需 --allow-preview。' ;;
        *) die 'OSS 版本清单的发布渠道无效。' ;;
    esac
fi
fetch_oss "$BASE/SHA256SUMS" "$WORK/SHA256SUMS" || die "OSS 缺少 $TAG 的校验文件。"
expected_hash() {
    awk -v asset="$1" '
        ($2 == asset || $2 == "*" asset) {
            if (NF != 2 || length($1) != 64 || $1 ~ /[^0123456789abcdefABCDEF]/) bad=1
            count++; hash=tolower($1)
        }
        END { if (bad || count != 1) exit 1; print hash }
    ' "$WORK/SHA256SUMS" || die "SHA256SUMS 必须恰有一条有效的 $1 校验值。"
}
verify_hash() {
    local asset="$1" expected="$2" actual
    actual="$(shasum -a 256 "$WORK/$asset" | awk '{print $1}')"
    [ "$actual" = "$expected" ] || die "$asset SHA256 不匹配；原 App 未改动。"
}
MANIFEST_SHA="$(expected_hash "$MANIFEST")"
ZIP_SHA="$(expected_hash "$ASSET")"
verify_hash "$MANIFEST" "$MANIFEST_SHA"
[ "$(manifest_value schema_version integer)" = 1 ] && [ "$(manifest_value tag string)" = "$TAG" ] \
    && [ "$(manifest_value channel string)" = "$CHANNEL" ] || die 'manifest 版本、tag 或渠道不匹配。'
[ "$(manifest_value app.bundle_id string)" = "$BUNDLE_ID" ] \
    && [ "$(manifest_value app.executable string)" = "$EXECUTABLE" ] \
    && [ "$(manifest_value app.architectures array)" = 1 ] \
    && [ "$(manifest_value app.architectures.0 string)" = arm64 ] || die 'manifest 应用身份或架构不匹配。'
APP_VERSION="$(manifest_value app.version string)" || die 'manifest 缺少应用版本。'
BUILD="$(manifest_value app.build string)" || die 'manifest 缺少字符串构建号。'
MINIMUM="$(manifest_value app.minimum_macos string)" || die 'manifest 缺少最低系统版本。'
valid_macos "$APP_VERSION" && valid_number "$BUILD" && valid_macos "$MINIMUM" \
    && [ "${MINIMUM%%.*}" -ge 13 ] || die 'manifest 应用版本、构建号或系统要求无效。'
if [ "$CHANNEL" = stable ]; then [ "$TAG" = "v$APP_VERSION" ] || die '正式 Release tag 与应用版本不一致。'; fi
awk -v have="$SYSTEM_VERSION" -v need="$MINIMUM" 'BEGIN {
    split(have,h,"."); split(need,n,".")
    for(i=1;i<=3;i++) { if(h[i]+0>n[i]+0) exit 0; if(h[i]+0<n[i]+0) exit 1 }
}' || die "此应用需要 macOS $MINIMUM 或更新版本。"
[ "$(manifest_value asset.name string)" = "$ASSET" ] \
    && [ "$(manifest_value asset.sha256 string | tr 'ABCDEF' 'abcdef')" = "$ZIP_SHA" ] \
    || die 'manifest 的 ZIP 名称或 SHA256 不匹配。'
invalid_package() { die '安装包未通过安全校验，已停止安装。'; }
SIGNING="$(manifest_value signing.kind string)" || invalid_package
NOTARIZED="$(manifest_value signing.notarized bool)" || invalid_package
case "$SIGNING" in
    developer-id) ;;
    local-development) [ "$NOTARIZED" = false ] || invalid_package ;;
    *) invalid_package ;;
esac

validate_app() {
    local app="$1" executable="$1/Contents/MacOS/$EXECUTABLE" details architecture
    [ -d "$app" ] && [ ! -L "$app" ] && [ -x "$executable" ] || return 1
    check_identity "$app" \
        && [ "$(plist_value "$app/Contents/Info.plist" CFBundleShortVersionString)" = "${2:-$APP_VERSION}" ] \
        && [ "$(plist_value "$app/Contents/Info.plist" CFBundleVersion)" = "${3:-$BUILD}" ] \
        && [ "$(plist_value "$app/Contents/Info.plist" LSMinimumSystemVersion)" = "$MINIMUM" ] || return 1
    architecture="$(LC_ALL=C file -b "$executable")" || return 1
    architecture="${architecture%%$'\n'*}"
    case "$architecture" in
        'Mach-O 64-bit executable arm64'|'Mach-O universal binary with 1 architecture: [arm64:Mach-O 64-bit executable arm64]') ;;
        *) return 1 ;;
    esac
    codesign --verify --strict --deep --all-architectures "$app" >/dev/null 2>&1 || return 1
    details="$(codesign -dv --verbose=4 "$app" 2>&1)" || return 1
    printf '%s\n' "$details" | grep -Fqx "Identifier=$BUNDLE_ID" || return 1
    if printf '%s\n' "$details" | grep -q '^Signature=adhoc$'; then return 1; fi
    if [ "$SIGNING" = developer-id ]; then
        printf '%s\n' "$details" | grep -q '^Authority=Developer ID Application:' || return 1
        printf '%s\n' "$details" | grep -q 'flags=.*(runtime)' || return 1
        printf '%s\n' "$details" | grep -q '^Timestamp=' || return 1
    else
        printf '%s\n' "$details" | grep -q '^Authority=' || return 1
        if printf '%s\n' "$details" | grep -Eq '^Authority=(Developer ID|Apple Distribution)'; then return 1; fi
    fi
    if [ "$NOTARIZED" = true ]; then
        spctl --assess --type execute --verbose=2 "$app" >/dev/null 2>&1 || return 1
    fi
}

# Compare the marketing version first. A new version may restart build numbering.
require_upgrade() {
    local comparison
    assert_safe_path
    check_existing
    [ -n "$EXISTING_VERSION" ] || return 0
    comparison="$(awk -v installed="$EXISTING_VERSION" -v incoming="$APP_VERSION" \
        -v oldBuild="$EXISTING_BUILD" -v newBuild="$BUILD" 'BEGIN {
        split(installed,a,"[.]"); split(incoming,b,"[.]")
        a[4]=oldBuild; b[4]=newBuild
        for(i=1;i<=4;i++) {
            if(b[i]+0 > a[i]+0) { print "upgrade"; exit }
            if(b[i]+0 < a[i]+0) { print "downgrade"; exit }
        }
        print "same"
    }')" || die '无法比较应用版本。'
    case "$comparison" in
        upgrade) return 0 ;;
        downgrade) die '拒绝降级：本机版本更高，已保留原应用。' ;;
        same) ;;
        *) die '无法比较应用版本。' ;;
    esac
    validate_app "$DESTINATION" "$EXISTING_VERSION" "$EXISTING_BUILD" \
        || die '本机版本号与构建号相同，但应用校验未通过，已保留原应用。'
    if [ -z "$VERSION" ]; then
        say '当前本地已经是最新版本，无需下载安装包。'
    else
        say '当前本地已经是指定版本，无需下载安装包。'
    fi
    COMPLETED=1
    exit 0
}

# An up-to-date installation needs neither a writable Applications folder nor the ZIP.
require_upgrade
[ -d "$WRITABLE_PARENT" ] && [ -w "$WRITABLE_PARENT" ] || die "安装目录不可写：${PARENT}；不会调用 sudo 或创建第二份。"
mkdir -p "$PARENT"
assert_safe_path
LOCK="$PARENT/.mac-hot-corner-install.lock"
mkdir "$LOCK" 2>/dev/null || die "已有安装锁：${LOCK}。请等待其他安装结束；异常中断时先确认无安装进程再移除此锁。"
OWNS_LOCK=1
printf '%s\n' "$$" > "$LOCK/pid"
# Another installer may have finished while we fetched the release metadata.
require_upgrade
fetch_oss "$BASE/$ASSET" "$WORK/$ASSET" || die "OSS 缺少 $TAG 的安装包。"
verify_hash "$ASSET" "$ZIP_SHA"

# macOS unzip -Z can corrupt UTF-8 names when listing the central directory.
LC_ALL=en_US.UTF-8 tar -tf "$WORK/$ASSET" > "$WORK/entries" || die 'ZIP 目录无法读取。'
[ -s "$WORK/entries" ] || die 'ZIP 为空。'
while IFS= read -r entry || [ -n "$entry" ]; do
    case "$entry" in "$APP_NAME"/*) ;; *) die "ZIP 根目录必须是 ${APP_NAME}。" ;; esac
    case "$entry" in *\\*|*//*|*/./*|*/../*|*/..|*/.) die 'ZIP 含有不安全路径，拒绝解压。' ;; esac
    if LC_ALL=C printf '%s' "$entry" | LC_ALL=C grep -q '[[:cntrl:]]'; then die 'ZIP 文件名含控制字符。'; fi
done < "$WORK/entries"
LC_ALL=C awk '{ name=$0; sub(/\/$/, "", name); if(seen[tolower(name)]++) exit 1 }' "$WORK/entries" \
    || die 'ZIP 含有重复或大小写冲突的路径。'
LC_ALL=C zipinfo -l "$WORK/$ASSET" > "$WORK/modes" || die 'ZIP 类型信息无法读取。'
ENTRY_COUNT="$(wc -l < "$WORK/entries" | tr -d ' ')"
awk -v expected="$ENTRY_COUNT" '
    length($1) == 10 && $1 ~ /^[bcdlps-]/ {
        count++; if(substr($1,1,1) != "-" && substr($1,1,1) != "d") bad=1
    }
    END { if(bad || count != expected) exit 1 }
' "$WORK/modes" || die 'ZIP 含有符号链接、特殊文件或未知类型。'
awk '
    FNR == NR { paths[++count]=$0; sub(/\/$/, "", paths[count]); next }
    length($1) == 10 && $1 ~ /^[bcdlps-]/ {
        indexInArchive++; if(substr($1,1,1) != "d") files[paths[indexInArchive]]=1
    }
    END { for(path in files) for(i=1;i<=count;i++) if(index(paths[i], path "/") == 1) exit 1 }
' "$WORK/entries" "$WORK/modes" || die 'ZIP 含有文件与目录冲突的路径。'
mkdir "$WORK/unpacked"
unzip -q -n "$WORK/$ASSET" -d "$WORK/unpacked" || die 'ZIP 解压失败。'
SOURCE="$WORK/unpacked/$APP_NAME"
validate_app "$SOURCE" || invalid_package
STAGE="$(mktemp -d "$PARENT/.mac-hot-corner-install.XXXXXX")"
ditto "$SOURCE" "$STAGE/new.app"
validate_app "$STAGE/new.app" || die '暂存 App 校验失败；原 App 未改动。'
require_upgrade
quit_for_update
require_upgrade
if app_running; then die '检测到应用仍在运行，已停止替换。'; fi
NEW_INODE="$(stat -f '%d:%i' "$STAGE/new.app")"
ROLLBACK_PENDING=1
if [ -e "$DESTINATION" ]; then mv "$DESTINATION" "$STAGE/previous.app"; fi
NEW_INSTALLED=1
mv "$STAGE/new.app" "$DESTINATION"
validate_app "$DESTINATION" || die '安装后校验失败。'
ROLLBACK_PENDING=0
if [ -n "$EXISTING_VERSION" ]; then
    say '已更新 Mac触发角。'
else
    say '已安装 Mac触发角。'
fi
# Report the observed launch result. A preflight assessment cannot predict it.
if [ "$NO_OPEN" = 0 ]; then
    open_and_report
else
    say '按要求未启动应用。'
fi
COMPLETED=1
