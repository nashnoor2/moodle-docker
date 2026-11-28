#!/bin/bash
set -euo pipefail

CONFIG_PERSIST="/var/www/config/config.php"
CONFIG_LIVE="/var/www/html/config.php"
MOODLE_DIR="/var/www/html"
DATAROOT="/var/www/moodledata"
PLUGINS_DIR="/opt/custom-plugins"

log() {
    echo "[moodle-entrypoint $(date '+%Y-%m-%d %H:%M:%S')] $*"
}

wait_for_db() {
    local host="${MOODLE_DB_HOST:-db}"
    local port="${MOODLE_DB_PORT:-3306}"

    log "Waiting for MariaDB at ${host}:${port}..."
    for _ in $(seq 1 60); do
        if php -r '
            mysqli_report(MYSQLI_REPORT_OFF);
            $c = @new mysqli(
                getenv("MOODLE_DB_HOST") ?: "db",
                getenv("MOODLE_DB_USER") ?: "moodle",
                getenv("MOODLE_DB_PASS") ?: "",
                getenv("MOODLE_DB_NAME") ?: "moodle",
                (int)(getenv("MOODLE_DB_PORT") ?: 3306)
            );
            exit($c && !$c->connect_errno ? 0 : 1);
        '; then
            log "Database connection established."
            return 0
        fi
        sleep 2
    done
    log "ERROR: Timed out waiting for MariaDB."
    exit 1
}

sync_custom_plugins() {
    if [ -d "${PLUGINS_DIR}" ] && [ -n "$(find "${PLUGINS_DIR}" -mindepth 1 -maxdepth 1 ! -name 'README*' ! -name '.*' -print -quit)" ]; then
        log "Syncing custom plugins from ${PLUGINS_DIR}..."
        cp -a "${PLUGINS_DIR}/." "${MOODLE_DIR}/"
        chown -R www-data:www-data "${MOODLE_DIR}"
    fi
}

inject_proxy_and_router_flags() {
    local target="$1"
    if [ -f "${MOODLE_DIR}/public/r.php" ] && ! grep -q "routerconfigured" "${target}"; then
        sed -i "/require_once.*lib\/setup\.php/i \$CFG->routerconfigured = true;" "${target}"
    fi
    if [ "${MOODLE_REVERSE_PROXY:-false}" = "true" ] && ! grep -q "reverseproxy" "${target}"; then
        sed -i "/require_once.*lib\/setup\.php/i \$CFG->reverseproxy = true;" "${target}"
    fi
    if [ "${MOODLE_SSL_PROXY:-false}" = "true" ] && ! grep -q "sslproxy" "${target}"; then
        sed -i "/require_once.*lib\/setup\.php/i \$CFG->sslproxy = true;" "${target}"
    fi
}

# Allow one-off diagnostic/CLI invocations (`docker run <image> php -v`, `apache2ctl -t`, etc.) without waiting for MariaDB
if [ "${MOODLE_CRON_MODE:-false}" != "true" ] && [ "${1:-}" != "apache2-foreground" ] && [ "${1:-}" != "apache2" ]; then
    exec "$@"
fi

mkdir -p "${DATAROOT}" /var/www/config
chown -R www-data:www-data "${DATAROOT}" /var/www/config

sync_custom_plugins

# Dedicated cron worker mode
if [ "${MOODLE_CRON_MODE:-false}" = "true" ]; then
    log "Starting in Moodle Cron worker mode..."
    while [ ! -f "${CONFIG_PERSIST}" ]; do
        log "Waiting for initial config.php at ${CONFIG_PERSIST}..."
        sleep 5
    done
    cp -f "${CONFIG_PERSIST}" "${CONFIG_LIVE}"
    chown www-data:www-data "${CONFIG_LIVE}"
    wait_for_db
    while true; do
        su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/cron.php" || true
        sleep "${MOODLE_CRON_INTERVAL:-60}"
    done
fi

wait_for_db

if [ ! -f "${CONFIG_PERSIST}" ]; then
    if [ -z "${MOODLE_ADMIN_PASS:-}" ]; then
        log "ERROR: MOODLE_ADMIN_PASS must be set in .env for initial Moodle installation."
        exit 1
    fi
    log "No persistent config.php found. Running initial Moodle installation (${MOODLE_VERSION:-unknown})..."
    rm -f "${CONFIG_LIVE}"

    su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/install.php \
        --non-interactive \
        --agree-license \
        --lang='${MOODLE_LANG:-en}' \
        --wwwroot='${MOODLE_WWWROOT:-http://localhost:8088}' \
        --dataroot='${DATAROOT}' \
        --dbtype='mariadb' \
        --dbhost='${MOODLE_DB_HOST:-db}' \
        --dbport='${MOODLE_DB_PORT:-3306}' \
        --dbname='${MOODLE_DB_NAME:-moodle}' \
        --dbuser='${MOODLE_DB_USER:-moodle}' \
        --dbpass='${MOODLE_DB_PASS}' \
        --fullname='${MOODLE_FULLNAME:-My Moodle Site}' \
        --shortname='${MOODLE_SHORTNAME:-Moodle}' \
        --adminuser='${MOODLE_ADMIN_USER:-admin}' \
        --adminpass='${MOODLE_ADMIN_PASS}' \
        --adminemail='${MOODLE_ADMIN_EMAIL:-admin@example.com}'"

    inject_proxy_and_router_flags "${CONFIG_LIVE}"
    cp -f "${CONFIG_LIVE}" "${CONFIG_PERSIST}"
    chown www-data:www-data "${CONFIG_LIVE}" "${CONFIG_PERSIST}"
    chmod 640 "${CONFIG_LIVE}" "${CONFIG_PERSIST}"
    log "Initial Moodle installation complete and config.php persisted."
else
    log "Restoring persistent config.php into ${CONFIG_LIVE}..."
    cp -f "${CONFIG_PERSIST}" "${CONFIG_LIVE}"
    inject_proxy_and_router_flags "${CONFIG_LIVE}"
    chown www-data:www-data "${CONFIG_LIVE}"
    chmod 640 "${CONFIG_LIVE}"

    # Check if newly built image version requires a Moodle DB upgrade
    set +e
    su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/upgrade.php --is-pending"
    PENDING_RC=$?
    set -e

    if [ "${PENDING_RC}" -eq 2 ]; then
        log "Newer Moodle image detected (${MOODLE_VERSION:-unknown})! Running automatic CLI upgrade..."
        su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/maintenance.php --enable" || true
        if ! su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/upgrade.php --non-interactive --allow-unstable"; then
            log "ERROR: Moodle CLI upgrade failed! Disabling maintenance mode before aborting."
            su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/maintenance.php --disable" || true
            exit 1
        fi
        su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/purge_caches.php" || true
        su -s /bin/bash www-data -c "php ${MOODLE_DIR}/admin/cli/maintenance.php --disable" || true
        log "Moodle CLI upgrade finished successfully!"
    elif [ "${PENDING_RC}" -eq 0 ]; then
        log "Moodle database matches image code version (${MOODLE_VERSION:-unknown}); no upgrade needed."
    else
        log "WARNING: upgrade.php --is-pending returned exit code ${PENDING_RC}."
    fi
fi

exec "$@"
