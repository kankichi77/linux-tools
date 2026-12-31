#!/usr/bin/env bash
# Install local dependencies, migrate, collect static files, and restart.
# The app stays in APP_DIR. This script does not copy or fetch code.
#
# Usage:
#   app-deploy.sh --config /etc/django-deploy/SERVICE.conf

set -euo pipefail

CONFIG=""

usage() {
    cat <<'EOF'
Usage: app-deploy.sh --config PATH

  --config PATH        Deploy config written by deploy.sh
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
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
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
: "${APP_DIR:?}"
: "${ENV_FILE:?}"
: "${SERVICE_NAME:?}"
: "${PYTHON_BIN:?}"
: "${SETTINGS_MODULE:?}"
PERMS_HELPER="${PERMS_HELPER:-/usr/local/sbin/${SERVICE_NAME}-fix-perms}"
CHECK_SETTINGS="${CHECK_SETTINGS:-/usr/local/lib/django-deploy/check_settings.py}"

if [[ ! -f "${APP_DIR}/manage.py" ]]; then
    echo "Error: ${APP_DIR}/manage.py not found." >&2
    exit 1
fi

REQUIREMENTS=""
if [[ -f "${APP_DIR}/requirements.txt" ]]; then
    REQUIREMENTS="${APP_DIR}/requirements.txt"
elif [[ -n "${SOURCE_REPO:-}" && -f "${SOURCE_REPO}/requirements.txt" ]]; then
    REQUIREMENTS="${SOURCE_REPO}/requirements.txt"
fi

if [[ -z "${REQUIREMENTS}" ]]; then
    echo "Error: requirements.txt not found." >&2
    exit 1
fi

echo "==> Installing Python dependencies"
cd "${APP_DIR}"
"${PYTHON_BIN}" -m venv .venv
.venv/bin/pip install --upgrade pip
.venv/bin/pip install -r "${REQUIREMENTS}"
if ! .venv/bin/python -c 'import gunicorn' >/dev/null 2>&1; then
    echo "    gunicorn missing from requirements; installing it"
    .venv/bin/pip install gunicorn
fi

if [[ ! -f "${ENV_FILE}" ]]; then
    echo "Error: ${ENV_FILE} is missing. Run deploy.sh first." >&2
    exit 1
fi

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

echo "==> Checking Django settings against the environment"
if [[ ! -f "${CHECK_SETTINGS}" ]]; then
    echo "Error: ${CHECK_SETTINGS} is missing. Run deploy.sh to reinstall it." >&2
    exit 1
fi
SETTINGS_OUTPUT="$(
    APP_DIR="${APP_DIR}" \
    DJANGO_SETTINGS_MODULE="${SETTINGS_MODULE}" \
    "${APP_DIR}/.venv/bin/python" "${CHECK_SETTINGS}"
)"
STATIC_ROOT="$(printf '%s\n' "${SETTINGS_OUTPUT}" | sed -n 's/^STATIC_ROOT=//p')"
MEDIA_ROOT="$(printf '%s\n' "${SETTINGS_OUTPUT}" | sed -n 's/^MEDIA_ROOT=//p')"

echo "==> Migrating and collecting static files"
.venv/bin/python manage.py migrate --noinput
if [[ -n "$(find "${APP_DIR}" -path '*/locale/*/LC_MESSAGES' -not -path '*/.venv/*' -print -quit)" ]]; then
    if command -v msgfmt >/dev/null 2>&1; then
        .venv/bin/python manage.py compilemessages || true
    fi
fi
if [[ -n "${STATIC_ROOT}" ]]; then
    .venv/bin/python manage.py collectstatic --noinput
else
    echo "    STATIC_ROOT is unset; skipping collectstatic"
fi

echo "==> Fixing permissions and restarting ${SERVICE_NAME}"
if [[ -x "${PERMS_HELPER}" ]]; then
    sudo "${PERMS_HELPER}" "${APP_DIR}" "${DEPLOY_USER}" "${MEDIA_ROOT}"
else
    echo "Error: ${PERMS_HELPER} is missing; run deploy.sh to reinstall it." >&2
    exit 1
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
