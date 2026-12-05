
#!/bin/bash
# ============================================================
# 1Panel 本地应用商店同步执行脚本
# ------------------------------------------------------------
# 功能：
#   1. 检查运行环境
#   2. 克隆指定分支的应用商店仓库
#   3. 检查应用目录
#   4. 根据清理模式清理旧应用
#   5. 同步新应用
#   6. 同步 1Panel 本地应用列表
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
    CLEANUP_MODE
    ONEPANEL_URL
    ONEPANEL_APIKEY
)

for var in "${REQUIRED_VARS[@]}"; do
    if [[ -z "${!var:-}" ]]; then
        echo "❌ 缺少必要环境变量：${var}"
        exit 3
    fi
done

# 检查清理模式

CLEANUP_MODE="${CLEANUP_MODE^^}"

if [[ "$CLEANUP_MODE" != "Y" && "$CLEANUP_MODE" != "N" ]]; then
    echo "❌ CLEANUP_MODE 只能设置为 Y 或 N"
    exit 3
fi

for cmd in git curl awk grep find; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "❌ 未安装必要命令：${cmd}"
        exit 4
    fi
done

echo "✅ 环境检查通过"

# ==================== 路径配置 ====================

LOCAL_APPS_DIR="${PANEL_ROOT}/resource/apps/local"
TMP_DIR="${LOCAL_APPS_DIR}/appstore-${GIT_BRANCH}"
TMP_NAME="${TMP_DIR##*/}"

# ==================== 清理机制 ====================

cleanup() {
    rm -rf -- "$TMP_DIR"
}

trap cleanup EXIT

# ==================== 地址规范化 ====================

ONEPANEL_URL="${ONEPANEL_URL%/}"

if [[ "$ONEPANEL_URL" != http://* && "$ONEPANEL_URL" != https://* ]]; then
    ONEPANEL_URL="http://${ONEPANEL_URL}"
fi

# ==================== MD5 兼容处理 ====================

md5_hex() {
    if command -v md5sum >/dev/null 2>&1; then
        md5sum | awk '{print $1}'
    elif command -v md5 >/dev/null 2>&1; then
        md5 -q
    else
        echo "❌ 未找到 md5sum 或 md5 命令" >&2
        return 1
    fi
}

# ==================== 开始同步 ====================

echo "=========================================="
echo "       1Panel 本地应用商店同步"
echo "=========================================="

# 1. 创建本地应用目录

mkdir -p "$LOCAL_APPS_DIR"

# 2. 克隆仓库

echo
echo "📥 正在克隆应用商店仓库..."
echo "📦 仓库地址：${GIT_REPO}"
echo "🌿 仓库分支：${GIT_BRANCH}"

rm -rf -- "$TMP_DIR"

if ! git clone \
    --branch "$GIT_BRANCH" \
    --single-branch \
    "$GIT_REPO" \
    "$TMP_DIR"; then

    echo "❌ 应用商店仓库克隆失败"
    exit 1
fi

# 3. 检查应用目录

if [[ ! -d "$TMP_DIR/apps" ]]; then
    echo "❌ 仓库中不存在 apps 应用目录"
    exit 1
fi

APP_PATHS=()

for app_path in "$TMP_DIR/apps/"*; do
    [[ -d "$app_path" ]] || continue
    APP_PATHS+=("$app_path")
done

APP_COUNT="${#APP_PATHS[@]}"

if (( APP_COUNT == 0 )); then
    echo "❌ 未发现可同步的应用，取消执行"
    exit 1
fi

echo "✅ 仓库检查通过，共发现 ${APP_COUNT} 个应用"

# 4. 清理旧应用

echo
echo "🗑️ 正在清理旧应用..."

case "$CLEANUP_MODE" in

    Y)
        echo "🔍 清理 gracelsy-* 应用"

        find "$LOCAL_APPS_DIR" \
            -mindepth 1 \
            -maxdepth 1 \
            -type d \
            -name "gracelsy-*" \
            -exec rm -rf -- {} +
        ;;

    N)
        echo "🔍 清理非 gracelsy-* 应用"

        find "$LOCAL_APPS_DIR" \
            -mindepth 1 \
            -maxdepth 1 \
            -type d \
            ! -name "gracelsy-*" \
            ! -name "$TMP_NAME" \
            -exec rm -rf -- {} +
        ;;

esac

echo "✅ 旧应用清理完成"

# 5. 同步应用

echo
echo "🔁 正在同步应用..."

for app_path in "${APP_PATHS[@]}"; do

    app_name="${app_path##*/}"
    local_app_path="${LOCAL_APPS_DIR}/${app_name}"

    echo "🔁 正在同步应用：${app_name}"

    cp -a -- "$app_path" "$local_app_path"

done

echo "✅ 应用同步完成，共更新 ${APP_COUNT} 个应用"

# 6. 清理临时目录

cleanup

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

RESPONSE="$(
    curl -ksS \
        --connect-timeout 10 \
        --max-time 60 \
        -X POST \
        "${ONEPANEL_URL}/api/v2/apps/sync/local" \
        -H "Content-Type: application/json" \
        -H "1Panel-Timestamp: ${TIMESTAMP}" \
        -H "1Panel-Token: ${TOKEN}" \
        "${NODE_HEADER[@]}" \
        -d "{\"taskID\":\"${TASK_ID}\"}"
)" || {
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
echo "✅ 应用同步数量：${APP_COUNT}"
echo "✅ 使用仓库分支：${GIT_BRANCH}"
echo "✅ 清理模式：${CLEANUP_MODE}"
echo "✅ 1Panel 应用列表刷新成功"
echo "📋 任务 ID：${TASK_ID}"
echo "=========================================="
