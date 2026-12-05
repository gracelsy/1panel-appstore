#!/bin/bash
# ============================================================
# 1Panel 本地应用商店同步执行脚本
# ------------------------------------------------------------
# 功能：
#   1. 检查运行环境
#   2. 克隆指定分支的应用商店仓库
#   3. 检查应用目录
#   4. 根据前缀修改仓库应用目录及 data.yml 标识
#   5. 删除本地指定前缀的旧应用
#   6. 完整同步仓库应用
#   7. 同步 1Panel 本地应用列表
#
# 删除规则说明（重要）：
#   第 5 步会删除本地应用目录
#     ${PANEL_ROOT}/resource/apps/local
#   下所有“目录名以 PREFIX 开头”的普通目录。
#   PREFIX 为 APP_PREFIX 去掉末尾 * 后的字符串，
#   例如 APP_PREFIX=gracelsy-* 时 PREFIX=gracelsy-，
#   即会删除所有 gracelsy- 开头的本地应用目录。
#
#   这意味着：
#   - 不仅会删除本脚本之前同步进来的应用，
#     也会删除任何手动创建、但目录名恰好以 PREFIX
#     开头的本地应用。
#   - 符号链接不会被删除（第 5 步只处理普通目录）。
#   - 名称不以 PREFIX 开头的本地应用不会被触碰。
#
#   如需保留某些同前缀的手动应用，请：
#   - 调整 APP_PREFIX，使其不覆盖这些应用；或
#   - 在运行脚本前将这些应用移出 local 目录。
#
# 配置变量由入口脚本 sync.sh 提供。
# 不依赖其他脚本。
# ============================================================

set -Eeuo pipefail
IFS=$'\n\t'

# ==================== 环境检查 ====================

REQUIRED_VARS=(
    PANEL_ROOT
    GIT_REPO
    GIT_BRANCH
    APP_PREFIX
    ONEPANEL_URL
    ONEPANEL_APIKEY
)

for var in "${REQUIRED_VARS[@]}"; do
    if [[ -z "${!var:-}" ]]; then
        echo "❌ 缺少必要环境变量：${var}"
        exit 3
    fi
done

# 检查$APP_PREFIX变量 前缀格式

if [[ ! "$APP_PREFIX" =~ ^[a-zA-Z0-9_-]+\*$ ]]; then
    echo "❌ APP_PREFIX 格式不正确，例如 gracelsy-*"
    exit 3
fi

PREFIX="${APP_PREFIX%\*}"

# 检查必要命令

for cmd in git curl awk grep python3 sqlite3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "❌ 未安装必要命令：${cmd}"
        exit 4
    fi
done

if ! command -v md5sum >/dev/null 2>&1 && \
   ! command -v md5 >/dev/null 2>&1; then
    echo "❌ 未找到 md5sum 或 md5 命令，二者至少需要一个"
    exit 4
fi

echo "✅ 环境检查通过"

# ==================== 路径配置 ====================

LOCAL_APPS_DIR="${PANEL_ROOT}/resource/apps/local"

mkdir -p "$LOCAL_APPS_DIR"

# ==================== 临时目录 ====================

TMP_DIR=""

cleanup() {
    if [[ -n "${TMP_DIR:-}" && \
          "$TMP_DIR" == "$LOCAL_APPS_DIR"/.appstore-sync.* ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}

trap cleanup EXIT

TMP_DIR="$(mktemp -d "${LOCAL_APPS_DIR}/.appstore-sync.XXXXXX")"

SOURCE_DIR="${TMP_DIR}/repo"
SOURCE_APPS_DIR="${SOURCE_DIR}/apps"
STAGE_DIR="${TMP_DIR}/staged"

mkdir -p "$STAGE_DIR"

# ==================== 地址规范化 ====================

ONEPANEL_URL="${ONEPANEL_URL%/}"

if [[ "$ONEPANEL_URL" != http://* && \
      "$ONEPANEL_URL" != https://* ]]; then
    ONEPANEL_URL="http://${ONEPANEL_URL}"
fi

# ==================== MD5 兼容处理 ====================

md5_hex() {
    if command -v md5sum >/dev/null 2>&1; then
        md5sum | awk '{print $1}'
    elif command -v md5 >/dev/null 2>&1; then
        md5 -q
    else
        return 1
    fi
}

# ==================== 开始同步 ====================

echo "=========================================="
echo "       1Panel 本地应用商店同步"
echo "=========================================="

echo "📦 仓库地址：${GIT_REPO}"
echo "🌿 仓库分支：${GIT_BRANCH}"
echo "🏷️ 应用前缀：${APP_PREFIX}"

# 1. 克隆仓库

echo
echo "📥 正在克隆应用商店仓库..."

if ! git clone \
    --branch "$GIT_BRANCH" \
    --single-branch \
    "$GIT_REPO" \
    "$SOURCE_DIR"; then

    echo "❌ 应用商店仓库克隆失败"
    exit 1
fi

echo "✅ 仓库克隆成功"

# 2. 检查应用目录

echo
echo "🔍 正在检查仓库应用目录..."

if [[ ! -d "$SOURCE_APPS_DIR" ]]; then
    echo "❌ 仓库中不存在 apps 应用目录"
    exit 1
fi

APP_PATHS=()

for app_path in "$SOURCE_APPS_DIR/"*; do
    [[ -d "$app_path" ]] || continue
    APP_PATHS+=("$app_path")
done

APP_COUNT="${#APP_PATHS[@]}"

if (( APP_COUNT == 0 )); then
    echo "❌ 未发现可同步的应用，取消执行"
    exit 1
fi

echo "✅ 仓库检查通过，共发现 ${APP_COUNT} 个应用"

# 3. 修改仓库应用目录及标识前缀

NEED_PREFIX_REWRITE=0

for app_path in "${APP_PATHS[@]}"; do
    app_name="${app_path##*/}"
    if [[ "$app_name" != "$PREFIX"* ]]; then
        NEED_PREFIX_REWRITE=1
        break
    fi
done

if (( NEED_PREFIX_REWRITE == 1 )); then

    echo
    echo "🔧 检测到未带前缀的应用，正在修改仓库应用目录及标识前缀..."

    # 检查目标目录，避免重命名冲突

    for app_path in "${APP_PATHS[@]}"; do

        app_name="${app_path##*/}"

        [[ "$app_name" == "$PREFIX"* ]] && continue

        new_app_path="${SOURCE_APPS_DIR}/${PREFIX}${app_name}"

        if [[ -e "$new_app_path" ]]; then
            echo "❌ 目标应用目录已存在：${new_app_path}"
            exit 1
        fi

    done

    # 修改应用目录及 data.yml

    for app_path in "${APP_PATHS[@]}"; do

        app_name="${app_path##*/}"

        [[ "$app_name" == "$PREFIX"* ]] && continue

        data_file="${app_path}/data.yml"

        if [[ -f "$data_file" ]]; then

            python3 - "$data_file" "$PREFIX" <<'PY'
import re
import sys
from pathlib import Path

file = Path(sys.argv[1])
prefix = sys.argv[2]

lines = file.read_text(encoding="utf-8").splitlines(keepends=True)

in_section = False
section_indent = 0

for i, line in enumerate(lines):

    if not in_section:
        match = re.match(
            r"^([ \t]*)additionalProperties:\s*(?:#.*)?(?:\r?\n)?$",
            line
        )

        if match:
            in_section = True
            section_indent = len(match.group(1).expandtabs(8))

        continue

    if line.strip():
        indent = len(line) - len(line.lstrip(" \t"))
        indent = len(line[:indent].expandtabs(8))

        if indent <= section_indent:
            in_section = False
            continue

    match = re.match(
        r"""^([ \t]+key:\s*)(['"]?)([^'"#\s]+)(['"]?)(\s*(?:#.*)?\r?\n?)$""",
        line
    )

    if match:
        value = match.group(3)

        if not value.startswith(prefix):
            lines[i] = (
                f"{match.group(1)}{match.group(2)}"
                f"{prefix}{value}{match.group(4)}{match.group(5)}"
            )

        break

file.write_text("".join(lines), encoding="utf-8")
PY

        fi

        mv -- "$app_path" "${SOURCE_APPS_DIR}/${PREFIX}${app_name}"

    done

else

    echo
    echo "ℹ️ 所有应用均已带前缀 ${PREFIX}，跳过应用目录及标识修改"

fi

# 重新收集修改后的应用目录

APP_PATHS=()

for app_path in "$SOURCE_APPS_DIR/"*; do
    [[ -d "$app_path" ]] || continue
    APP_PATHS+=("$app_path")
done

APP_COUNT="${#APP_PATHS[@]}"

# 4. 预先准备所有应用

echo
echo "📦 正在准备应用文件..."

for app_path in "${APP_PATHS[@]}"; do

    app_name="${app_path##*/}"

    echo "📦 正在准备：${app_name}"

    cp -a -- "$app_path" "$STAGE_DIR/"

done

echo "✅ 所有应用准备完成，共 ${APP_COUNT} 个"

# 5. 删除本地指定前缀的旧应用

echo
echo "🗑️ 正在清理本地旧应用..."
echo "   删除范围：${LOCAL_APPS_DIR} 下目录名以 ${PREFIX} 开头的普通目录"
echo "   注意：同前缀的手动应用也会被删除，符号链接不受影响"

DELETE_COUNT=0

for local_path in "$LOCAL_APPS_DIR"/*; do

    [[ -d "$local_path" && ! -L "$local_path" ]] || continue

    app_name="${local_path##*/}"

    if [[ "$app_name" == "$PREFIX"* ]]; then

        echo "🗑️ 删除旧应用：${app_name}"

        rm -rf -- "$local_path"

        ((DELETE_COUNT += 1))

    fi

done

echo "✅ 本地旧应用清理完成，共删除 ${DELETE_COUNT} 个"

# 6. 同步仓库应用

echo
echo "🔁 正在同步应用..."

SYNC_COUNT=0

for app_path in "$STAGE_DIR"/*; do

    [[ -d "$app_path" || -L "$app_path" ]] || continue

    app_name="${app_path##*/}"
    local_app_path="${LOCAL_APPS_DIR}/${app_name}"

    echo "🔁 正在同步应用：${app_name}"

    # 清理同名旧目录，避免 cp 合并残留文件

    if [[ -e "$local_app_path" || -L "$local_app_path" ]]; then
        rm -rf -- "$local_app_path"
    fi

    mv -- "$app_path" "$local_app_path"

    ((SYNC_COUNT += 1))

done

echo "✅ 应用同步完成，共更新 ${SYNC_COUNT} 个应用"

# 7. 清理临时目录

cleanup
TMP_DIR=""

echo "🧹 临时目录清理完成"

# ==================== 同步 1Panel 应用列表 ====================

echo
echo "🔄 正在同步 1Panel 本地应用列表..."

# 生成任务 ID

TASK_ID="$(
    cat /proc/sys/kernel/random/uuid 2>/dev/null ||
    uuidgen 2>/dev/null ||
    printf 'task-%s-%s' "$(date +%s)" "$RANDOM"
)"

TIMESTAMP="$(date +%s)"

# 生成 API Token

TOKEN="$(
    printf '%s' "1panel${ONEPANEL_APIKEY}${TIMESTAMP}" | md5_hex
)"

# 节点请求头

NODE_HEADER=()

if [[ -n "${ONEPANEL_NODE:-}" ]]; then
    NODE_HEADER=(-H "CurrentNode: ${ONEPANEL_NODE}")
fi

# 调用 1Panel API

CURL_ARGS=(
    -ksS
    --connect-timeout 10
    --max-time 60
    -X POST
    "${ONEPANEL_URL}/api/v2/apps/sync/local"
    -H "Content-Type: application/json"
    -H "1Panel-Timestamp: ${TIMESTAMP}"
    -H "1Panel-Token: ${TOKEN}"
    -d "{\"taskID\":\"${TASK_ID}\"}"
)

if [[ ${#NODE_HEADER[@]} -gt 0 ]]; then
    CURL_ARGS+=("${NODE_HEADER[@]}")
fi

RESPONSE="$(curl "${CURL_ARGS[@]}")" || {
    echo "❌ 1Panel API 请求失败，请检查面板地址及网络连接"
    exit 1
}

# 检查 API 返回结果

if ! grep -Eq '"code"[[:space:]]*:[[:space:]]*200([,}])' <<< "$RESPONSE"; then
    echo "❌ 1Panel 应用列表刷新失败"
    echo "返回信息：$RESPONSE"
    exit 1
fi

# ==================== 执行完成 ====================

echo "=========================================="
echo "             同步执行完成"
echo "=========================================="
echo "✅ 应用同步数量：${SYNC_COUNT}"
echo "🗑️ 清理旧应用数量：${DELETE_COUNT}"
echo "✅ 使用仓库分支：${GIT_BRANCH}"
echo "✅ 应用前缀：${APP_PREFIX}"
echo "✅ 1Panel 应用列表刷新成功"
echo "📋 任务 ID：${TASK_ID}"
echo "=========================================="
