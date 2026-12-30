#!/usr/bin/env bash
# Sync a Django checkout onto this host, install deps, migrate, and restart.
# GitHub Actions calls the installed wrapper after actions/checkout.
#
# Usage:
#   app-deploy.sh --config /etc/django-deploy/SERVICE.conf [SOURCE_CHECKOUT]

set -euo pipefail

CONFIG=""
SOURCE_CHECKOUT=""

usage() {
    cat <<'EOF'
Usage: app-deploy.sh --config PATH [SOURCE_CHECKOUT]

  --config PATH        Deploy config written by deploy.sh
  SOURCE_CHECKOUT      Repo checkout to sync from (default: SOURCE_REPO in the config)
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)
            CONFIG="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            SOURCE_CHECKOUT="$1"
            shift
            ;;
    esac
done

if [[ -z "${CONFIG}" ]]; then
    echo "Error: --config is required." >&2
    usage >&2
    exit 1
fi

if [[ ! -f "${CONFIG}" ]]; then
    echo "Error: config not found: ${CONFIG}" >&2
    exit 1
fi

# Config is written by deploy.sh and contains no secrets.
# shellcheck disable=SC1090
source "${CONFIG}"

: "${DEPLOY_USER:?}"
: "${SOURCE_REPO:?}"
: "${APP_DIR:?}"
: "${ENV_FILE:?}"
: "${SERVICE_NAME:?}"
: "${PYTHON_BIN:?}"
APP_SUBDIR="${APP_SUBDIR:-}"
PERMS_HELPER="${PERMS_HELPER:-/usr/local/sbin/${SERVICE_NAME}-fix-perms}"

if [[ -z "${SOURCE_CHECKOUT}" ]]; then
    SOURCE_CHECKOUT="${SOURCE_REPO}"
fi

if [[ -n "${APP_SUBDIR}" ]]; then
    SOURCE_APP="${SOURCE_CHECKOUT}/${APP_SUBDIR}"
else
    SOURCE_APP="${SOURCE_CHECKOUT}"
fi

if [[ ! -f "${SOURCE_APP}/manage.py" ]]; then
    echo "Error: ${SOURCE_APP}/manage.py not found." >&2
    exit 1
fi

REQUIREMENTS=""
if [[ -f "${SOURCE_APP}/requirements.txt" ]]; then
    REQUIREMENTS="${APP_DIR}/requirements.txt"
elif [[ -f "${SOURCE_CHECKOUT}/requirements.txt" ]]; then
    REQUIREMENTS="${SOURCE_CHECKOUT}/requirements.txt"
fi

echo "==> Syncing ${SOURCE_APP} -> ${APP_DIR}"
mkdir -p "${APP_DIR}"
rsync -az --delete \
    --exclude '.git' \
    --exclude '.venv' \
    --exclude 'venv' \
    --exclude 'db.sqlite3' \
    --exclude '*.sqlite3' \
    --exclude '.env' \
    --exclude 'media' \
    --exclude 'staticfiles' \
    --exclude '__pycache__' \
    --exclude '*.pyc' \
    "${SOURCE_APP}/" "${APP_DIR}/"

if [[ -n "${SOURCE_CHECKOUT}" && -f "${SOURCE_CHECKOUT}/requirements.txt" && ! -f "${APP_DIR}/requirements.txt" ]]; then
    cp "${SOURCE_CHECKOUT}/requirements.txt" "${APP_DIR}/requirements.txt"
    REQUIREMENTS="${APP_DIR}/requirements.txt"
fi

echo "==> Installing Python dependencies"
cd "${APP_DIR}"
"${PYTHON_BIN}" -m venv .venv
.venv/bin/pip install --upgrade pip
if [[ -n "${REQUIREMENTS}" && -f "${REQUIREMENTS}" ]]; then
    .venv/bin/pip install -r "${REQUIREMENTS}"
elif [[ -f "${APP_DIR}/requirements.txt" ]]; then
    .venv/bin/pip install -r "${APP_DIR}/requirements.txt"
else
    echo "Error: requirements.txt not found." >&2
    exit 1
fi
if ! .venv/bin/python -c 'import gunicorn' >/dev/null 2>&1; then
    echo "    gunicorn missing from requirements; installing it"
    .venv/bin/pip install gunicorn
fi

if [[ -f "${ENV_FILE}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
fi

echo "==> Migrating and collecting static files"
.venv/bin/python manage.py migrate --noinput
if [[ -n "$(find "${APP_DIR}" -path '*/locale/*/LC_MESSAGES' -not -path '*/.venv/*' -print -quit)" ]]; then
    if command -v msgfmt >/dev/null 2>&1; then
        .venv/bin/python manage.py compilemessages || true
    fi
fi
.venv/bin/python manage.py collectstatic --noinput

echo "==> Fixing permissions and restarting ${SERVICE_NAME}"
if [[ -x "${PERMS_HELPER}" ]]; then
    sudo "${PERMS_HELPER}"
else
    echo "Warning: ${PERMS_HELPER} is missing; run deploy.sh to reinstall it." >&2
fi

if [[ -d "${APP_DIR}/.venv/bin" ]]; then
    sudo chmod -R 755 "${APP_DIR}/.venv/bin"
fi
if [[ -d "${APP_DIR}/.venv/lib" ]]; then
    sudo chmod -R g+rX "${APP_DIR}/.venv/lib"
fi

sudo systemctl restart "${SERVICE_NAME}"
sleep 1
if ! sudo systemctl is-active --quiet "${SERVICE_NAME}"; then
    echo "Error: ${SERVICE_NAME} failed to start. Run: sudo journalctl -u ${SERVICE_NAME} -n 30" >&2
    exit 1
fi

echo "Deploy complete."
