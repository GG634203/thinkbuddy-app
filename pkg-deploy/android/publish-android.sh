#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 发布 Android 安装包到 ThinkBuddy 静态更新目录。
#
# 与 PC 的 publish-installers 完全独立：不读也不写 latest.json。
# 产出：
#   1. ThinkBuddyAndroid-dt<version>.apk   带版本号，可归档、可回滚
#   2. thinkbuddy.apk                      固定名，App 内更新用它（硬链接，不占空间）
#   3. release.json                        App 读的版本清单
#
# 对外地址由文件名决定，不需要服务器"返回"：
#   https://thinkbuddy.hanyoai.com/update/<APK 文件名>
#   https://thinkbuddy.hanyoai.com/update/release.json
#
# 依赖：本地只需要 bash + ssh + scp + sha256sum（Git for Windows 自带）；
#       jq 只在 ctl1 上用，和你现有 PC 流程一致。
#
# 本地用法（BUILD 会自动从 APK 读，不用手填）:
#   VERSION=1.4.0 DEPLOY_HOST=10.8.65.1 DEPLOY_USER=ht K8S_POD=geekai-xxx \
#   bash pkg-deploy/android/publish-android.sh build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
#
# 只做上线自检（不发布）:
#   VERSION=1.4.0 bash pkg-deploy/android/publish-android.sh --check
# ---------------------------------------------------------------------------
set -euo pipefail

STAGE_PATTERN='^/tmp/thinkbuddy-android\.[a-zA-Z0-9]+$'
LOCK_FILE=/tmp/thinkbuddy-android.lock
ALIAS_NAME=thinkbuddy.apk
MANIFEST_NAME=release.json
META_NAME=meta.env
DEFAULT_BASE_URL='https://thinkbuddy.hanyoai.com/update'

fail() { printf '%s\n' "$*" >&2; exit 2; }
need() { command -v "$1" >/dev/null 2>&1 || fail "缺少命令: $1"; }
warn() { printf '警告: %s\n' "$*" >&2; }

# 远端暂存状态。必须是顶层变量，不能改成 remote_mode 里的 local：
# cleanup 挂在 EXIT 上，而 set -e 触发退出时函数栈已经弹掉，local 变量在
# set -u 下会炸成 "work_dir: unbound variable" —— 真实错误码被盖成 1，
# 连 "ctl1 暂存文件已保留" 的提示都打不出来。
DEPLOY_WORK_DIR=''
DEPLOY_REMOTE_DIR=''
DEPLOY_UPLOADED=0
DEPLOY_REMOTE_CMD=''
DEPLOY_SSH_TARGET=''
DEPLOY_SSH_PORT=22
DEPLOY_SSH_OPTS=()

# EXIT 兜底：成功就删掉 ctl1 上的暂存目录；失败把它留着（108MB 已经传完了，
# 重传要二十多秒），并把可以直接重试的命令打出来。
cleanup() {
  local result=$?
  trap - EXIT
  if [[ -n $DEPLOY_REMOTE_DIR ]]; then
    # 3 = 文件已经进了 Pod，只是公网自检没过。暂存区照样可以清掉，
    # 重试只需要跑 --check，不用再传 108MB。
    if ((result == 0 || result == 3)); then
      if ((result == 3)); then
        printf '发布已完成，仅公网自检未通过；暂存目录照常清理。\n' >&2
      fi
      ssh "${DEPLOY_SSH_OPTS[@]}" -p "$DEPLOY_SSH_PORT" "$DEPLOY_SSH_TARGET" \
        "rm -rf -- '$DEPLOY_REMOTE_DIR'" || warn "ctl1 暂存目录未能清理: $DEPLOY_REMOTE_DIR"
    else
      printf '发布失败，ctl1 暂存文件已保留: %s\n' "$DEPLOY_REMOTE_DIR" >&2
      printf '确认放弃后可手动清理: ssh -p %s %s "rm -rf -- %s"\n' \
        "$DEPLOY_SSH_PORT" "$DEPLOY_SSH_TARGET" "$DEPLOY_REMOTE_DIR" >&2
      if ((DEPLOY_UPLOADED)) && [[ -n $DEPLOY_REMOTE_CMD ]]; then
        printf '重新登录 %s 后可直接重试，无需再次上传:\n%s\n' \
          "$DEPLOY_SSH_TARGET" "$DEPLOY_REMOTE_CMD" >&2
      fi
    fi
  fi
  if [[ -n $DEPLOY_WORK_DIR && -d $DEPLOY_WORK_DIR ]]; then
    rm -rf -- "$DEPLOY_WORK_DIR" || warn "本地临时目录未能清理: $DEPLOY_WORK_DIR"
  fi
  # 显式还原退出码，别让 cleanup 里最后一条命令的状态码顶掉真实结果。
  exit "$result"
}

# Git for Windows 的 TMPDIR 常常是 C:\Users\...\Temp，直接拼进 bash 路径会变成
# 带盘符的怪路径，rm/mktemp 都会出问题。统一退回到 /tmp。
temp_root() {
  local dir=${TMPDIR:-/tmp}
  [[ $dir == *:* ]] && dir=/tmp
  dir=${dir%/}
  printf '%s' "${dir:-/tmp}"
}

usage() {
  cat >&2 <<'EOF'
用法:
  VERSION=<x.y.z> DEPLOY_HOST=<ctl1> DEPLOY_USER=<用户> \
  bash publish-android.sh <本地 APK>

必需:
  VERSION    营销版本号，如 1.4.0 → 文件名 ThinkBuddyAndroid-dt1.4.0.apk
  DEPLOY_HOST / DEPLOY_USER

BUILD（建议不填）:
  Android versionCode，正整数，必须严格递增。缺省从 APK 里读。
  客户端比较的就是这个数：Flutter 会把它算成 2000+N（pubspec 的 +N 再加 2000），
  按 pubspec 手填必然对不上；CI 的 release.json 也是从 APK 读的，两边必须同源。
  只有在读不出（机器上没有 aapt2）时才需要显式指定。

可选:
  BASE_URL        默认 https://thinkbuddy.hanyoai.com/update
  NOTES_FILE      更新说明 {"zh":[{"title":"","items":[""]}],"en":[...]}
  DEPLOY_PORT     默认 22
  DEPLOY_SSH_KEY  / DEPLOY_KNOWN_HOSTS
  K8S_NAMESPACE   默认 thinkbuddy
  K8S_SELECTOR    默认 app=geekai
  K8S_CONTAINER   默认 geekai-api
  K8S_POD         指定单个 Pod（推荐，避免碰到 tika/web）
  POD_UPDATE_DIR  默认 /var/www/app/static/update
  SKIP_VERIFY=1   跳过上线后的公网自检
EOF
}

# ---------------------------- 校验 ----------------------------

# 至少两段：拦掉 VERSION=1 这类手滑（会把归档名写成 dt1.apk）。
# 三段最规范，和 pubspec.yaml / release.json 对齐。
validate_version() { [[ $1 =~ ^[0-9]{1,8}(\.[0-9]{1,8}){1,2}$ ]] || fail "VERSION 需形如 1.4.0（至少两段数字），当前: $1"; }
validate_build()   { [[ $1 =~ ^[1-9][0-9]{0,9}$ ]] || fail "BUILD 需为正整数（Android versionCode），当前: $1"; }
validate_base_url() {
  [[ $1 =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]?]*)?$ ]] \
    || fail "BASE_URL 必须是 https 且不带查询串，当前: $1"
}

apk_guard() {
  local apk=$1
  [[ -e $apk ]] || fail "APK 不存在: $apk"
  [[ -f $apk && ! -L $apk ]] || fail "APK 必须是普通文件: $apk"
  [[ -s $apk ]] || fail "APK 是空文件（构建失败？）: $apk"
  # 站点把缺失文件兜底成首页时，下载下来的是 HTML。PK 是 zip（APK）的魔数。
  [[ $(head -c 2 -- "$apk") == 'PK' ]] \
    || fail "不是有效 APK（前两字节不是 PK）。若这是从网站下载的，说明站点把 404 兜底成了页面: $apk"
}

# versionCode 从包里读，不要手填。客户端 package_info 的 buildNumber 就是 versionCode，
# 而 Flutter 会把 pubspec 的 +N 偏移成 2000+N（实测 1.3.7+89 → 2089），
# 人肉按 pubspec 填 BUILD 必然和实际值对不上，更新提示就会永远出不来。
apk_version_code() {
  local apk=$1 sdk aapt2 line code win_sdk=''
  if [[ -n ${LOCALAPPDATA:-} ]]; then
    win_sdk="${LOCALAPPDATA//\\//}/Android/Sdk"   # Git Bash 里是 C:\... 形式
  fi
  for sdk in "${ANDROID_SDK_ROOT:-}" "${ANDROID_HOME:-}" "$win_sdk" \
             "$HOME/Android/Sdk" /usr/local/lib/android/sdk; do
    [[ -n $sdk && -d $sdk/build-tools ]] || continue
    # Windows 的 build-tools 里叫 aapt2.exe，Linux 上叫 aapt2。
    aapt2=$(find "$sdk/build-tools" \( -name aapt2 -o -name aapt2.exe \) -type f 2>/dev/null \
            | sort -V | tail -1 || true)
    [[ -n $aapt2 ]] || continue
    line=$("$aapt2" dump badging "$apk" 2>/dev/null | head -1 || true)
    # 不能写成 .*versionCode='：行尾还有 platformBuildVersionCode，会取到那个 36。
    code=$(printf '%s\n' "$line" \
           | grep -oE "[^a-zA-Z]versionCode='[0-9]+'" | head -1 | grep -oE '[0-9]+' || true)
    if [[ ${code:-} =~ ^[1-9][0-9]{0,9}$ ]]; then printf '%s' "$code"; return 0; fi
  done
  return 1
}

notes_guard() {
  local notes=$1
  [[ -n $notes ]] || return 0
  [[ -f $notes && -s $notes ]] || fail "更新说明文件不存在或为空: $notes"
  # 本地没有 jq，只做粗校验；结构在 ctl1 上用 jq 严格校验。
  local first
  first=$(head -c 1 -- "$notes")
  [[ $first == '{' ]] || fail "更新说明必须是 JSON 对象（以 { 开头）: $notes"
}

# ---------------------------- 远程阶段 ----------------------------

build_manifest() {
  local apk_name=$1
  local notes_json=''
  if [[ ${HAS_NOTES:-0} == 1 ]]; then
    jq -e 'type == "object"
           and (.zh | type == "array") and (.en | type == "array")
           and ([.zh[], .en[]] | all(has("items")))' notes.json >/dev/null \
      || fail 'notes.json 结构不对，应为 {"zh":[{"title":"","items":[""]}],"en":[...]}'
    notes_json=$(jq -c '.' notes.json)
  else
    notes_json=$(jq -cn '{
      zh: [{title: "本次更新", items: ["版本更新与问题修复"]}],
      en: [{title: "What\u0027s new", items: ["Updates and bug fixes"]}]
    }')
  fi

  jq -n \
    --arg version "$VERSION" \
    --argjson build "$BUILD" \
    --arg date "$(TZ=UTC-8 date '+%Y-%m-%dT%H:%M:%S%:z')" \
    --arg filename "$ALIAS_NAME" \
    --arg archive "$apk_name" \
    --argjson size "$SIZE" \
    --arg sha256 "$SHA256" \
    --arg url "$ALIAS_URL" \
    --arg archive_url "$ARCHIVE_URL" \
    --argjson notes "$notes_json" \
    '{
      version: $version,
      build: $build,
      date: $date,
      filename: $filename,
      archive: $archive,
      size: $size,
      sha256: $sha256,
      url: $url,
      archive_url: $archive_url,
      notes: $notes
    }' > "$MANIFEST_NAME"

  jq -e '(.version | type == "string")
         and (.build | type == "number" and . > 0)
         and (.date | type == "string")
         and (.notes.zh | length > 0)
         and (.notes.en | length > 0)' "$MANIFEST_NAME" >/dev/null \
    || fail '生成的 release.json 自检失败'
}

remote_mode() {
  shift
  [[ $# == 5 ]] || fail '内部错误: --remote 参数个数不对'
  local stage=$1 namespace=$2 selector=$3 container=$4 update_dir=$5

  [[ $stage =~ $STAGE_PATTERN ]] || fail "暂存目录不合法: $stage"
  [[ $update_dir == /* && $update_dir != / && $update_dir != */ ]] || fail "目标目录不合法: $update_dir"
  [[ $namespace =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || fail "namespace 不合法: $namespace"

  need kubectl
  need flock
  need jq

  cd "$stage"
  [[ -f $META_NAME ]] || fail "暂存区缺少 $META_NAME"
  # 值已在本地用正则校验过，这里直接 source。
  # 注意：APK_NAME/SIZE/SHA256 全都来自 meta.env，source 之前一个字都不能引用。
  # 老写法 `[[ -f $META_NAME && -f "$APK_NAME" ]]` 一直没炸，只是因为 meta.env
  # 压根没传上来、左边为假短路了；scp 修好之后立刻暴露成 unbound variable。
  set -a
  # shellcheck disable=SC1090
  . "./$META_NAME"
  set +a
  [[ ${APK_NAME:-} == *.apk && -f ${APK_NAME:-} ]] \
    || fail "meta.env 里的 APK_NAME 指向的文件不存在: ${APK_NAME:-}"

  build_manifest "$APK_NAME"
  sha256sum -- "$APK_NAME" "$MANIFEST_NAME" > .publish-sha256
  sha256sum -c .publish-sha256 >/dev/null || fail '暂存区文件校验失败'

  if [[ ! -e $LOCK_FILE ]]; then
    (umask 022; set -o noclobber; : > "$LOCK_FILE") 2>/dev/null || [[ -r $LOCK_FILE ]]
  fi
  [[ -f $LOCK_FILE && ! -L $LOCK_FILE ]] || fail "锁文件不可用: $LOCK_FILE"
  exec 9< "$LOCK_FILE"
  flock -n 9 || fail '另一个安卓发布正在运行，请稍后重试'

  local pods
  if [[ -n ${POD_NAME:-} ]]; then
    pods=$(kubectl -n "$namespace" get "pod/$POD_NAME" --ignore-not-found \
      -o 'go-template={{if and (eq .status.phase "Running") (not .metadata.deletionTimestamp)}}{{.metadata.name}}{{end}}')
  else
    pods=$(kubectl -n "$namespace" get pods -l "$selector" \
      --field-selector=status.phase=Running \
      -o 'go-template={{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')
  fi
  [[ -n $pods ]] || fail "在 $namespace 里没有运行中的目标 Pod (${POD_NAME:-$selector})"

  local pod tmp found=0
  while IFS= read -r pod; do
    [[ -n $pod ]] || continue
    if ! kubectl -n "$namespace" wait --for=condition=Ready "pod/$pod" --timeout=120s >/dev/null; then
      warn "$pod 不是 Ready，跳过"
      continue
    fi
    # 只处理真正带目标容器的 Pod，避免碰 geekai-tika / geekai-web 这类同前缀的。
    if ! kubectl -n "$namespace" get "pod/$pod" \
        -o 'go-template={{range .spec.containers}}{{.name}} {{end}}' \
        | tr ' ' '\n' | grep -qx -- "$container"; then
      warn "$pod 里没有容器 $container，跳过"
      continue
    fi
    if ! kubectl -n "$namespace" exec "$pod" -c "$container" -- \
        sh -c 'command -v sha256sum >/dev/null && test -d "$1" && test -w "$1"' sh "$update_dir"; then
      warn "$pod:$container 的 $update_dir 不可写，跳过"
      continue
    fi

    echo "→ 复制到 $namespace/$pod:$update_dir"
    tmp=$(kubectl -n "$namespace" exec "$pod" -c "$container" -- \
      mktemp -d "$update_dir/.release-XXXXXXXXXX")
    [[ $tmp == "$update_dir"/.release-* ]] || fail "Pod 内临时目录不合法: $tmp"

    # 只拷需要的三个文件，别把 notes.json / meta.env 带进去。
    kubectl -n "$namespace" cp "$APK_NAME" "$pod:$tmp/$APK_NAME" -c "$container" >/dev/null
    kubectl -n "$namespace" cp "$MANIFEST_NAME" "$pod:$tmp/$MANIFEST_NAME" -c "$container" >/dev/null
    kubectl -n "$namespace" cp .publish-sha256 "$pod:$tmp/.publish-sha256" -c "$container" >/dev/null

    # 顺序很重要：先落 APK 和固定别名，最后才落 release.json。
    # 反过来的话，可能出现"客户端查到新版本、但文件还是旧的"。
    kubectl -n "$namespace" exec "$pod" -c "$container" -- \
      sh -eu -c '
        cd "$1"
        sha256sum -c .publish-sha256 >/dev/null
        mv -f -- "$3" "$2/$3"
        ln -f -- "$2/$3" "$2/$4" 2>/dev/null || cp -f -- "$2/$3" "$2/$4"
        if [ -f "$2/release.json" ]; then cp -p -- "$2/release.json" "$2/release.json.bak"; fi
        mv -f -- release.json "$2/release.json"
        rm -f -- .publish-sha256
        cd "$2"
        rmdir -- "$1"
      ' sh "$tmp" "$update_dir" "$APK_NAME" "$ALIAS_NAME" \
      || fail "在 $pod 上落盘失败，临时目录保留: $tmp"

    echo "   已更新: $APK_NAME + $ALIAS_NAME + $MANIFEST_NAME（旧清单备份 release.json.bak）"
    found=1
  done <<< "$pods"

  ((found)) || fail '没有找到任何可写入的 Pod（容器名或目录不对？）'
  echo '安卓安装包发布完成。'
}

# ---------------------------- 公网自检 ----------------------------

header_of() {
  # curl 连不上时退出码非 0，而 set -o pipefail 会让后面的 awk/tr 也"失败"，
  # 进而被 set -e 直接踢出去。这里先收进变量再输出，避免污染自检流程。
  #
  # 重试 3 次：这台机器走 CONNECT 代理，偶尔一次 HEAD 会空手而归，
  # 只试一次就会误报"没有 Content-Type"（真发生过 —— 发布其实已经成功了）。
  local out='' i
  for i in 1 2 3; do
    out=$(curl -sSIL --max-time 20 "$@" 2>/dev/null) || out=''
    if [[ -n $out ]]; then
      printf '%s\n' "$out" | tr -d '\r'
      return 0
    fi
    if (( i < 3 )); then sleep 1; fi
  done
  return 0
}

# curl 即使连接失败也会输出 -w 里的 000，所以不能再 `|| echo 000`（会拼成 000000）。
code_of() {
  local out='' i
  for i in 1 2 3; do
    out=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$@" 2>/dev/null) || true
    [[ $out =~ ^[0-9]{3}$ && $out != 000 ]] && { printf '%s' "$out"; return 0; }
    if (( i < 3 )); then sleep 1; fi
  done
  printf '%s' "${out:-000}"
}

check_public() {
  local apk_url=$1 json_url=$2 alias_url=$3 expect_size=${4:-}
  [[ ${SKIP_VERIFY:-} == 1 ]] && { echo '已跳过公网自检 (SKIP_VERIFY=1)'; return 0; }
  command -v curl >/dev/null 2>&1 || { warn '没有 curl，跳过公网自检'; return 0; }

  local problems=0 code ctype clen rcode jcode jtype acode

  if [[ -n $apk_url ]]; then
    code=$(code_of "$apk_url")
    [[ $code == 200 ]] || { echo "✗ $apk_url 返回 HTTP $code（应为 200）" >&2; problems=1; }

    ctype=$(header_of "$apk_url" | awk 'tolower($1)=="content-type:"{print $2}' | tail -1)
    case $ctype in
      text/html*) echo "✗ $apk_url 的 Content-Type 是 text/html —— /update/ 没指到静态目录" >&2; problems=1 ;;
      '')         echo "✗ $apk_url 没有 Content-Type 响应头" >&2; problems=1 ;;
    esac

    clen=$(header_of "$apk_url" | awk 'tolower($1)=="content-length:"{print $2}' | tail -1)
    if [[ -n $expect_size && -n $clen && $clen != "$expect_size" ]]; then
      echo "✗ Content-Length=$clen，本地文件是 $expect_size 字节" >&2
      problems=1
    fi

    rcode=$(code_of -r 0-1023 "$apk_url")
    [[ $rcode == 206 ]] || { echo "✗ $apk_url 不支持断点续传（Range 返回 $rcode，应为 206）" >&2; problems=1; }
  else
    echo "- 未提供 VERSION，跳过带版本号的归档包检查（只验固定别名和清单）"
  fi

  acode=$(code_of "$alias_url")
  [[ $acode == 200 ]] || { echo "✗ 固定别名 $alias_url 返回 HTTP $acode（应为 200）" >&2; problems=1; }

  jcode=$(code_of "$json_url")
  [[ $jcode == 200 ]] || { echo "✗ $json_url 返回 HTTP $jcode（应为 200）" >&2; problems=1; }

  jtype=$(header_of "$json_url" | awk 'tolower($1)=="content-type:"{print $2}' | tail -1)
  case $jtype in
    text/html*) echo "✗ $MANIFEST_NAME 的 Content-Type 是 text/html（应为 application/json）" >&2; problems=1 ;;
  esac
  # 只有真的拿到 200 才需要看 body，否则只是重复报同一件事。
  if [[ $jcode == 200 ]]; then
    local body='' i
    for i in 1 2 3; do
      body=$(curl -sS --max-time 20 "$json_url" 2>/dev/null) || body=''
      [[ $body == \{* ]] && break
      if (( i < 3 )); then sleep 1; fi
    done
    [[ $body == \{* ]] || { echo "✗ $json_url 返回的不是 JSON 对象" >&2; problems=1; }
  fi

  if ((problems)); then
    cat >&2 <<EOF

公网自检未通过 —— 注意：文件已经进 Pod 了，只是自检没通过，不是发布失败。
先确认 nginx 的 /update/ 指向 /var/www/app/static/update，或本机代理是否在捣乱。
改完不必重新上传，只跑自检:
  VERSION=${VERSION:-<版本号>} bash $0 --check
EOF
    return 3
  fi
  echo '公网自检通过: APK 200/206、固定别名 200、清单是 JSON'
}

# ---------------------------- 主流程 ----------------------------

main() {
  BASE_URL=${BASE_URL:-$DEFAULT_BASE_URL}
  validate_base_url "$BASE_URL"
  local base=${BASE_URL%/}

  if [[ ${1:-} == --check ]]; then
    # VERSION 给了就顺带验归档包；没给就只验固定别名 + 清单，避免拼出 dtunknown.apk。
    local name=''
    if [[ -n ${VERSION:-} ]]; then
      validate_version "$VERSION"
      name="ThinkBuddyAndroid-dt$VERSION.apk"
    fi
    check_public "${name:+$base/$name}" "$base/$MANIFEST_NAME" "$base/$ALIAS_NAME" "${SIZE:-}"
    exit $?
  fi
  if [[ ${1:-} == --remote ]]; then
    POD_NAME=${K8S_POD:-} remote_mode "$@"
    exit 0
  fi

  [[ $# == 1 ]] || { usage; exit 2; }
  local apk=$1

  : "${VERSION:?缺少 VERSION（如 1.4.0）}"
  : "${DEPLOY_HOST:?缺少 DEPLOY_HOST}"
  : "${DEPLOY_USER:?缺少 DEPLOY_USER}"
  validate_version "$VERSION"

  # build 以 APK 的 versionCode 为准，和 CI 的 release.json 同源。
  # 手填会和 Flutter 的 2000+N 偏移对不上，客户端就再也推不动更新。
  if [[ -n ${BUILD:-} ]]; then
    validate_build "$BUILD"
  else
    BUILD=$(apk_version_code "$apk") \
      || fail "读不出 APK 的 versionCode（没找到 aapt2？可显式传 BUILD=<versionCode>）"
    validate_build "$BUILD"
    echo "BUILD 未指定，取自 APK: versionCode=$BUILD"
  fi
  [[ $DEPLOY_HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || fail "DEPLOY_HOST 不合法: $DEPLOY_HOST"
  [[ $DEPLOY_USER =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail "DEPLOY_USER 不合法: $DEPLOY_USER"

  local port=${DEPLOY_PORT:-22}
  if ! [[ $port =~ ^[0-9]{1,5}$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
    fail "DEPLOY_PORT 不合法: $port"
  fi

  local apk_name="ThinkBuddyAndroid-dt$VERSION.apk"
  local archive_url="$base/$apk_name"
  local alias_url="$base/$ALIAS_NAME"
  local json_url="$base/$MANIFEST_NAME"

  apk_guard "$apk"
  notes_guard "${NOTES_FILE:-}"

  local size sha256
  size=$(wc -c < "$apk" | tr -d ' ')
  sha256=$(sha256sum "$apk" | awk '{print $1}')

  local namespace=${K8S_NAMESPACE:-thinkbuddy}
  local selector=${K8S_SELECTOR:-app=geekai}
  local container=${K8S_CONTAINER:-geekai-api}
  local update_dir=${POD_UPDATE_DIR:-/var/www/app/static/update}
  local pod_name=${K8S_POD:-}

  local target="$DEPLOY_USER@$DEPLOY_HOST"
  local ssh_options=(-o BatchMode=no -o StrictHostKeyChecking=ask -o ConnectTimeout=20
                     -o ServerAliveInterval=30 -o ServerAliveCountMax=3)
  if [[ -n ${DEPLOY_SSH_KEY:-} ]]; then
    [[ -s $DEPLOY_SSH_KEY ]] || fail 'DEPLOY_SSH_KEY 文件为空或不存在'
    ssh_options+=(-o IdentitiesOnly=yes -i "$DEPLOY_SSH_KEY")
  fi
  if [[ -n ${DEPLOY_KNOWN_HOSTS:-} ]]; then
    [[ -s $DEPLOY_KNOWN_HOSTS ]] || fail 'DEPLOY_KNOWN_HOSTS 文件为空或不存在'
    ssh_options+=(-o "UserKnownHostsFile=$DEPLOY_KNOWN_HOSTS")
  fi

  # cleanup 在 EXIT 上跑，那时函数的 local 已经不可见，所以连接信息另存一份。
  DEPLOY_SSH_TARGET=$target
  DEPLOY_SSH_PORT=$port
  DEPLOY_SSH_OPTS=("${ssh_options[@]}")

  DEPLOY_WORK_DIR=$(mktemp -d "$(temp_root)/thinkbuddy-android.XXXXXXXXXX")
  trap cleanup EXIT

  local payload_dir="$DEPLOY_WORK_DIR/payload"
  mkdir -p "$payload_dir"
  cp -- "$apk" "$payload_dir/$apk_name"
  {
    printf "APK_NAME='%s'\n" "$apk_name"
    printf "VERSION='%s'\n" "$VERSION"
    printf "BUILD='%s'\n" "$BUILD"
    printf "SIZE='%s'\n" "$size"
    printf "SHA256='%s'\n" "$sha256"
    printf "ALIAS_URL='%s'\n" "$alias_url"
    printf "ARCHIVE_URL='%s'\n" "$archive_url"
    if [[ -n ${NOTES_FILE:-} ]]; then printf "HAS_NOTES='1'\n"; else printf "HAS_NOTES='0'\n"; fi
  } > "$payload_dir/$META_NAME"
  [[ -n ${NOTES_FILE:-} ]] && cp -- "$NOTES_FILE" "$payload_dir/notes.json"

  echo "版本: $VERSION+$BUILD"
  echo "文件: $apk_name ($size bytes)"
  echo "SHA-256: $sha256"
  echo "公网: $archive_url"
  echo "别名: $alias_url"
  echo "目标: $namespace / $container:$update_dir"

  if ! DEPLOY_REMOTE_DIR=$(ssh "${ssh_options[@]}" -p "$port" "$target" \
      'command -v jq >/dev/null || { echo "ctl1 需要 jq: sudo apt-get install -y jq" >&2; exit 2; }; mktemp -d /tmp/thinkbuddy-android.XXXXXXXXXX'); then
    DEPLOY_REMOTE_DIR=''
    fail "无法连接 ctl1（$target:$port），或 ctl1 上缺少 jq"
  fi
  [[ $DEPLOY_REMOTE_DIR =~ $STAGE_PATTERN ]] || { DEPLOY_REMOTE_DIR=''; fail 'ctl1 未返回有效的暂存目录'; }
  echo "ctl1 暂存: $DEPLOY_REMOTE_DIR"

  # 只点名这几个文件，且不加 -r：scp -r 会把 payload 目录本身拷成
  # $remote_dir/payload/，而远端是 cd "$remote_dir" 后直接检查 meta.env 与 APK，
  # 于是必然报"暂存区缺少 meta.env 或 APK"。
  local -a uploads=("$payload_dir/$META_NAME" "$payload_dir/$apk_name")
  if [[ -n ${NOTES_FILE:-} ]]; then uploads+=("$payload_dir/notes.json"); fi
  scp "${ssh_options[@]}" -P "$port" \
    "${uploads[@]}" "${BASH_SOURCE[0]}" "$target:$DEPLOY_REMOTE_DIR/"

  printf -v DEPLOY_REMOTE_CMD 'POD_NAME=%q bash %q --remote %q %q %q %q %q' \
    "$pod_name" "$DEPLOY_REMOTE_DIR/${BASH_SOURCE[0]##*/}" "$DEPLOY_REMOTE_DIR" \
    "$namespace" "$selector" "$container" "$update_dir"
  DEPLOY_UPLOADED=1

  ssh "${ssh_options[@]}" -p "$port" "$target" "$DEPLOY_REMOTE_CMD"

  check_public "$archive_url" "$json_url" "$alias_url" "$size"

  cat <<EOF

发布完成。贴到下载页的内容:
  版本:     $VERSION ($BUILD)
  文件:     $apk_name
  大小:     $size bytes
  SHA-256:  $sha256
  下载:     $archive_url
证书指纹从 CI 日志取（apksigner verify --print-certs）。
EOF
}

main "$@"
