#!/usr/bin/env bash
# Make the SQLite database and media tree writable by Gunicorn (www-data).
# Safe to re-run. Installed as /usr/local/sbin/<service>-fix-perms.
#
# Usage:
#   fix-permissions.sh APP_DIR [DEPLOY_USER] [MEDIA_DIR]

set -euo pipefail

APP_DIR="${1:-${APP_DIR:-}}"
DEPLOY_USER="${2:-${DEPLOY_USER:-ubuntu}}"
MEDIA_DIR="${3:-${MEDIA_ROOT:-${APP_DIR}/media}}"

if [[ -z "${APP_DIR}" ]]; then
    echo "Usage: fix-permissions.sh APP_DIR [DEPLOY_USER] [MEDIA_DIR]" >&2
    exit 1
fi

# www-data must be able to walk from / to APP_DIR. Home directories are
# often 750, which makes systemd fail with status=200/CHDIR.
path="$(cd "${APP_DIR}" && pwd)"
while [[ "${path}" != "/" ]]; do
    chmod o+x "${path}"
    path="$(dirname "${path}")"
done

mkdir -p "${MEDIA_DIR}"

chown "${DEPLOY_USER}:www-data" "${APP_DIR}"
chmod 775 "${APP_DIR}"

chown -R "${DEPLOY_USER}:www-data" "${MEDIA_DIR}"
find "${MEDIA_DIR}" -type d -exec chmod 2775 {} \;
find "${MEDIA_DIR}" -type f -exec chmod 664 {} \;

if [[ -f "${APP_DIR}/db.sqlite3" ]]; then
    chown "${DEPLOY_USER}:www-data" "${APP_DIR}/db.sqlite3"
    chmod 664 "${APP_DIR}/db.sqlite3"
fi

shopt -s nullglob
for journal in "${APP_DIR}"/db.sqlite3-*; do
    chown "${DEPLOY_USER}:www-data" "${journal}"
    chmod 664 "${journal}"
done
