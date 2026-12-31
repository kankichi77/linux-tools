#!/usr/bin/env bash
# Bootstrap a Django site already present on this Ubuntu server.
# Installs apt packages, Nginx, Gunicorn, and Let's Encrypt.
# GitHub Actions is optional.
# Run as a user that can sudo (default: ubuntu).
#
# Example:
#   ./deploy.sh --hostname app.example.com --email you@example.com \
#     --source-repo /home/ubuntu/github/myapp
#
# Optional GitHub Actions:
#   ./deploy.sh --hostname app.example.com --email you@example.com \
#     --source-repo /home/ubuntu/github/myapp \
#     --github-repo you/myapp --runner-token TOKEN

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="/usr/local/lib/django-deploy"

DEPLOY_USER="${DEPLOY_USER:-ubuntu}"
SOURCE_REPO="${SOURCE_REPO:-}"
APP_SUBDIR="${APP_SUBDIR:-}"
SERVICE_NAME="${SERVICE_NAME:-}"
WSGI_MODULE="${WSGI_MODULE:-}"
GITHUB_REPO="${GITHUB_REPO:-}"
RUNNER_TOKEN="${RUNNER_TOKEN:-}"
RUNNER_LABEL="${RUNNER_LABEL:-}"
HOSTNAME=""
EXTRA_HOSTNAMES=""
SKIP_APT=0
SKIP_APP_INSTALL=0
SKIP_HTTPS=0
CERTBOT_EMAIL_FLAG="${CERTBOT_EMAIL:-}"
STATIC_ROOT=""
MEDIA_ROOT=""
PYTHON_VERSION=""

usage() {
    cat <<'EOF'
Usage: deploy.sh --hostname NAME --source-repo PATH [options]

Required:
  --hostname NAME          Primary server_name for Nginx and ALLOWED_HOSTS
  --source-repo PATH       Local Django project already on this server

Options:
  --email ADDRESS          Let's Encrypt contact (or set CERTBOT_EMAIL).
                           Required unless --skip-https is set.
  --extra-hostnames LIST   Comma-separated extra server names (e.g. example.com)
  --app-subdir DIR         Directory that contains manage.py (default: auto-detect)
  --deploy-user USER       File owner for the app tree (default: ubuntu)
  --service-name NAME      systemd unit name (default: repo directory name)
  --wsgi-module MODULE     Gunicorn app, e.g. config.wsgi:application (default: auto)
  --skip-apt               Skip apt package installation
  --skip-app-install       Skip venv/pip/migrate/collectstatic/service restart
  --skip-https             Do not obtain or reinstall a TLS certificate
  --github-repo OWNER/REPO Enable GitHub Actions for this repository
  --runner-token TOKEN     Self-hosted runner registration token
  --runner-label LABEL     Extra runner label when one repo has two servers
  -h, --help               Show this help

Environment overrides: DEPLOY_USER, SOURCE_REPO, APP_SUBDIR,
SERVICE_NAME, WSGI_MODULE, GITHUB_REPO, RUNNER_TOKEN, CERTBOT_EMAIL

The Django project must read SECRET_KEY, DEBUG, ALLOWED_HOSTS, and
CSRF_TRUSTED_ORIGINS from the environment. STATIC_ROOT is optional.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --hostname)
            HOSTNAME="$2"
            shift 2
            ;;
        --extra-hostnames)
            EXTRA_HOSTNAMES="$2"
            shift 2
            ;;
        --source-repo)
            SOURCE_REPO="$2"
            shift 2
            ;;
        --app-subdir)
            APP_SUBDIR="$2"
            shift 2
            ;;
        --deploy-user)
            DEPLOY_USER="$2"
            shift 2
            ;;
        --service-name)
            SERVICE_NAME="$2"
            shift 2
            ;;
        --wsgi-module)
            WSGI_MODULE="$2"
            shift 2
            ;;
        --email)
            CERTBOT_EMAIL_FLAG="$2"
            shift 2
            ;;
        --skip-apt)
            SKIP_APT=1
            shift
            ;;
        --skip-app-install)
            SKIP_APP_INSTALL=1
            shift
            ;;
        --skip-https)
            SKIP_HTTPS=1
            shift
            ;;
        --github-repo)
            GITHUB_REPO="$2"
            shift 2
            ;;
        --runner-token)
            RUNNER_TOKEN="$2"
            shift 2
            ;;
        --runner-label)
            RUNNER_LABEL="$2"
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

if [[ -z "${HOSTNAME}" ]]; then
    echo "Error: --hostname is required." >&2
    usage >&2
    exit 1
fi

if [[ -z "${SOURCE_REPO}" ]]; then
    echo "Error: --source-repo is required. The app must already be on this server." >&2
    usage >&2
    exit 1
fi

if [[ "${SKIP_HTTPS}" -eq 0 && -z "${CERTBOT_EMAIL_FLAG}" ]]; then
    echo "Error: --email or CERTBOT_EMAIL is required before HTTPS host changes." >&2
    echo "Pass --skip-https to leave TLS alone." >&2
    exit 1
fi

if [[ -n "${RUNNER_TOKEN}" && -z "${GITHUB_REPO}" ]]; then
    echo "Error: --runner-token requires --github-repo OWNER/REPO." >&2
    exit 1
fi

if [[ "$(id -un)" != "${DEPLOY_USER}" ]]; then
    echo "Warning: running as $(id -un); expected ${DEPLOY_USER}." >&2
fi

sanitize_name() {
    local raw="$1"
    raw="${raw%.git}"
    raw="$(basename "${raw}")"
    raw="$(echo "${raw}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g; s/--*/-/g; s/^-//; s/-$//')"
    if [[ -z "${raw}" ]]; then
        raw="django"
    fi
    echo "${raw}"
}

detect_app_subdir() {
    local root="$1"
    local found=()
    local candidate

    if [[ -n "${APP_SUBDIR}" ]]; then
        if [[ ! -f "${root}/${APP_SUBDIR}/manage.py" ]]; then
            echo "Error: ${root}/${APP_SUBDIR}/manage.py not found." >&2
            exit 1
        fi
        echo "${APP_SUBDIR}"
        return
    fi

    if [[ -f "${root}/manage.py" ]]; then
        echo ""
        return
    fi

    shopt -s nullglob
    for candidate in "${root}"/*/manage.py; do
        found+=("$(basename "$(dirname "${candidate}")")")
    done
    shopt -u nullglob

    if [[ "${#found[@]}" -eq 1 ]]; then
        echo "${found[0]}"
        return
    fi

    echo "Error: could not find manage.py in ${root}." >&2
    echo "Pass --app-subdir DIR for the directory that contains manage.py." >&2
    exit 1
}

detect_wsgi_module() {
    local app_dir="$1"
    local matches=()
    local wsgi rel module

    if [[ -n "${WSGI_MODULE}" ]]; then
        if [[ "${WSGI_MODULE}" != *:* ]]; then
            WSGI_MODULE="${WSGI_MODULE}:application"
        fi
        echo "${WSGI_MODULE}"
        return
    fi

    while IFS= read -r wsgi; do
        matches+=("${wsgi}")
    done < <(find "${app_dir}" -name wsgi.py \
        -not -path '*/.venv/*' \
        -not -path '*/venv/*' \
        -not -path '*/site-packages/*' \
        | sort)

    if [[ "${#matches[@]}" -ne 1 ]]; then
        echo "Error: could not auto-detect a single wsgi.py under ${app_dir}." >&2
        echo "Pass --wsgi-module package.wsgi:application." >&2
        exit 1
    fi

    rel="${matches[0]#"${app_dir}"/}"
    module="${rel%/wsgi.py}"
    module="${module//\//.}"
    echo "${module}.wsgi:application"
}

detect_settings_module() {
    local app_dir="$1"
    local manage="${app_dir}/manage.py"
    local module=""

    if [[ -f "${manage}" ]]; then
        module="$(sed -n "s/.*DJANGO_SETTINGS_MODULE['\\\"], ['\\\"]\\([^'\\\"]*\\).*/\\1/p" "${manage}" | head -n 1)"
    fi
    if [[ -z "${module}" ]]; then
        echo "Error: could not read DJANGO_SETTINGS_MODULE from ${manage}." >&2
        exit 1
    fi
    echo "${module}"
}

install_kit() {
    sudo mkdir -p "${LIB_DIR}"
    sudo cp \
        "${SCRIPT_DIR}/deploy.sh" \
        "${SCRIPT_DIR}/enable-https.sh" \
        "${SCRIPT_DIR}/fix-permissions.sh" \
        "${SCRIPT_DIR}/app-deploy.sh" \
        "${SCRIPT_DIR}/check_settings.py" \
        "${SCRIPT_DIR}/nginx.conf.template" \
        "${SCRIPT_DIR}/gunicorn.service.template" \
        "${LIB_DIR}/"
    sudo chmod 755 \
        "${LIB_DIR}/deploy.sh" \
        "${LIB_DIR}/enable-https.sh" \
        "${LIB_DIR}/fix-permissions.sh" \
        "${LIB_DIR}/app-deploy.sh" \
        "${LIB_DIR}/check_settings.py"
}

write_config() {
    sudo mkdir -p /etc/django-deploy
    sudo tee "${CONFIG_FILE}" > /dev/null <<EOF
DEPLOY_USER='${DEPLOY_USER}'
SOURCE_REPO='${SOURCE_REPO}'
APP_SUBDIR='${APP_SUBDIR}'
APP_DIR='${APP_DIR}'
ENV_FILE='${ENV_FILE}'
SERVICE_NAME='${SERVICE_NAME}'
WSGI_MODULE='${WSGI_MODULE}'
SETTINGS_MODULE='${SETTINGS_MODULE}'
PYTHON_BIN='${PYTHON_BIN}'
PERMS_HELPER='${PERMS_HELPER}'
CHECK_SETTINGS='${LIB_DIR}/check_settings.py'
HOSTNAME='${HOSTNAME}'
EXTRA_HOSTNAMES='${EXTRA_HOSTNAMES}'
STATIC_ROOT='${STATIC_ROOT}'
MEDIA_ROOT='${MEDIA_ROOT}'
GITHUB_REPO='${GITHUB_REPO}'
EOF
    sudo chmod 644 "${CONFIG_FILE}"
}

grant_traverse() {
    local path="$1"
    path="$(cd "${path}" && pwd)"
    while [[ "${path}" != "/" ]]; do
        sudo chmod o+x "${path}"
        path="$(dirname "${path}")"
    done
}

set_app_permissions() {
    sudo chown -R "${DEPLOY_USER}:www-data" "${APP_DIR}"
    sudo find "${APP_DIR}" -type d -exec chmod 775 {} \;
    sudo find "${APP_DIR}" -type f ! -path "${APP_DIR}/.venv/*" -exec chmod 664 {} \;
    if [[ -d "${APP_DIR}/.venv/bin" ]]; then
        sudo chmod -R 755 "${APP_DIR}/.venv/bin"
    fi
    if [[ -d "${APP_DIR}/.venv/lib" ]]; then
        sudo chmod -R g+rX "${APP_DIR}/.venv/lib"
    fi
    if [[ -f "${ENV_FILE}" ]]; then
        sudo chown "${DEPLOY_USER}:www-data" "${ENV_FILE}"
        sudo chmod 640 "${ENV_FILE}"
    fi
    grant_traverse "${APP_DIR}"
    sudo "${PERMS_HELPER}" "${APP_DIR}" "${DEPLOY_USER}" "${MEDIA_ROOT}"
}

render_template() {
    local template="$1"
    sed \
        -e "s|__SERVER_NAMES__|${SERVER_NAMES}|g" \
        -e "s|__APP_DIR__|${APP_DIR}|g" \
        -e "s|__ENV_FILE__|${ENV_FILE}|g" \
        -e "s|__SERVICE_NAME__|${SERVICE_NAME}|g" \
        -e "s|__WSGI_MODULE__|${WSGI_MODULE}|g" \
        -e "s|__MEDIA_ROOT__|${MEDIA_ROOT}|g" \
        "${template}"
}

static_location_block() {
    if [[ -z "${STATIC_ROOT}" ]]; then
        return
    fi
    cat <<EOF
    location /static/ {
        alias ${STATIC_ROOT}/;
        expires 30d;
        add_header Cache-Control "public";
    }
EOF
}

write_nginx_site() {
    local rendered
    rendered="$(render_template "${SCRIPT_DIR}/nginx.conf.template")"
    STATIC_LOCATION="$(static_location_block)"
    printf '%s\n' "${rendered}" | STATIC_LOCATION="${STATIC_LOCATION}" "${PYTHON_BIN}" -c '
import os, sys
text = sys.stdin.read()
block = os.environ.get("STATIC_LOCATION", "")
if block and not block.endswith("\n"):
    block += "\n"
sys.stdout.write(text.replace("__STATIC_LOCATION__\n", block).replace("__STATIC_LOCATION__", block))
'
}

require_settings_source() {
    local settings
    settings="$(find "${APP_DIR}" -name settings.py -not -path '*/.venv/*' -not -path '*/venv/*' | head -n 1 || true)"
    if [[ -z "${settings}" ]]; then
        echo "Error: no settings.py found under ${APP_DIR}." >&2
        exit 1
    fi
    if ! grep -q 'STATIC_ROOT' "${settings}"; then
        echo "    ${settings} does not set STATIC_ROOT; static files will be skipped."
    fi
    local name
    for name in SECRET_KEY DEBUG ALLOWED_HOSTS CSRF_TRUSTED_ORIGINS; do
        if ! grep -q "${name}" "${settings}"; then
            echo "Error: ${settings} does not mention ${name}." >&2
            exit 1
        fi
    done
}

run_settings_check() {
    local output
    if [[ ! -x "${APP_DIR}/.venv/bin/python" ]]; then
        echo "Error: ${APP_DIR}/.venv is missing. Install the app before checking settings." >&2
        exit 1
    fi
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
    output="$(
        APP_DIR="${APP_DIR}" \
        DJANGO_SETTINGS_MODULE="${SETTINGS_MODULE}" \
        "${APP_DIR}/.venv/bin/python" "${SCRIPT_DIR}/check_settings.py"
    )"
    STATIC_ROOT="$(printf '%s\n' "${output}" | sed -n 's/^STATIC_ROOT=//p')"
    MEDIA_ROOT="$(printf '%s\n' "${output}" | sed -n 's/^MEDIA_ROOT=//p')"
    if [[ -z "${MEDIA_ROOT}" ]]; then
        echo "Error: settings check did not return MEDIA_ROOT." >&2
        exit 1
    fi
    if [[ -z "${STATIC_ROOT}" ]]; then
        echo "    STATIC_ROOT is unset; skipping collectstatic and the Nginx static location."
    fi
}

write_workflow() {
    local dest="$1"
    local workdir="."
    local runs_on="[self-hosted, Linux]"
    local requirements="requirements.txt"
    if [[ -n "${APP_SUBDIR}" ]]; then
        workdir="${APP_SUBDIR}"
        if [[ ! -f "${APP_DIR}/requirements.txt" && -f "${SOURCE_REPO}/requirements.txt" ]]; then
            requirements="../requirements.txt"
        fi
    fi
    if [[ -n "${RUNNER_LABEL}" ]]; then
        runs_on="[self-hosted, Linux, ${RUNNER_LABEL}]"
    fi

    mkdir -p "$(dirname "${dest}")"
    cat > "${dest}" <<EOF
name: Deploy Django site

on:
  push:
    branches: [main]
  workflow_dispatch:

jobs:
  test:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: ${workdir}
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with:
          python-version: "${PYTHON_VERSION}"
      - run: pip install -r ${requirements}
      - run: python manage.py check
      - run: python manage.py migrate --noinput
      - run: python manage.py test --verbosity=1

  deploy:
    needs: test
    runs-on: ${runs_on}
    if: github.ref == 'refs/heads/main'
    steps:
      - name: Update live app and restart
        run: |
          cd "${SOURCE_REPO}"
          git fetch origin
          git reset --hard origin/main
          ${APP_DEPLOY_WRAPPER}
EOF
    if [[ "$(id -un)" != "${DEPLOY_USER}" ]]; then
        chown "${DEPLOY_USER}:${DEPLOY_USER}" "${dest}" 2>/dev/null || true
    fi
}

install_github_runner() {
    local runner_dir="$1"
    local arch version url

    case "$(uname -m)" in
        x86_64) arch="x64" ;;
        aarch64|arm64) arch="arm64" ;;
        *)
            echo "Error: unsupported CPU architecture $(uname -m) for the GitHub Actions runner." >&2
            exit 1
            ;;
    esac

    mkdir -p "${runner_dir}"
    if [[ ! -f "${runner_dir}/config.sh" ]]; then
        echo "==> Downloading the latest GitHub Actions runner"
        version="$("${PYTHON_BIN}" -c '
import json, urllib.request
with urllib.request.urlopen("https://api.github.com/repos/actions/runner/releases/latest") as response:
    print(json.load(response)["tag_name"].lstrip("v"))
')"
        url="https://github.com/actions/runner/releases/download/v${version}/actions-runner-linux-${arch}-${version}.tar.gz"
        curl -fsSL -o "${runner_dir}/actions-runner.tar.gz" "${url}"
        tar -xzf "${runner_dir}/actions-runner.tar.gz" -C "${runner_dir}"
        rm -f "${runner_dir}/actions-runner.tar.gz"
    fi

    echo "==> Installing GitHub Actions runner dependencies"
    sudo "${runner_dir}/bin/installdependencies.sh"

    if [[ -z "${RUNNER_TOKEN}" ]]; then
        echo "==> Runner files are in ${runner_dir}, but --runner-token was not set."
        echo "    GitHub → Settings → Actions → Runners → New self-hosted runner"
        echo "    Then re-run deploy.sh with --github-repo ${GITHUB_REPO} --runner-token TOKEN"
        return
    fi

    echo "==> Registering self-hosted runner for ${GITHUB_REPO}"
    local config_args=(
        --url "https://github.com/${GITHUB_REPO}"
        --token "${RUNNER_TOKEN}"
        --unattended
        --replace
        --name "${SERVICE_NAME}-$(hostname -s)"
    )
    if [[ -n "${RUNNER_LABEL}" ]]; then
        config_args+=(--labels "${RUNNER_LABEL}")
    fi
    (
        cd "${runner_dir}"
        ./config.sh "${config_args[@]}"
        sudo ./svc.sh install "${DEPLOY_USER}"
        sudo ./svc.sh start
        sudo ./svc.sh status
    )
}

setup_github_actions() {
    local workflow_copy repo_workflow runner_dir

    echo "==> Configuring GitHub Actions"
    if [[ ! -d "${SOURCE_REPO}/.git" ]]; then
        echo "Error: ${SOURCE_REPO} is not a git clone. GitHub Actions needs a clone that can fetch origin/main." >&2
        exit 1
    fi

    workflow_copy="/home/${DEPLOY_USER}/${SERVICE_NAME}-github-actions-deploy.yml"
    write_workflow "${workflow_copy}"
    echo "    Wrote ${workflow_copy}"

    repo_workflow="${SOURCE_REPO}/.github/workflows/deploy.yml"
    if [[ ! -f "${repo_workflow}" ]]; then
        write_workflow "${repo_workflow}"
        echo "    Wrote ${repo_workflow} (commit and push this file)"
    else
        echo "    Keeping existing ${repo_workflow}"
        echo "    Compare it with ${workflow_copy} if deploys do not run."
    fi

    runner_dir="/home/${DEPLOY_USER}/actions-runner-${SERVICE_NAME}"
    install_github_runner "${runner_dir}"
}

echo "==> Django deploy bootstrap"
echo "    hostname: ${HOSTNAME}"

if [[ "${SKIP_APT}" -eq 0 ]]; then
    echo "==> Installing system packages"
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        git curl ca-certificates \
        python3 python3-venv python3-pip python3-dev \
        build-essential \
        nginx gettext \
        certbot python3-certbot-nginx
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is not installed." >&2
    exit 1
fi
PYTHON_BIN="python3"
PYTHON_VERSION="$("${PYTHON_BIN}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"

if [[ ! -d "${SOURCE_REPO}" ]]; then
    echo "Error: source repo not found: ${SOURCE_REPO}" >&2
    exit 1
fi

SOURCE_REPO="$(cd "${SOURCE_REPO}" && pwd)"
APP_SUBDIR="$(detect_app_subdir "${SOURCE_REPO}")"
if [[ -n "${APP_SUBDIR}" ]]; then
    APP_DIR="${SOURCE_REPO}/${APP_SUBDIR}"
else
    APP_DIR="${SOURCE_REPO}"
fi
APP_DIR="$(cd "${APP_DIR}" && pwd)"

if [[ -z "${SERVICE_NAME}" ]]; then
    SERVICE_NAME="$(sanitize_name "${SOURCE_REPO}")"
fi
SERVICE_NAME="$(sanitize_name "${SERVICE_NAME}")"

ENV_FILE="${APP_DIR}/.env"
NGINX_SITE="/etc/nginx/sites-available/${SERVICE_NAME}"
SYSTEMD_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
SUDOERS_FILE="/etc/sudoers.d/${SERVICE_NAME}-deploy"
PERMS_HELPER="/usr/local/sbin/${SERVICE_NAME}-fix-perms"
APP_DEPLOY_WRAPPER="/usr/local/sbin/${SERVICE_NAME}-deploy"
CONFIG_FILE="/etc/django-deploy/${SERVICE_NAME}.conf"

WSGI_MODULE="$(detect_wsgi_module "${APP_DIR}")"
SETTINGS_MODULE="$(detect_settings_module "${APP_DIR}")"

SERVER_NAMES="${HOSTNAME}"
if [[ -n "${EXTRA_HOSTNAMES}" ]]; then
    SERVER_NAMES="${HOSTNAME} ${EXTRA_HOSTNAMES//,/ }"
fi
ALLOWED_HOSTS="${SERVER_NAMES// /,}"

CSRF_SCHEME="https"
if [[ "${SKIP_HTTPS}" -eq 1 ]]; then
    CSRF_SCHEME="http"
fi
CSRF_ORIGINS="${CSRF_SCHEME}://${HOSTNAME}"
if [[ -n "${EXTRA_HOSTNAMES}" ]]; then
    IFS=',' read -ra EXTRA <<< "${EXTRA_HOSTNAMES}"
    for name in "${EXTRA[@]}"; do
        name="${name// /}"
        [[ -n "${name}" ]] && CSRF_ORIGINS="${CSRF_ORIGINS},${CSRF_SCHEME}://${name}"
    done
fi

echo "    hostname(s): ${SERVER_NAMES}"
echo "    app:         ${APP_DIR}"
echo "    service:     ${SERVICE_NAME}"
echo "    wsgi:        ${WSGI_MODULE}"

require_settings_source

if [[ ! -f "${APP_DIR}/requirements.txt" && ! -f "${SOURCE_REPO}/requirements.txt" ]]; then
    echo "Error: requirements.txt not found." >&2
    exit 1
fi

install_kit

echo "==> Creating media directory"
sudo mkdir -p "${APP_DIR}/media"
sudo chown -R "${DEPLOY_USER}:www-data" "${APP_DIR}"
if ! id -nG "${DEPLOY_USER}" | grep -qw www-data; then
    sudo usermod -aG www-data "${DEPLOY_USER}"
fi

if [[ ! -f "${ENV_FILE}" ]]; then
    echo "==> Creating ${ENV_FILE}"
    SECRET_KEY="$("${PYTHON_BIN}" -c 'import secrets; print(secrets.token_urlsafe(50))')"
    PREVIOUS_UMASK="$(umask)"
    umask 077
    cat > "${ENV_FILE}" <<EOF
SECRET_KEY='${SECRET_KEY}'
DEBUG=False
ALLOWED_HOSTS='${ALLOWED_HOSTS}'
CSRF_TRUSTED_ORIGINS='${CSRF_ORIGINS}'
EOF
    umask "${PREVIOUS_UMASK}"
    echo "    Generated a secret key. DEBUG is off. Allowed hosts: ${ALLOWED_HOSTS}"
else
    echo "==> Keeping existing ${ENV_FILE}"
fi
sudo chown "${DEPLOY_USER}:www-data" "${ENV_FILE}"
sudo chmod 640 "${ENV_FILE}"

if [[ "${SKIP_APP_INSTALL}" -eq 0 ]]; then
    echo "==> Installing Python dependencies for the settings check"
    cd "${APP_DIR}"
    "${PYTHON_BIN}" -m venv .venv
    .venv/bin/pip install --upgrade pip
    if [[ -f "${APP_DIR}/requirements.txt" ]]; then
        .venv/bin/pip install -r "${APP_DIR}/requirements.txt"
    else
        .venv/bin/pip install -r "${SOURCE_REPO}/requirements.txt"
    fi
    if ! .venv/bin/python -c 'import gunicorn' >/dev/null 2>&1; then
        .venv/bin/pip install gunicorn
    fi
fi

echo "==> Checking that the app reads the production environment"
run_settings_check

echo "==> Installing permission helper and deploy config"
sudo tee "${PERMS_HELPER}" > /dev/null <<EOF
#!/usr/bin/env bash
exec ${LIB_DIR}/fix-permissions.sh "\$@"
EOF
sudo chmod 755 "${PERMS_HELPER}"
write_config
sudo tee "${APP_DEPLOY_WRAPPER}" > /dev/null <<EOF
#!/usr/bin/env bash
exec ${LIB_DIR}/app-deploy.sh --config "${CONFIG_FILE}"
EOF
sudo chmod 755 "${APP_DEPLOY_WRAPPER}"

echo "==> Installing Nginx site"
write_nginx_site | sudo tee "${NGINX_SITE}" > /dev/null
sudo ln -sf "${NGINX_SITE}" "/etc/nginx/sites-enabled/${SERVICE_NAME}"
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl enable nginx
sudo systemctl reload nginx

if [[ "${SKIP_HTTPS}" -eq 0 ]]; then
    echo "==> Enabling HTTPS"
    HTTPS_ARGS=(--hostname "${HOSTNAME}" --email "${CERTBOT_EMAIL_FLAG}")
    if [[ -n "${EXTRA_HOSTNAMES}" ]]; then
        HTTPS_ARGS+=(--extra-hostnames "${EXTRA_HOSTNAMES}")
    fi
    "${SCRIPT_DIR}/enable-https.sh" "${HTTPS_ARGS[@]}"
else
    echo "==> Skipping HTTPS (--skip-https)"
fi

echo "==> Installing systemd service"
render_template "${SCRIPT_DIR}/gunicorn.service.template" | sudo tee "${SYSTEMD_UNIT}" > /dev/null
sudo systemctl daemon-reload
sudo systemctl enable "${SERVICE_NAME}"

echo "==> Configuring passwordless service restart and permission fix for ${DEPLOY_USER}"
cat <<EOF | sudo tee "${SUDOERS_FILE}" > /dev/null
${DEPLOY_USER} ALL=(ALL) NOPASSWD: /bin/systemctl restart ${SERVICE_NAME}
${DEPLOY_USER} ALL=(ALL) NOPASSWD: /usr/bin/systemctl restart ${SERVICE_NAME}
${DEPLOY_USER} ALL=(ALL) NOPASSWD: ${PERMS_HELPER}
EOF
sudo chmod 440 "${SUDOERS_FILE}"
if ! sudo visudo -cf "${SUDOERS_FILE}"; then
    sudo rm -f "${SUDOERS_FILE}"
    echo "Error: sudoers file failed validation and was removed." >&2
    exit 1
fi

if [[ "${SKIP_APP_INSTALL}" -eq 0 ]]; then
    echo "==> Migrating, collecting static files, and starting the app"
    "${APP_DEPLOY_WRAPPER}"
    echo "==> Verifying Gunicorn can run as www-data"
    if ! sudo -u www-data "${APP_DIR}/.venv/bin/python3" -m gunicorn --version &>/dev/null; then
        echo "Error: www-data cannot execute Gunicorn. Check permissions on ${APP_DIR}/.venv" >&2
        exit 1
    fi
    sudo systemctl --no-pager --full status "${SERVICE_NAME}"
else
    set_app_permissions
fi

if [[ -n "${GITHUB_REPO}" ]]; then
    setup_github_actions
else
    echo "==> Skipping GitHub Actions (pass --github-repo to enable)"
fi

cat <<EOF

Done.

Next steps:
  1. Review ${ENV_FILE} if you want to change the generated secret or hosts.
  2. Visit ${CSRF_SCHEME}://${HOSTNAME}/ and confirm the site loads.
  3. Create an admin user as www-data so the database stays group-writable:
       sudo -u www-data ${APP_DIR}/.venv/bin/python ${APP_DIR}/manage.py createsuperuser

Later updates on this server: ${APP_DEPLOY_WRAPPER}
HTTPS is re-applied on every run of deploy.sh so the HTTP-only Nginx template does not stick.
EOF

if [[ -n "${GITHUB_REPO}" ]]; then
    cat <<EOF
GitHub Actions: commit .github/workflows/deploy.yml if this script created it, then push to main.
The self-hosted runner updates ${SOURCE_REPO} and runs ${APP_DEPLOY_WRAPPER}.
EOF
fi
