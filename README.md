# Moodle Docker — Auto-Adapting Upgradable Stack

[![Build & Publish Auto-Updating Moodle Image](https://github.com/nashnoor2/moodle-docker/actions/workflows/moodle-ci-cd.yml/badge.svg)](https://github.com/nashnoor2/moodle-docker/actions/workflows/moodle-ci-cd.yml)

A multi-arch (`linux/amd64`, `linux/arm64`) Moodle Docker stack built and published automatically to **GitHub Container Registry (GHCR)** whenever Moodle releases an update. Both the CI/CD pipeline and fallback builder inspect Moodle's own `composer.json` and `environment.xml` so PHP version, PHP extensions, PHP INI minimums, and Apache document-root routing update automatically inside each published image.

Prebuilt images on GHCR:
- `ghcr.io/nashnoor2/moodle-docker:latest` — latest stable Moodle release
- `ghcr.io/nashnoor2/moodle-docker:5.3` — latest release within the `5.3.x` series
- `ghcr.io/nashnoor2/moodle-docker:v5.3.1` — pinned release tag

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

On first boot, `moodle-app` waits for `moodle-db` healthcheck, runs Moodle CLI installation, persists `config/config.php`, and serves Apache on `http://localhost:8088` (or your configured `MOODLE_PORT` / `MOODLE_WWWROOT`).

---

## Updating from GHCR (Recommended)

In normal day-to-day operation, you do **not** need to build anything or run `update-moodle.sh`. GitHub Actions builds and tests every new Moodle release automatically and publishes updated images to `ghcr.io/nashnoor2/moodle-docker`.

### 1. Choose Which Tag to Track in `.env`

| `MOODLE_IMAGE_TAG` | Update Behavior | Best For |
| --- | --- | --- |
| `latest` *(default)* | Always tracks the newest stable Moodle release + PHP/security rebuilds | Hands-off tracking across all Moodle releases |
| `5.3` | Tracks patch/security updates within Moodle `5.3.x` only | Production stability (avoids unexpected major jumps) |
| `v5.3.1` | Pinned to an exact version until you change `.env` | Strict change control |

### 2. Pull & Recreate Containers

When `MOODLE_IMAGE_TAG` is `latest` or `5.3` (or after bumping a pinned `vX.Y.Z` tag in `.env`), update with standard Docker Compose:

```bash
docker compose pull
docker compose up -d
```

What happens automatically when `moodle-app` starts with the newer GHCR image:
1. [`docker-entrypoint.sh`](docker-entrypoint.sh) restores your persistent `./config/config.php` and syncs `./plugins`.
2. It runs `admin/cli/upgrade.php --is-pending`. If the new image has a newer Moodle schema/code version, it enables maintenance mode, runs `upgrade.php --non-interactive --allow-unstable`, purges caches, and disables maintenance mode cleanly.
3. If an upgrade ever fails, maintenance mode is automatically disabled before aborting so rolling back the tag does not leave the site locked out.
4. MariaDB runs with `MARIADB_AUTO_UPGRADE=1` in [`compose.yaml`](compose.yaml), so pulling `mariadb:lts` upgrades DB system tables cleanly as well.

> **Tip (Back up before major upgrades):** Before upgrading across major releases (e.g. `5.3` → `5.4`), export a quick SQL snapshot:
> ```bash
> mkdir -p backups
> docker compose exec -T db sh -c 'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction --routines --triggers "$MARIADB_DATABASE"' | gzip -c > "backups/moodle-$(date +%Y%m%d-%H%M%S).sql.gz"
> ```

### 3. Optional Hands-Free GHCR Auto-Updates

Because updates only require pulling from GHCR and restarting containers, any standard Docker auto-updater works out of the box:

- **Host cron (`docker compose pull`):**
  ```bash
  crontab -e
  # Pull updated GHCR/MariaDB images weekly and recreate only if digests changed:
  0 3 * * 0 cd /path/to/moodle-docker && docker compose pull -q && docker compose up -d
  ```
- **Watchtower / Dockge / Portainer:** Point Watchtower at `moodle-app` and `moodle-cron` (or click **Update** in Dockge/Portainer); the container entrypoint handles the Moodle CLI DB upgrade automatically on boot.

---

## Fallback: Using `update-moodle.sh`

Keep [`update-moodle.sh`](update-moodle.sh) as a **fallback only** for cases where standard `docker compose pull` is not enough:
- You want an immediate upgrade to a brand-new Moodle tag before CI/CD finishes publishing it to GHCR.
- You customized `Dockerfile`, `conf/moodle-php.ini`, or `conf/moodle-apache.conf` and need a local rebuild (`--build`).
- You want automated preflight verification (`requires="..."` upgrade-hop validation in `environment.xml`), automated pre-upgrade `.sql.gz` backups in `./backups/`, and automated `moodle-db` version checking before pulling/building.

```bash
./update-moodle.sh --check          # Dry-run: inspect target Moodle requirements vs current stack
./update-moodle.sh                  # Backup DB, check requirements, pull GHCR (or build locally) & upgrade
./update-moodle.sh v5.3.2           # Target a specific tag (pulls GHCR first, falls back to local build)
./update-moodle.sh --build          # Force a local Docker build on this host
```

---

## Automated CI/CD Pipeline

[`.github/workflows/moodle-ci-cd.yml`](.github/workflows/moodle-ci-cd.yml) keeps GHCR images updated automatically:

- **Schedule:** Checks upstream `moodle/moodle` tags every 6 hours (`cron: '17 */6 * * *'`), plus runs on pushes to `main` (code/config changes) and manual `workflow_dispatch`.
- **Stage 1 (`check`):** Resolves the latest stable `vX.Y.Z` Moodle tag and its PHP/MariaDB/extension requirements via [`scripts/resolve-requirements.py`](scripts/resolve-requirements.py); skips builds if GHCR already holds the current image.
- **Stage 2 (`smoke-test`):** Builds `linux/amd64`, boots an ephemeral `mariadb:lts` + Moodle stack, verifies `php -v`, `apache2ctl -t`, initial CLI install, `cron.php --keep-alive=0`, `admin/cli/checks.php`, and HTTP `200` on `/login/index.php`.
- **Stage 3 (`publish`):** Builds and pushes `linux/amd64,linux/arm64` tags (`:<tag>`, `:<major.minor>`, `:latest`) to `ghcr.io/nashnoor2/moodle-docker`, syncs repository defaults (`[skip ci]`) if Moodle or PHP bumped, and creates/updates the GitHub Release.

---

## Environment Variables

Configure these in `.env` (copied from [`.env.example`](.env.example)):

| Variable | Default | Description |
| --- | --- | --- |
| `MOODLE_IMAGE` | `ghcr.io/nashnoor2/moodle-docker` | Container image repository for `moodle` and `moodle-cron` |
| `MOODLE_IMAGE_TAG` | `latest` *(falls back to `MOODLE_VERSION`)* | GHCR tag to pull (`latest`, `5.3`, or pinned `v5.3.1`) |
| `MARIADB_IMAGE` | `mariadb:lts` | MariaDB Docker image tag (`MARIADB_AUTO_UPGRADE=1` enabled) |
| `PHP_VERSION` | `8.4` | Base `php:<version>-apache` tag (used only for local fallback builds) |
| `MOODLE_VERSION` | `v5.3.1` | Moodle Git tag (used only for local fallback builds or when `MOODLE_IMAGE_TAG` is unset) |
| `TZ` | `Asia/Kuala_Lumpur` | Container timezone |
| `MOODLE_PORT` | `8088` | Host port mapped to container port `80` |
| `MOODLE_WWWROOT` | `http://localhost:8088` | Public base URL of your Moodle site |
| `MOODLE_LANG` | `en` | Initial site language |
| `MOODLE_FULLNAME` | `My Moodle Site` | Full site name (used on initial install) |
| `MOODLE_SHORTNAME` | `Moodle` | Short site name (used on initial install) |
| `MOODLE_REVERSE_PROXY` | `false` | Set `true` behind a reverse proxy (Nginx, Traefik, Cloudflare Tunnel) |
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
└── update-moodle.sh                     # Fallback updater (local builds, hop check & DB backup)

# Created at runtime (gitignored):
├── backups/                             # Compressed mariadb-dump backups (.sql.gz, keeps 5)
├── config/config.php                    # Persisted Moodle config.php
├── db-data/                             # Persistent MariaDB data directory
└── moodledata/                          # Persistent Moodle data directory
```

---

## Custom Plugins, Reverse Proxy & Restore

- **Custom Plugins:** Place non-core plugins under `./plugins/` matching Moodle's layout relative to `/var/www/html` (for example, `plugins/public/mod/custommod/...`). [`docker-entrypoint.sh`](docker-entrypoint.sh) copies them into the container on every start before running `upgrade.php --is-pending`. Do not rely on web-UI plugin uploads for persistence, as container pulls/recreations replace `/var/www/html`.
- **Behind HTTPS Reverse Proxy:** Set `MOODLE_WWWROOT=https://lms.example.com`, `MOODLE_REVERSE_PROXY=true`, and `MOODLE_SSL_PROXY=true` in `.env` (and update `$CFG->wwwroot`, `$CFG->reverseproxy = true;`, `$CFG->sslproxy = true;` in `./config/config.php` if already installed), then run `docker compose up -d`.
- **Database Restore:**
  ```bash
  docker compose stop moodle moodle-cron
  gunzip -c backups/moodle-YYYYMMDD-HHMMSS.sql.gz | \
    docker compose exec -T db sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" "$MARIADB_DATABASE"'
  docker compose start moodle moodle-cron
  ```
- **Diagnostic CLI (`php -v`, `apache2ctl -t`) without waiting on DB:**
  ```bash
  docker run --rm ghcr.io/nashnoor2/moodle-docker:latest php -v
  ```
