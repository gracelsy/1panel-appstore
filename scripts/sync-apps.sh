
#!/bin/bash
# ============================================================
# 1Panel 本地应用商店同步脚本
# ============================================================

set -Eeuo pipefail
IFS=$'\n\t'

# ==================== 基础配置 ====================

PANEL_ROOT="${PANEL_ROOT:-/opt/1panel}"
GIT_REPO="${GIT_REPO:-https://github.com/willow-god/appstore}"
GIT_BRANCH="${GIT_BRANCH:-main}"
CLEANUP_MODE="${CLEANUP_MODE:-Y}"

LOCAL_APPS_DIR="${PANEL_ROOT}/resource/apps/local"
TMP_DIR="${LOCAL_APPS_DIR}/appstore-${GIT_BRANCH}"
DB_FILE="${PANEL_ROOT}/db/agent.db"

ONEPANEL_URL="${ONEPANEL_URL:-}"
ONEPANEL_APIKEY="${ONEPANEL_APIKEY:-}"
ONEPANEL_NODE="${ONEPANEL_NODE:-}"

# ==================== 输出函数 ====================

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    log "❌ $*"
}

success() {
    log "✅ $*"
}

# ==================== 退出清理 ====================

cleanup() {
    if [[ -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}

trap cleanup EXIT

# ==================== 环境检查 ====================

log "正在检查运行环境..."

if [[ $EUID -ne 0 ]]; then
    error "请使用 root 用户执行"
    exit 1
fi

for cmd in git curl md5sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        error "缺少必要命令：$cmd"
        exit 1
    fi
done

# ==================== SQLite3 检查 ====================

log "正在检查 SQLite3..."

if ! command -v sqlite3 >/dev/null 2>&1; then
    error "未安装 SQLite3"
    log "请先安装 SQLite3 后重新执行"
    exit 1
fi

success "SQLite3 已安装"

# ==================== 数据库检查 ====================

log "正在检查 1Panel 数据库..."

if [[ ! -f "$DB_FILE" ]]; then
    error "1Panel 数据库不存在：$DB_FILE"
    exit 1
fi

if ! DB_CHECK="$(sqlite3 -readonly "$DB_FILE" "PRAGMA quick_check;" 2>/dev/null)" \
    || [[ "$DB_CHECK" != "ok" ]]; then
    error "1Panel 数据库不可用"
    exit 1
fi

success "1Panel 数据库可正常使用"

# ==================== 数据库结构检查 ====================

log "正在检查数据库结构..."

REQUIRED_TABLES=("apps" "app_installs" "app_details")

for table in "${REQUIRED_TABLES[@]}"; do
    TABLE_EXISTS="$(sqlite3 -readonly "$DB_FILE" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='$table';")"

    if [[ "$TABLE_EXISTS" != "1" ]]; then
        error "数据库缺少必要的数据表：$table"
        exit 1
    fi
done

# 检查必要字段
REQUIRED_COLUMNS=(
    "apps:id"
    "apps:key"
    "apps:resource"
    "app_installs:app_id"
    "app_installs:app_detail_id"
    "app_details:id"
    "app_details:app_id"
    "app_details:version"
)

for item in "${REQUIRED_COLUMNS[@]}"; do
    TABLE="${item%%:*}"
    COLUMN="${item#*:}"

    COLUMN_EXISTS="$(sqlite3 -readonly "$DB_FILE" \
        "SELECT COUNT(*) FROM pragma_table_info('$TABLE') WHERE name='$COLUMN';")"

    if [[ "$COLUMN_EXISTS" != "1" ]]; then
        error "数据库字段不存在：${TABLE}.${COLUMN}"
        exit 1
    fi
done

success "数据库结构检查通过"

# ==================== 查询已安装应用 ====================

log "正在查询已安装应用..."

INSTALLED_APPS="$(sqlite3 -readonly -separator '|' "$DB_FILE" "
SELECT
    a.key,
    GROUP_CONCAT(DISTINCT ad.version)
FROM apps a
INNER JOIN app_installs ai
    ON ai.app_id = a.id
LEFT JOIN app_details ad
    ON ad.id = ai.app_detail_id
    AND ad.app_id = a.id
WHERE a.resource = 'local'
GROUP BY a.id, a.key;
")"

declare -A INSTALLED_MAP=()

if [[ -n "$INSTALLED_APPS" ]]; then
    while IFS='|' read -r APP_KEY APP_VERSION; do
        [[ -z "$APP_KEY" ]] && continue

        INSTALLED_MAP["$APP_KEY"]="$APP_VERSION"

        log "已安装：${APP_KEY}（版本：${APP_VERSION:-未知}）"
    done <<< "$INSTALLED_APPS"
fi

success "已安装应用查询完成，共 ${#INSTALLED_MAP[@]} 个"

# ==================== 参数检查 ====================

if [[ "$CLEANUP_MODE" != "Y" && "$CLEANUP_MODE" != "N" ]]; then
    error "CLEANUP_MODE 只能设置为 Y 或 N"
    exit 1
fi

if [[ -z "$ONEPANEL_URL" || -z "$ONEPANEL_APIKEY" ]]; then
    error "请配置 ONEPANEL_URL 和 ONEPANEL_APIKEY"
    exit 1
fi

# ==================== 克隆应用仓库 ====================

log "正在获取应用仓库..."

rm -rf -- "$TMP_DIR"

if ! git clone \
    --branch "$GIT_BRANCH" \
    --single-branch \
    "$GIT_REPO" \
    "$TMP_DIR"; then
    error "应用仓库克隆失败"
    exit 1
fi

success "应用仓库获取成功"

# ==================== 检查应用目录 ====================

SOURCE_APPS_DIR="${TMP_DIR}/apps"

if [[ ! -d "$SOURCE_APPS_DIR" ]]; then
    error "仓库中不存在 apps 目录"
    exit 1
fi

if ! find "$SOURCE_APPS_DIR" \
    -mindepth 1 -maxdepth 1 -type d -print -quit | grep -q .; then
    error "仓库 apps 目录为空"
    exit 1
fi

mkdir -p "$LOCAL_APPS_DIR"

# ==================== 清理旧应用 ====================

log "正在检查本地应用..."

while IFS= read -r -d '' APP_DIR; do
    APP_NAME="$(basename "$APP_DIR")"

    # 保留已安装应用
    if [[ -n "${INSTALLED_MAP[$APP_NAME]+exists}" ]]; then
        log "保留已安装应用：${APP_NAME}（版本：${INSTALLED_MAP[$APP_NAME]:-未知}）"
        continue
    fi

    case "$CLEANUP_MODE" in
        Y)
            # Y：清理 gracelsy-* 应用
            if [[ "$APP_NAME" == gracelsy-* ]]; then
                rm -rf -- "$APP_DIR"
                log "已删除旧应用：${APP_NAME}"
            fi
            ;;

        N)
            # N：清理非 gracelsy-* 应用
            if [[ "$APP_NAME" != gracelsy-* ]]; then
                rm -rf -- "$APP_DIR"
                log "已删除旧应用：${APP_NAME}"
            fi
            ;;
    esac

done < <(
    find "$LOCAL_APPS_DIR" \
        -mindepth 1 \
        -maxdepth 1 \
        -type d \
        ! -path "$TMP_DIR" \
        -print0
)

# ==================== 同步新应用 ====================

log "正在同步应用文件..."

while IFS= read -r -d '' APP_DIR; do
    APP_NAME="$(basename "$APP_DIR")"

    # 已安装应用不覆盖
    if [[ -n "${INSTALLED_MAP[$APP_NAME]+exists}" ]]; then
        log "跳过已安装应用：${APP_NAME}"
        continue
    fi

    cp -a "$APP_DIR" "$LOCAL_APPS_DIR/"
    success "同步应用：${APP_NAME}"

done < <(
    find "$SOURCE_APPS_DIR" \
        -mindepth 1 \
        -maxdepth 1 \
        -type d \
        -print0
)

# ==================== 刷新 1Panel 应用列表 ====================

log "正在刷新 1Panel 本地应用列表..."

TIMESTAMP="$(date +%s)"
TOKEN="$(echo -n "1panel${ONEPANEL_APIKEY}${TIMESTAMP}" | md5sum | awk '{print $1}')"

API_URL="${ONEPANEL_URL%/}/api/v2/apps/sync/local"

CURL_ARGS=(
    -fsS
    -X POST
    "$API_URL"
    -H "1Panel-Token: ${TOKEN}"
    -H "1Panel-Timestamp: ${TIMESTAMP}"
    -H "Content-Type: application/json"
)

if [[ -n "$ONEPANEL_NODE" ]]; then
    CURL_ARGS+=(-H "CurrentNode: ${ONEPANEL_NODE}")
fi

if ! API_RESPONSE="$(curl "${CURL_ARGS[@]}" -d '{}')"; then
    error "刷新 1Panel 应用列表失败"
    exit 1
fi

success "1Panel 应用列表刷新请求已发送"

echo "$API_RESPONSE"

# ==================== 执行完成 ====================

success "本地应用商店同步完成"
