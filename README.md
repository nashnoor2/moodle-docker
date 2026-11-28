# Upgradable, Requirement-Adapting Moodle Docker Stack (`v5.3.1+`)

A production-ready, Softaculous-style Moodle Docker stack where updates inspect Moodle's own `composer.json` and `environment.xml` metadata and automatically adapt **PHP version**, **PHP extensions**, **PHP INI minimums**, **Apache docroot routing**, and **MariaDB** before deploying.

## Architecture

- **Host Preflight (`scripts/resolve-requirements.py` + `update-moodle.sh`):**
  - Queries GitHub for the target tag's `composer.json` and `environment.xml`.
  - Validates any intermediate Moodle upgrade hop (`requires="..."`).
  - Resolves a compatible `PHP_VERSION` Docker tag (`php:X.Y-apache`) and checks `moodle-db` against Moodle's minimum MariaDB version.
  - Takes a compressed `mariadb-dump` backup into `./backups/` (retaining the latest 5) before any change.
  - Updates `moodle-db` (with `MARIADB_AUTO_UPGRADE=1`) if a newer MariaDB release is required.
  - Only commits new `MOODLE_VERSION` / `PHP_VERSION` / `MARIADB_IMAGE` values to `.env` **after** `docker compose build` succeeds.
- **Image Build (`Dockerfile` + `scripts/apply-moodle-reqs.php`):**
  - Downloads and extracts `MOODLE_VERSION`.
  - Reads `composer.json` and `environment.xml` inside the build, detects missing required/recommended PHP extensions, and installs them dynamically via `mlocati/php-extension-installer`.
  - Enforces any higher `PHP_SETTINGS` minimums into `/usr/local/etc/php/conf.d/90-moodle-requirements.ini` without lowering stricter values in `conf/moodle-php.ini`.
  - Automatically switches Apache between Moodle 5.1+ (`/var/www/html/public` + `FallbackResource /r.php`) and legacy root docroots.
  - Installs Composer production vendor packages (`--no-dev --optimize-autoloader`).
- **Persistent Data Outside Core:**
  - `./db-data` → MariaDB database
  - `./moodledata` → Uploads, caches, and site files
  - `./config/config.php` → Persistent `config.php` copied into the container at boot
  - `./plugins` → Optional custom plugins synced over Moodle core at boot

## CI/CD & Published Images

GitHub Actions ([`.github/workflows/moodle-ci-cd.yml`](.github/workflows/moodle-ci-cd.yml)) automatically checks upstream Moodle tags every 6 hours (and on pushes to `main`):
1. Resolves the target release's PHP version, MariaDB requirement, and PHP extensions via `scripts/resolve-requirements.py`.
2. Builds and runs an end-to-end smoke test (`php`, `apache2ctl -t`, MariaDB boot, and `admin/cli/checks.php`).
3. Publishes multi-arch images (`linux/amd64`, `linux/arm64`) to **GitHub Container Registry**:
   - `ghcr.io/nashnoor2/moodle-docker:v5.3.1` (exact Moodle tag)
   - `ghcr.io/nashnoor2/moodle-docker:5.3` (major.minor)
   - `ghcr.io/nashnoor2/moodle-docker:latest`
4. Updates repository version defaults (`[skip ci]`) and publishes a GitHub Release when a new Moodle version drops.

## Usage

```bash
./update-moodle.sh --check          # Preview latest release & resolved PHP/DB/extension requirements
./update-moodle.sh                  # Pull prebuilt GHCR image (or build locally), backup DB & upgrade
./update-moodle.sh v5.3.2           # Adapt & upgrade to a specific Moodle tag
./update-moodle.sh --build          # Force local Docker build instead of pulling GHCR
./update-moodle.sh --if-available   # Safe for cron: only updates when a new release or digest exists
```

## Quick Start

```bash
cp .env.example .env
# Edit .env and set strong passwords for MOODLE_ADMIN_PASS, MOODLE_DB_PASS, and MOODLE_DB_ROOT_PASS
chmod 600 .env
docker compose up -d
```

### Optional Automatic Updates via Cron

```bash
crontab -e
# Check weekly on Sunday at 03:00 AM and upgrade only if a new stable release is published:
0 3 * * 0 /path/to/moodle-docker/update-moodle.sh --if-available >> /path/to/moodle-docker/backups/auto-update.log 2>&1
```
