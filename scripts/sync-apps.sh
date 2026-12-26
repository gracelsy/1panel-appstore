#!/bin/bash
# ============================================================
# 1Panel 本地应用商店同步执行脚本
# ------------------------------------------------------------
# 功能（详见 scripts/sync-apps-README.md）：
#   1. 开工前检查：环境变量、命令、临时目录
#   2. 拉取仓库：克隆指定分支，确认 apps 应用目录
#   3. 统一改名：应用目录及 data.yml 的 key 加前缀
#   4. 查询数据库：取出已安装版本名单
#   5. 清理与同步：暂存备齐 -> 删未安装版本 -> 全量同步
#   6. 通知面板：调 API 刷新本地应用列表
#
#
# 目录结构说明（重要）：
#   apps/
#     <app_name>/
#       latest/           ← 版本目录（任意名字都视为版本）
#       latest-1.1.1/     ← 版本目录
#       1.1.0/            ← 版本目录
#       1.1.1-xxx/        ← 版本目录
#       .......           ← 其他应用级文件
#
#
# 配置变量由入口脚本 sync.sh 提供。
# 不依赖其他脚本。
# ============================================================

set -Eeuo pipefail
IFS=$'\n\t'

# ==================== 1. 开工前检查 ====================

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

# 检查 $APP_PREFIX 前缀格式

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
AGENT_DB="${PANEL_ROOT}/db/agent.db"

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

# ==================== 开始执行 ====================

echo "=========================================="
echo "       1Panel 本地应用商店同步"
echo "=========================================="

echo "📦 仓库地址：${GIT_REPO}"
echo "🌿 仓库分支：${GIT_BRANCH}"
echo "🏷️ 应用前缀：${APP_PREFIX}"

# 2. 拉取仓库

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

# 2.1 检查应用目录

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

# 3. 统一改名（应用目录及 data.yml 标识前缀）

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
        indent_chars = len(line) - len(line.lstrip(" \t"))
        indent = len(line[:indent_chars].expandtabs(8))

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

if (( APP_COUNT == 0 )); then
    echo "❌ 前缀修改后未发现可同步的应用，取消执行"
    exit 1
fi

# 4. 查询数据库（已安装版本名单）

echo
echo "🔍 正在查询已安装的本地应用版本..."

if [[ ! -f "$AGENT_DB" ]]; then
    echo "❌ 未找到 ${AGENT_DB}，无法确定已安装版本，中止执行以避免误删"
    exit 1
fi

# 注意：SUBSTR(a.key, 6) 是按 resource='local' 时 key 形如 "local<app>"
# （"local" 后直接跟应用名，无连字符）去掉前 5 个字符得到应用名。
# 若 1Panel 调整了 key 前缀格式，此偏移需同步修改；
# 可对照下方打印的「DB 已安装样本」核对 key/version 与目录名是否一致。
INSTALLED_VERSIONS="$(
    sqlite3 -noheader -separator '/' "$AGENT_DB" "
        SELECT
            SUBSTR(a.key, 6) || '/' || ad.version
        FROM apps a
        INNER JOIN app_installs ai ON ai.app_id = a.id
        INNER JOIN app_details ad ON ad.id = ai.app_detail_id
        WHERE a.resource = 'local'
          AND ad.version IS NOT NULL
          AND TRIM(ad.version) != ''
    "
)" || {
    echo "❌ 查询 ${AGENT_DB} 失败，无法确定已安装版本，中止执行以避免误删"
    exit 1
}

# 用关联数组存储，避免循环内 grep 的 O(n^2) 与特殊字符问题
declare -A INSTALLED_MAP=()

if [[ -z "$INSTALLED_VERSIONS" ]]; then
    echo "ℹ️ 未查询到已安装的本地应用版本（可能尚未安装任何本地应用），继续执行"
else
    echo "✅ 已安装版本："
    while IFS= read -r v; do
        [[ -n "$v" ]] || continue
        INSTALLED_MAP["$v"]=1
        echo "   - ${v}"
    done <<< "$INSTALLED_VERSIONS"
fi

# 调试样本（首次运行建议核对 key 与 version 是否与目录名一致）
echo
echo "🔎 DB 已安装样本（前 5 条，用于核对 key/version 与目录名是否一致）："
sqlite3 -noheader "$AGENT_DB" "
    SELECT a.key || ' | ' || ad.version
    FROM apps a
    INNER JOIN app_installs ai ON ai.app_id = a.id
    INNER JOIN app_details ad ON ad.id = ai.app_detail_id
    WHERE a.resource = 'local'
    LIMIT 5;
" || true

# 5.1 暂存：预先准备所有应用（按应用/版本粒度，含应用级文件）

echo
echo "📦 正在准备应用文件..."

STAGE_COUNT=0

for app_path in "${APP_PATHS[@]}"; do

    app_name="${app_path##*/}"

    mkdir -p "${STAGE_DIR}/${app_name}"

    # 5.1.1 复制应用级文件（data.yml / logo 等，非目录），总是复制
    while IFS= read -r -d '' f; do
        cp -a -- "$f" "${STAGE_DIR}/${app_name}/"
    done < <(find "$app_path" -mindepth 1 -maxdepth 1 -type f -print0)

    # 5.1.2 复制所有版本子目录（不做名字校验，全部视为版本）
    for version_path in "$app_path"/*; do

        [[ -d "$version_path" ]] || continue

        version_name="${version_path##*/}"

        echo "📦 正在准备：${app_name}/${version_name}"

        cp -a -- "$version_path" "${STAGE_DIR}/${app_name}/"

        STAGE_COUNT=$((STAGE_COUNT + 1))

    done

done

echo "✅ 所有应用准备完成，共 ${STAGE_COUNT} 个版本"

# 5.2 清理：删除本地指定前缀的未安装版本（保留已安装版本）

echo
echo "🗑️ 正在清理本地未安装版本..."
echo "   删除范围：${LOCAL_APPS_DIR} 下目录名以 ${PREFIX} 开头的应用中的未安装版本目录"
echo "   已安装版本会保留，符号链接不受影响"

DELETE_COUNT=0
KEEP_COUNT=0

for local_app_path in "$LOCAL_APPS_DIR"/*; do

    [[ -d "$local_app_path" && ! -L "$local_app_path" ]] || continue

    app_name="${local_app_path##*/}"

    [[ "$app_name" == "$PREFIX"* ]] || continue

    # 本地应用目录下所有子目录都视为版本目录，参与对比
    for version_path in "$local_app_path"/*; do

        [[ -d "$version_path" && ! -L "$version_path" ]] || continue

        version_name="${version_path##*/}"
        key="${app_name}/${version_name}"

        if [[ -n "${INSTALLED_MAP[$key]:-}" ]]; then
            echo "📌 保留已安装版本：${key}"
            KEEP_COUNT=$((KEEP_COUNT + 1))
            continue
        fi

        echo "🗑️ 删除旧版本：${key}"
        rm -rf -- "$version_path"
        DELETE_COUNT=$((DELETE_COUNT + 1))

    done

    # 应用目录下已无任何条目（版本目录全删且无应用级文件）才删应用目录
    if [[ -d "$local_app_path" ]] && \
       [[ -z "$(find "$local_app_path" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        rmdir -- "$local_app_path" 2>/dev/null || true
    fi

done

echo "✅ 本地旧应用清理完成，删除 ${DELETE_COUNT} 个版本，保留 ${KEEP_COUNT} 个已安装版本"

# 5.3 同步：仓库应用（应用级文件总是覆盖；版本目录全部同步，含已安装版本）

echo
echo "🔁 正在同步应用..."

SYNC_COUNT=0
INSTALLED_SYNC_COUNT=0

for staged_app_path in "$STAGE_DIR"/*; do

    [[ -d "$staged_app_path" ]] || continue

    app_name="${staged_app_path##*/}"
    local_app_path="${LOCAL_APPS_DIR}/${app_name}"

    mkdir -p "$local_app_path"

    # 5.3.1 应用级文件（data.yml / logo 等），总是覆盖；本地符号链接不碰
    while IFS= read -r -d '' f; do

        base="${f##*/}"
        target="${local_app_path}/${base}"

        if [[ -L "$target" ]]; then
            echo "📌 跳过符号链接文件：${app_name}/${base}"
            continue
        fi

        echo "🔁 同步应用文件：${app_name}/${base}"

        if [[ -e "$target" ]]; then
            rm -rf -- "$target"
        fi

        mv -- "$f" "$target"

    done < <(find "$staged_app_path" -mindepth 1 -maxdepth 1 -type f -print0)

    # 5.3.2 版本目录：全部同步（含已安装版本）；本地符号链接不碰
    for staged_version_path in "$staged_app_path"/*; do

        [[ -d "$staged_version_path" ]] || continue

        version_name="${staged_version_path##*/}"
        key="${app_name}/${version_name}"
        local_version_path="${local_app_path}/${version_name}"

        if [[ -L "$local_version_path" ]]; then
            echo "📌 跳过符号链接版本：${key}"
            continue
        fi

        if [[ -n "${INSTALLED_MAP[$key]:-}" ]]; then
            echo "🔁 正在同步（已安装版本）：${key}"
        else
            echo "🔁 正在同步：${key}"
        fi

        if [[ -e "$local_version_path" ]]; then
            rm -rf -- "$local_version_path"
        fi

        mv -- "$staged_version_path" "$local_version_path"

        SYNC_COUNT=$((SYNC_COUNT + 1))

        if [[ -n "${INSTALLED_MAP[$key]:-}" ]]; then
            INSTALLED_SYNC_COUNT=$((INSTALLED_SYNC_COUNT + 1))
        fi

    done

    rmdir -- "$staged_app_path" 2>/dev/null || true

done

echo "✅ 应用同步完成，更新 ${SYNC_COUNT} 个版本（其中同步覆盖已安装版本 ${INSTALLED_SYNC_COUNT} 个）"

# 5.4 清理临时目录

cleanup
TMP_DIR=""

echo "🧹 临时目录清理完成"

# ==================== 6. 通知面板刷新应用列表 ====================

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

# 检查 API 返回结果（用 python3 解析 JSON，避免正则误判）

if ! python3 - "$RESPONSE" <<'PY'
import json
import sys

try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)

sys.exit(0 if str(data.get("code")) == "200" else 1)
PY
then
    echo "❌ 1Panel 应用列表刷新失败"
    echo "返回信息：$RESPONSE"
    exit 1
fi

# ==================== 执行完成 ====================

echo "=========================================="
echo "             同步执行完成"
echo "=========================================="
echo "✅ 应用同步版本数：${SYNC_COUNT}"
echo "🔁 同步覆盖已安装版本数：${INSTALLED_SYNC_COUNT}"
echo "🗑️ 清理未安装版本数：${DELETE_COUNT}"
echo "📌 清理阶段保留已安装版本数：${KEEP_COUNT}"
echo "✅ 使用仓库分支：${GIT_BRANCH}"
echo "✅ 应用前缀：${APP_PREFIX}"
echo "✅ 1Panel 应用列表刷新成功"
echo "📋 任务 ID：${TASK_ID}"
echo "=========================================="
