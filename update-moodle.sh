#!/bin/bash
set -euo pipefail

# Softaculous-style Auto-Adapting Moodle Updater
# Usage:
#   ./update-moodle.sh                  -> auto-fetch latest stable release, pull GHCR (or build locally), backup DB & upgrade
#   ./update-moodle.sh v5.3.2           -> adapt & upgrade to a specific Moodle GitHub tag
#   ./update-moodle.sh --build          -> force local Docker build instead of pulling prebuilt GHCR image
#   ./update-moodle.sh --check          -> dry-run: inspect target tag & print resolved PHP/DB/extension changes
#   ./update-moodle.sh --if-available   -> ideal for cron: exit cleanly if already running latest release & digest

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ENV_FILE=".env"
BACKUP_DIR="${SCRIPT_DIR}/backups"
LOCK_DIR="${SCRIPT_DIR}/.update.lock"

if [ ! -f "$ENV_FILE" ]; then
    echo "ERROR: $ENV_FILE not found in $SCRIPT_DIR"
    exit 1
fi

get_env_val() {
    local key="$1"
    local default="${2:-}"
    local val
    val=$(grep -E "^${key}=" "$ENV_FILE" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" || true)
    echo "${val:-$default}"
}

upsert_env_val() {
    local key="$1"
    local val="$2"
    if grep -qE "^${key}=" "$ENV_FILE"; then
        sed -i.bak "s|^${key}=.*|${key}=${val}|" "$ENV_FILE"
        rm -f "${ENV_FILE}.bak"
    else
        printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
    fi
}

cleanup() {
    rm -f "${RESOLVED_ENV:-}"
    rmdir "$LOCK_DIR" 2>/dev/null || true
}

CHECK_ONLY=false
IF_AVAILABLE=false
FORCE_BUILD=false
TARGET_VERSION=""

for arg in "$@"; do
    case "$arg" in
        --check)
            CHECK_ONLY=true
            ;;
        --if-available)
            IF_AVAILABLE=true
            ;;
        --build)
            FORCE_BUILD=true
            ;;
        -h|--help)
            sed -n '4,11p' "$0"
            exit 0
            ;;
        *)
            TARGET_VERSION="$arg"
            ;;
    esac
done

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "ERROR: Another update is already running ($LOCK_DIR exists)."
    exit 1
fi
RESOLVED_ENV="$(mktemp "${TMPDIR:-/tmp}/moodle-resolved.XXXXXX")"
trap cleanup EXIT

CURRENT_VERSION=$(get_env_val "MOODLE_VERSION")
CURRENT_IMAGE=$(get_env_val "MOODLE_IMAGE" "ghcr.io/nashnoor2/moodle-docker")
CURRENT_IMAGE_TAG=$(get_env_val "MOODLE_IMAGE_TAG" "")
CURRENT_PHP=$(get_env_val "PHP_VERSION" "8.4")
CURRENT_MARIADB_IMAGE=$(get_env_val "MARIADB_IMAGE" "mariadb:lts")
DB_NAME=$(get_env_val "MOODLE_DB_NAME" "moodle")
DB_ROOT_PASS=$(get_env_val "MOODLE_DB_ROOT_PASS" "")

if [ -z "$TARGET_VERSION" ]; then
    echo "Checking GitHub for the latest stable Moodle release..."
    TARGET_VERSION=$(curl -fsSL "https://api.github.com/repos/moodle/moodle/tags?per_page=30" \
        | grep -oE '"name": "v[0-9]+\.[0-9]+\.[0-9]+"' \
        | head -n 1 \
        | cut -d'"' -f4)
fi

if [ -z "$TARGET_VERSION" ]; then
    echo "ERROR: Unable to determine target Moodle version."
    exit 1
fi

if [ "$IF_AVAILABLE" = "true" ] && [ "$CURRENT_VERSION" = "$TARGET_VERSION" ]; then
    LOCAL_DIGEST=$(docker inspect --format '{{index .RepoDigests 0}}' "${CURRENT_IMAGE}:${TARGET_VERSION}" 2>/dev/null | cut -d'@' -f2 || true)
    REMOTE_DIGEST=$(docker buildx imagetools inspect "${CURRENT_IMAGE}:${TARGET_VERSION}" --format '{{.Manifest.Digest}}' 2>/dev/null || true)
    if [ -z "$REMOTE_DIGEST" ] || [ "$LOCAL_DIGEST" = "$REMOTE_DIGEST" ]; then
        echo "Already running latest Moodle (${CURRENT_VERSION}); nothing to do."
        exit 0
    fi
    echo "Newer GHCR digest detected for ${CURRENT_IMAGE}:${TARGET_VERSION} (${REMOTE_DIGEST}); updating..."
fi

# Verify tag exists on GitHub
if ! curl -fsSI "https://github.com/moodle/moodle/archive/refs/tags/${TARGET_VERSION}.tar.gz" >/dev/null; then
    echo "ERROR: Moodle release tag '${TARGET_VERSION}' not found on GitHub."
    exit 1
fi

# Inspect running MariaDB and Moodle release (if stack is up)
RUNNING_MARIADB_VERSION=""
if docker ps --format '{{.Names}}' | grep -qx 'moodle-db' && [ -n "$DB_ROOT_PASS" ]; then
    RUNNING_MARIADB_VERSION=$(docker exec -e DB_ROOT_PASS="$DB_ROOT_PASS" moodle-db \
        sh -c 'mariadb -uroot -p"$DB_ROOT_PASS" -Nse "SELECT VERSION();" 2>/dev/null' | cut -d'-' -f1 || true)
fi

INSTALLED_MOODLE_RELEASE=""
if docker ps --format '{{.Names}}' | grep -qx 'moodle-app'; then
    INSTALLED_MOODLE_RELEASE=$(docker exec moodle-app php -r '
        $vf = file_exists("/var/www/html/public/version.php") ? "/var/www/html/public/version.php" : "/var/www/html/version.php";
        $raw = @file_get_contents($vf);
        if ($raw !== false && preg_match("/\\\$release\s*=\s*[\x27\"]([0-9]+\.[0-9]+(?:\.[0-9]+)?)/", $raw, $m)) {
            echo $m[1];
        }
    ' 2>/dev/null || true)
fi

# Resolve target requirements from GitHub metadata
python3 "${SCRIPT_DIR}/scripts/resolve-requirements.py" \
    --target-tag "$TARGET_VERSION" \
    --current-php "$CURRENT_PHP" \
    --current-mariadb-image "$CURRENT_MARIADB_IMAGE" \
    --running-mariadb-version "$RUNNING_MARIADB_VERSION" \
    --installed-moodle-release "$INSTALLED_MOODLE_RELEASE" \
    --output-env "$RESOLVED_ENV"

# shellcheck disable=SC1090
source "$RESOLVED_ENV"

echo "------------------------------------------------------------"
echo "Moodle version      : ${CURRENT_VERSION} -> ${TARGET_VERSION} (matrix ${TARGET_MOODLE_BLOCK})"
echo "Upgrade hop min     : ${TARGET_REQUIRES_MOODLE:-none} (installed: ${INSTALLED_MOODLE_RELEASE:-fresh})"
echo "PHP constraint      : env >= ${TARGET_ENV_MIN_PHP}, composer ${TARGET_COMPOSER_PHP}"
echo "PHP image series    : ${CURRENT_PHP} -> ${RESOLVED_PHP_VERSION}"
echo "MariaDB requirement : >= ${TARGET_MIN_MARIADB} (running: ${RUNNING_MARIADB_VERSION:-not running})"
echo "MariaDB image       : ${CURRENT_MARIADB_IMAGE} -> ${RESOLVED_MARIADB_IMAGE} (pull needed: ${NEED_DB_PULL})"
echo "Web docroot mode    : $([ "$TARGET_HAS_PUBLIC_DIR" = "true" ] && echo "/var/www/html/public + /r.php" || echo "/var/www/html (legacy)")"
echo "Declared extensions : ${TARGET_EXTENSIONS}"
echo "------------------------------------------------------------"

if [ "$CHECK_ONLY" = "true" ]; then
    echo "Check-only mode: no changes made."
    exit 0
fi

# Back up live database before making any container or DB changes
if docker ps --format '{{.Names}}' | grep -qx 'moodle-db' && [ -n "$DB_ROOT_PASS" ]; then
    mkdir -p "$BACKUP_DIR"
    BACKUP_FILE="${BACKUP_DIR}/moodle-${CURRENT_VERSION}-$(date '+%Y%m%d-%H%M%S').sql.gz"
    echo "Backing up MariaDB database '${DB_NAME}' to ${BACKUP_FILE}..."
    docker exec -e DB_ROOT_PASS="$DB_ROOT_PASS" -e DB_NAME="$DB_NAME" moodle-db \
        sh -c 'exec mariadb-dump -uroot -p"$DB_ROOT_PASS" --single-transaction --routines --triggers "$DB_NAME"' \
        | gzip -c > "$BACKUP_FILE"
    chmod 600 "$BACKUP_FILE"
    # Keep newest 5 backups
    ls -1t "${BACKUP_DIR}"/moodle-*.sql.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
fi

# Upgrade MariaDB first if required by the target Moodle release
if [ "$NEED_DB_PULL" = "true" ] || [ "$CURRENT_MARIADB_IMAGE" != "$RESOLVED_MARIADB_IMAGE" ]; then
    echo "Updating MariaDB image (${RESOLVED_MARIADB_IMAGE}) to satisfy >= ${TARGET_MIN_MARIADB}..."
    MARIADB_IMAGE="$RESOLVED_MARIADB_IMAGE" docker compose pull db
    MARIADB_IMAGE="$RESOLVED_MARIADB_IMAGE" docker compose up -d --wait db
    upsert_env_val "MARIADB_IMAGE" "$RESOLVED_MARIADB_IMAGE"
fi

# Pull prebuilt multi-arch GHCR image when available, falling back to local build
IMAGE_READY=false
if [ "$FORCE_BUILD" != "true" ]; then
    echo "Checking prebuilt image ${CURRENT_IMAGE}:${TARGET_VERSION}..."
    if MOODLE_IMAGE="$CURRENT_IMAGE" MOODLE_IMAGE_TAG="$TARGET_VERSION" MOODLE_VERSION="$TARGET_VERSION" docker compose pull moodle; then
        IMAGE_READY=true
    else
        echo "Prebuilt image not yet in registry; falling back to local Docker build..."
    fi
fi

if [ "$IMAGE_READY" != "true" ]; then
    echo "Building ${CURRENT_IMAGE}:${TARGET_VERSION} on php:${RESOLVED_PHP_VERSION}-apache..."
    MOODLE_IMAGE="$CURRENT_IMAGE" \
    MOODLE_IMAGE_TAG="$TARGET_VERSION" \
    MOODLE_VERSION="$TARGET_VERSION" \
    PHP_VERSION="$RESOLVED_PHP_VERSION" \
    docker compose build --pull \
        --build-arg MOODLE_VERSION="$TARGET_VERSION" \
        --build-arg PHP_VERSION="$RESOLVED_PHP_VERSION" \
        moodle
fi

# Commit resolved versions to .env only after image pull/build succeeds
upsert_env_val "MOODLE_IMAGE" "$CURRENT_IMAGE"
upsert_env_val "MOODLE_VERSION" "$TARGET_VERSION"
upsert_env_val "PHP_VERSION" "$RESOLVED_PHP_VERSION"
upsert_env_val "MARIADB_IMAGE" "$RESOLVED_MARIADB_IMAGE"
if [ -n "$CURRENT_IMAGE_TAG" ] && [[ "$CURRENT_IMAGE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    upsert_env_val "MOODLE_IMAGE_TAG" "$TARGET_VERSION"
fi

echo "Deploying ${CURRENT_IMAGE}:${TARGET_VERSION}..."
MOODLE_IMAGE_TAG="$TARGET_VERSION" docker compose up -d

echo "Waiting for Moodle container startup & CLI health checks..."
READY=false
for _ in $(seq 1 30); do
    if docker exec -u www-data moodle-app bash -c 'curl -sS --max-time 2 -o /dev/null http://127.0.0.1/ && php /var/www/html/admin/cli/upgrade.php --is-pending >/dev/null' 2>/dev/null; then
        READY=true
        break
    fi
    sleep 3
done

docker logs --tail 20 moodle-app
if [ "$READY" = "true" ]; then
    docker exec -u www-data moodle-app php /var/www/html/admin/cli/checks.php
    echo "Update complete! Running ${CURRENT_IMAGE}:${TARGET_VERSION} (PHP ${RESOLVED_PHP_VERSION})."
else
    echo "WARNING: moodle-app did not report clean upgrade state within timeout; inspect 'docker logs moodle-app'."
    exit 1
fi
