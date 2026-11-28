# Moodle Docker — Auto-Adapting Upgradable Stack

[![Build & Publish Auto-Updating Moodle Image](https://github.com/nashnoor2/moodle-docker/actions/workflows/moodle-ci-cd.yml/badge.svg)](https://github.com/nashnoor2/moodle-docker/actions/workflows/moodle-ci-cd.yml)

A production-ready, multi-arch (`linux/amd64`, `linux/arm64`) Moodle Docker stack engineered for clean, automated upgrades. Whenever a new Moodle release changes its upstream requirements, both the CI/CD pipeline and local updater read Moodle's own `composer.json` and `environment.xml` metadata and adapt **PHP version**, **PHP extensions**, **PHP INI minimums**, **Apache document root routing**, and **MariaDB** automatically before deploying.

Prebuilt images are published automatically to GitHub Container Registry:
- `ghcr.io/nashnoor2/moodle-docker:latest`
- `ghcr.io/nashnoor2/moodle-docker:v5.3.1` (exact Moodle release tags)
- `ghcr.io/nashnoor2/moodle-docker:5.3` (major.minor tags)

---

## Features

- **Requirement-Adapting Upgrades:** Inspects Moodle's `composer.json` and `environment.xml` (`public/admin/environment.xml` on Moodle 5.1+, `admin/environment.xml` on legacy releases) to resolve PHP version, extensions, `php.ini` minimums, and MariaDB requirements automatically.
- **Registry-First Updates with Local Build Fallback:** `update-moodle.sh` pulls prebuilt multi-arch images from GHCR in seconds and seamlessly falls back to `docker compose build` if a tag is not yet published or `--build` is specified.
- **Immutable Core, Persistent State:** Moodle core files and Composer `vendor/` live inside the container image; only `./db-data`, `./moodledata`, `./config/config.php`, `./plugins`, and `./backups` stay on the host.
- **Automated First Install & CLI DB Upgrades:** First boot runs `admin/cli/install.php` non-interactively; image upgrades trigger `upgrade.php --is-pending` and run CLI upgrades with maintenance mode guards (disabling maintenance mode automatically if an upgrade fails).
- **Pre-Upgrade Database Backups:** `update-moodle.sh` saves a compressed `mariadb-dump` snapshot (`chmod 600`) to `./backups/` before touching containers or MariaDB, retaining the newest 5 snapshots.
- **Moodle 5.1+ Router & Legacy Support:** Apache serves `/var/www/html/public` with `FallbackResource /r.php` (handling routed `.php` paths safely) and automatically adapts to `/var/www/html` for pre-5.1 releases.
- **Dedicated Cron Container:** Separate `moodle-cron` service runs `admin/cli/cron.php` continuously on the same image.

---

## Quick Start

```bash
git clone https://github.com/nashnoor2/moodle-docker.git
cd moodle-docker

cp .env.example .env
# Edit .env: set MOODLE_WWWROOT, MOODLE_ADMIN_PASS, MOODLE_DB_PASS, and MOODLE_DB_ROOT_PASS
chmod 600 .env

docker compose up -d
```

On first boot, `moodle-app` waits for `moodle-db` healthcheck, runs Moodle CLI installation, injects reverse-proxy/router flags if enabled, persists `config/config.php`, and starts Apache on `http://localhost:8088` (or your configured `MOODLE_PORT` / `MOODLE_WWWROOT`).

> **Note:** On a brand-new installation, allow ~30–60 seconds for database schema initialization before Moodle finishes starting.

---

## Updating Moodle (`update-moodle.sh`)

Run from the repository directory:

```bash
./update-moodle.sh --check          # Dry-run: preview latest release & resolved PHP/DB/extension plan
./update-moodle.sh                  # Auto-fetch latest stable release, pull/build, backup DB & upgrade
./update-moodle.sh v5.3.2           # Adapt requirements and upgrade to a specific Moodle tag
./update-moodle.sh --build          # Force a local Docker build instead of pulling from GHCR
./update-moodle.sh --if-available   # No-op unless a newer release tag or GHCR image digest exists
```

### What Happens During an Update
1. Acquires a repo-local `.update.lock` directory lock.
2. Fetches `composer.json` and `environment.xml` for the target tag via [`scripts/resolve-requirements.py`](scripts/resolve-requirements.py):
   - Validates intermediate upgrade hops (`requires="..."` in `environment.xml`).
   - Picks a compatible `PHP_VERSION` tag from Docker Hub if the current PHP series no longer satisfies Moodle's constraints.
   - Checks the live `moodle-db` version against `<VENDOR name="mariadb">`.
3. Saves a compressed backup under `./backups/moodle-<version>-<timestamp>.sql.gz`.
4. Pulls and recreates `moodle-db` (`MARIADB_AUTO_UPGRADE=1`) first if a newer MariaDB release is required.
5. Pulls `ghcr.io/nashnoor2/moodle-docker:<tag>` (or builds locally via `Dockerfile` + [`scripts/apply-moodle-reqs.php`](scripts/apply-moodle-reqs.php) + `mlocati/php-extension-installer`).
6. Updates `.env` **only after** the image pull/build succeeds.
7. Recreates containers, verifies `upgrade.php --is-pending` and Apache readiness, and runs `admin/cli/checks.php`.

### Optional Scheduled Updates via Cron

```bash
crontab -e
# Check weekly on Sunday at 03:00 AM and upgrade only when a new release or GHCR digest is published:
0 3 * * 0 /path/to/moodle-docker/update-moodle.sh --if-available >> /path/to/moodle-docker/backups/auto-update.log 2>&1
```

---

## CI/CD Pipeline

[`.github/workflows/moodle-ci-cd.yml`](.github/workflows/moodle-ci-cd.yml) keeps the published GHCR images updated automatically:

- **Schedule:** Checks `moodle/moodle` tags every 6 hours (`cron: '17 */6 * * *'`), plus runs on pushes to `main` (code/config changes) and manual `workflow_dispatch`.
- **Stage 1 (`check`):** Resolves the latest stable `vX.Y.Z` Moodle tag and its PHP/MariaDB/extension requirements, skipping builds cleanly if GHCR already holds the current tag.
- **Stage 2 (`smoke-test`):** Builds `linux/amd64`, boots an ephemeral `mariadb:lts` + Moodle stack, runs `php -v`, `apache2ctl -t`, initial CLI install, `cron.php --keep-alive=0`, `admin/cli/checks.php`, and verifies HTTP `200` on `/login/index.php`.
- **Stage 3 (`publish`):** Builds and pushes `linux/amd64,linux/arm64` tags (`:<tag>`, `:<major.minor>`, `:latest`) to `ghcr.io/nashnoor2/moodle-docker`, syncs repository defaults (`[skip ci]`) if Moodle or PHP bumped, and creates/updates the GitHub Release.

---

## Environment Variables

Configure these in `.env` (copied from [`.env.example`](.env.example)):

| Variable | Default | Description |
| --- | --- | --- |
| `MOODLE_IMAGE` | `ghcr.io/nashnoor2/moodle-docker` | Container image repository for `moodle` and `moodle-cron` |
| `MOODLE_VERSION` | `v5.3.1` | Target Moodle GitHub release tag |
| `PHP_VERSION` | `8.4` | Base `php:<version>-apache` tag (managed by `update-moodle.sh`) |
| `MARIADB_IMAGE` | `mariadb:lts` | MariaDB Docker image tag (auto-upgraded if Moodle raises DB minimum) |
| `TZ` | `Asia/Kuala_Lumpur` | Container timezone |
| `MOODLE_PORT` | `8088` | Host port mapped to container port `80` |
| `MOODLE_WWWROOT` | `http://localhost:8088` | Public base URL of your Moodle site |
| `MOODLE_LANG` | `en` | Initial site language |
| `MOODLE_FULLNAME` | `My Moodle Site` | Full site name (used on initial install) |
| `MOODLE_SHORTNAME` | `Moodle` | Short site name (used on initial install) |
| `MOODLE_REVERSE_PROXY` | `false` | Set `true` behind a reverse proxy (e.g., Nginx, Traefik, Cloudflare Tunnel) |
| `MOODLE_SSL_PROXY` | `false` | Set `true` when TLS terminates at the reverse proxy (`https://` `MOODLE_WWWROOT`) |
| `MOODLE_ADMIN_USER` | `admin` | Initial admin username (used on first install only) |
| `MOODLE_ADMIN_PASS` | *(required on first install)* | Initial admin password (`docker-entrypoint.sh` refuses blank password on install) |
| `MOODLE_ADMIN_EMAIL` | `admin@example.com` | Initial admin email |
| `MOODLE_DB_NAME` | `moodle` | MariaDB database name |
| `MOODLE_DB_USER` | `moodle` | MariaDB application user |
| `MOODLE_DB_PASS` | *(required)* | MariaDB application password (enforced in `compose.yaml`) |
| `MOODLE_DB_ROOT_PASS` | *(required)* | MariaDB root password (enforced in `compose.yaml`, used by backups) |

---

## Repository & Runtime Layout

```text
.
├── .github/workflows/moodle-ci-cd.yml   # Automated check, smoke-test & multi-arch GHCR publish
├── conf/
│   ├── moodle-apache.conf               # Apache VirtualHost (/public + FallbackResource /r.php)
│   └── moodle-php.ini                   # Baseline PHP & OPcache tuning (80-moodle.ini)
├── plugins/
│   └── README.txt                       # Drop-in custom plugin overlay directory (gitignored)
├── scripts/
│   ├── apply-moodle-reqs.php            # Build-time extension, INI & docroot adapter
│   └── resolve-requirements.py          # Host/CI preflight resolver for PHP, DB & upgrade hops
├── .env.example                         # Environment template
├── .gitignore                           # Excludes .env, db-data, moodledata, config, backups, keys
├── compose.yaml                         # db (MariaDB), moodle, and moodle-cron services
├── docker-entrypoint.sh                 # DB wait, plugin sync, CLI install/upgrade & cron worker
├── Dockerfile                           # Multi-arch image builder
└── update-moodle.sh                     # Safe updater with backup & GHCR pull/build fallback

# Created at runtime (gitignored):
├── backups/                             # Compressed mariadb-dump backups (.sql.gz, keeps 5)
├── config/config.php                    # Persisted Moodle config.php
├── db-data/                             # Persistent MariaDB data directory
└── moodledata/                          # Persistent Moodle data directory
```

---

## Custom Plugins & Reverse Proxy

- **Custom Plugins:** Place non-core plugins under `./plugins/` matching Moodle's layout relative to `/var/www/html` (for example, `plugins/public/mod/custommod/...`). [`docker-entrypoint.sh`](docker-entrypoint.sh) copies them into the container on every start before running `upgrade.php --is-pending`. Do not rely on web-UI plugin uploads for persistence, as container recreations replace `/var/www/html`.
- **Behind HTTPS Reverse Proxy:** Set `MOODLE_WWWROOT=https://lms.example.com`, `MOODLE_REVERSE_PROXY=true`, and `MOODLE_SSL_PROXY=true` in `.env` (and update `$CFG->wwwroot`, `$CFG->reverseproxy = true;`, `$CFG->sslproxy = true;` in `./config/config.php` if already installed), then run `docker compose up -d`.

## Backup & Restore

Backups are generated automatically during updates in `./backups/`, or you can trigger one manually:

```bash
# Restore a compressed backup (with moodle-app and moodle-cron stopped):
docker compose stop moodle moodle-cron
gunzip -c backups/moodle-v5.3.1-YYYYMMDD-HHMMSS.sql.gz | \
  docker compose exec -T db sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" "$MARIADB_DATABASE"'
docker compose start moodle moodle-cron
```

## Security Notes

- Never commit `.env`, `config/config.php`, `backups/`, or `*.sql.gz` files (`.gitignore` excludes all of them).
- Keep `.env` permissions restricted (`chmod 600 .env`) and change `MOODLE_ADMIN_PASS` after first login if temporary credentials were used.
- For diagnostic commands without waiting on database initialization:
  ```bash
  docker run --rm ghcr.io/nashnoor2/moodle-docker:latest php -v
  ```
