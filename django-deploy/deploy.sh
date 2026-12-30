#!/usr/bin/env bash
# Bootstrap a Django site on a fresh Ubuntu EC2 instance.
# Installs apt packages, Nginx, Gunicorn, Let's Encrypt, and GitHub Actions.
# Run as a user that can sudo (default: ubuntu).
#
# Example — clone, bootstrap, register a self-hosted runner:
#   ./deploy.sh --hostname app.example.com --email you@example.com \
#     --git-url git@github.com:you/myapp.git \
#     --github-repo you/myapp --runner-token TOKEN
#
# Example — repo already cloned:
#   ./deploy.sh --hostname app.example.com --email you@example.com \
#     --source-repo /home/ubuntu/github/myapp

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="/usr/local/lib/django-deploy"

DEPLOY_USER="${DEPLOY_USER:-ubuntu}"
SOURCE_REPO="${SOURCE_REPO:-}"
GIT_URL="${GIT_URL:-}"
APP_SUBDIR="${APP_SUBDIR:-}"
APP_ROOT="${APP_ROOT:-}"
HOSTNAME=""
EXTRA_HOSTNAMES=""
SERVICE_NAME="${SERVICE_NAME:-}"
WSGI_MODULE="${WSGI_MODULE:-}"
GITHUB_REPO="${GITHUB_REPO:-}"
RUNNER_TOKEN="${RUNNER_TOKEN:-}"
RUNNER_LABEL="${RUNNER_LABEL:-}"
SKIP_APT=0
SKIP_SYNC=0
SKIP_APP_INSTALL=0
SKIP_HTTPS=0
SKIP_GITHUB_ACTIONS=0
CERTBOT_EMAIL_FLAG="${CERTBOT_EMAIL:-}"

usage() {
    cat <<'EOF'
Usage: deploy.sh --hostname NAME [options]

Required:
  --hostname NAME          Primary server_name for Nginx and DJANGO_ALLOWED_HOSTS

Options:
  --email ADDRESS          Let's Encrypt contact (or set CERTBOT_EMAIL)
  --extra-hostnames LIST   Comma-separated extra server names (e.g. example.com)
  --git-url URL            Clone this repo if --source-repo is missing
  --source-repo PATH       Git clone to sync from
  --app-subdir DIR         Directory that contains manage.py (default: auto-detect)
  --app-root PATH          Deploy root (default: /var/www/<service-name>)
  --deploy-user USER       File owner for the app tree (default: ubuntu)
  --service-name NAME      systemd unit name (default: repo directory name)
  --wsgi-module MODULE     Gunicorn app, e.g. config.wsgi:application (default: auto)
  --github-repo OWNER/REPO GitHub repo for the self-hosted runner and workflow
  --runner-token TOKEN     Registration token from GitHub → Settings → Actions → Runners
  --runner-label LABEL     Extra runner label (useful when one repo has two servers)
  --skip-apt               Skip apt package installation
  --skip-sync              Skip rsync from the source repo
  --skip-app-install       Skip venv/pip/migrate/collectstatic/service restart
  --skip-https             Do not obtain or reinstall a TLS certificate
  --skip-github-actions    Skip runner install and workflow generation
  -h, --help               Show this help

Environment overrides: DEPLOY_USER, SOURCE_REPO, GIT_URL, APP_SUBDIR, APP_ROOT,
SERVICE_NAME, WSGI_MODULE, GITHUB_REPO, RUNNER_TOKEN, CERTBOT_EMAIL

The Django project should read DJANGO_SECRET_KEY, DJANGO_DEBUG,
DJANGO_ALLOWED_HOSTS, and DJANGO_CSRF_TRUSTED_ORIGINS from the environment.
STATIC_ROOT should be <manage.py dir>/staticfiles and MEDIA_ROOT media/.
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
        --git-url)
            GIT_URL="$2"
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
        --app-root)
            APP_ROOT="$2"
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
        --email)
            CERTBOT_EMAIL_FLAG="$2"
            shift 2
            ;;
        --skip-apt)
            SKIP_APT=1
            shift
            ;;
        --skip-sync)
            SKIP_SYNC=1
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
        --skip-github-actions)
            SKIP_GITHUB_ACTIONS=1
            shift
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

github_repo_from_remote() {
    local url="$1"
    url="${url%.git}"
    if [[ "${url}" =~ github.com[:/]([^/]+)/([^/]+)$ ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    fi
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

install_kit() {
    sudo mkdir -p "${LIB_DIR}"
    sudo cp \
        "${SCRIPT_DIR}/deploy.sh" \
        "${SCRIPT_DIR}/enable-https.sh" \
        "${SCRIPT_DIR}/fix-permissions.sh" \
        "${SCRIPT_DIR}/app-deploy.sh" \
        "${SCRIPT_DIR}/nginx.conf.template" \
        "${SCRIPT_DIR}/gunicorn.service.template" \
        "${LIB_DIR}/"
    sudo chmod 755 \
        "${LIB_DIR}/deploy.sh" \
        "${LIB_DIR}/enable-https.sh" \
        "${LIB_DIR}/fix-permissions.sh" \
        "${LIB_DIR}/app-deploy.sh"
}

write_config() {
    sudo mkdir -p /etc/django-deploy
    sudo tee "${CONFIG_FILE}" > /dev/null <<EOF
DEPLOY_USER='${DEPLOY_USER}'
SOURCE_REPO='${SOURCE_REPO}'
APP_SUBDIR='${APP_SUBDIR}'
APP_ROOT='${APP_ROOT}'
APP_DIR='${APP_DIR}'
ENV_FILE='${ENV_FILE}'
SERVICE_NAME='${SERVICE_NAME}'
WSGI_MODULE='${WSGI_MODULE}'
PYTHON_BIN='${PYTHON_BIN}'
PERMS_HELPER='${PERMS_HELPER}'
HOSTNAME='${HOSTNAME}'
EXTRA_HOSTNAMES='${EXTRA_HOSTNAMES}'
GITHUB_REPO='${GITHUB_REPO}'
EOF
    sudo chmod 644 "${CONFIG_FILE}"
}

set_app_permissions() {
    sudo chown -R "${DEPLOY_USER}:www-data" "${APP_ROOT}"
    sudo find "${APP_ROOT}" -type d -exec chmod 775 {} \;
    if [[ -d "${APP_DIR}" ]]; then
        sudo find "${APP_DIR}" -type f ! -path "${APP_DIR}/.venv/*" -exec chmod 664 {} \;
    fi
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
    sudo "${PERMS_HELPER}"
}

render_template() {
    local template="$1"
    sed \
        -e "s|__SERVER_NAMES__|${SERVER_NAMES}|g" \
        -e "s|__APP_DIR__|${APP_DIR}|g" \
        -e "s|__ENV_FILE__|${ENV_FILE}|g" \
        -e "s|__SERVICE_NAME__|${SERVICE_NAME}|g" \
        -e "s|__WSGI_MODULE__|${WSGI_MODULE}|g" \
        "${template}"
}

warn_settings_contract() {
    local settings
    settings="$(find "${SOURCE_APP}" -name settings.py -not -path '*/.venv/*' -not -path '*/venv/*' | head -n 1 || true)"
    if [[ -z "${settings}" ]]; then
        echo "Warning: no settings.py found under ${SOURCE_APP}." >&2
        return
    fi
    if ! grep -q 'DJANGO_SECRET_KEY' "${settings}"; then
        echo "Warning: ${settings} does not mention DJANGO_SECRET_KEY." >&2
        echo "         systemd will load ${ENV_FILE}; the app must read those variables." >&2
    fi
    if ! grep -q 'STATIC_ROOT' "${settings}"; then
        echo "Warning: ${settings} does not set STATIC_ROOT. collectstatic needs it." >&2
    fi
}

write_workflow() {
    local dest="$1"
    local workdir="."
    local runs_on="[self-hosted, Linux]"
    local requirements="requirements.txt"
    if [[ -n "${APP_SUBDIR}" ]]; then
        workdir="${APP_SUBDIR}"
        if [[ ! -f "${SOURCE_APP}/requirements.txt" && -f "${SOURCE_REPO}/requirements.txt" ]]; then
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
      - uses: actions/checkout@v4
      - name: Sync, migrate, and restart
        run: ${APP_DEPLOY_WRAPPER} "\${GITHUB_WORKSPACE}"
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
        echo "==> Downloading GitHub Actions runner"
        version="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest \
            | "${PYTHON_BIN}" -c 'import json,sys; print(json.load(sys.stdin)["tag_name"].lstrip("v"))')"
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

echo "==> Django deploy bootstrap"
echo "    hostname: ${HOSTNAME}"

if [[ "${SKIP_APT}" -eq 0 ]]; then
    echo "==> Installing system packages"
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        git curl ca-certificates \
        python3 python3-venv python3-pip python3-dev \
        build-essential \
        nginx rsync gettext \
        certbot python3-certbot-nginx
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is not installed." >&2
    exit 1
fi
PYTHON_BIN="python3"
PYTHON_VERSION="$("${PYTHON_BIN}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"

if [[ -z "${SOURCE_REPO}" && -n "${GIT_URL}" ]]; then
    SOURCE_REPO="/home/${DEPLOY_USER}/github/$(sanitize_name "${GIT_URL}")"
fi

if [[ -z "${SOURCE_REPO}" ]]; then
    DEFAULT_SOURCE="$(cd "${SCRIPT_DIR}/.." && pwd)"
    if [[ -f "${DEFAULT_SOURCE}/manage.py" ]] || [[ -n "${APP_SUBDIR}" && -f "${DEFAULT_SOURCE}/${APP_SUBDIR}/manage.py" ]]; then
        SOURCE_REPO="${DEFAULT_SOURCE}"
    fi
fi

if [[ -n "${GIT_URL}" ]]; then
    if [[ ! -d "${SOURCE_REPO}/.git" ]]; then
        echo "==> Cloning ${GIT_URL}"
        mkdir -p "$(dirname "${SOURCE_REPO}")"
        git clone "${GIT_URL}" "${SOURCE_REPO}"
    else
        echo "==> Using existing clone ${SOURCE_REPO}"
    fi
fi

if [[ -z "${SOURCE_REPO}" || ! -d "${SOURCE_REPO}" ]]; then
    echo "Error: pass --source-repo PATH or --git-url URL." >&2
    exit 1
fi

SOURCE_REPO="$(cd "${SOURCE_REPO}" && pwd)"
APP_SUBDIR="$(detect_app_subdir "${SOURCE_REPO}")"
if [[ -n "${APP_SUBDIR}" ]]; then
    SOURCE_APP="${SOURCE_REPO}/${APP_SUBDIR}"
else
    SOURCE_APP="${SOURCE_REPO}"
fi

if [[ -z "${SERVICE_NAME}" ]]; then
    SERVICE_NAME="$(sanitize_name "${SOURCE_REPO}")"
fi
SERVICE_NAME="$(sanitize_name "${SERVICE_NAME}")"

if [[ -z "${APP_ROOT}" ]]; then
    APP_ROOT="/var/www/${SERVICE_NAME}"
fi

APP_DIR="${APP_ROOT}/app"
ENV_FILE="${APP_ROOT}/.env"
NGINX_SITE="/etc/nginx/sites-available/${SERVICE_NAME}"
SYSTEMD_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
SUDOERS_FILE="/etc/sudoers.d/${SERVICE_NAME}-deploy"
PERMS_HELPER="/usr/local/sbin/${SERVICE_NAME}-fix-perms"
APP_DEPLOY_WRAPPER="/usr/local/sbin/${SERVICE_NAME}-deploy"
CONFIG_FILE="/etc/django-deploy/${SERVICE_NAME}.conf"
RUNNER_DIR="/home/${DEPLOY_USER}/actions-runner-${SERVICE_NAME}"

WSGI_MODULE="$(detect_wsgi_module "${SOURCE_APP}")"

if [[ -z "${GITHUB_REPO}" && -d "${SOURCE_REPO}/.git" ]]; then
    REMOTE_URL="$(git -C "${SOURCE_REPO}" remote get-url origin 2>/dev/null || true)"
    if [[ -n "${REMOTE_URL}" ]]; then
        GITHUB_REPO="$(github_repo_from_remote "${REMOTE_URL}")"
    fi
fi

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
echo "    source:      ${SOURCE_APP}"
echo "    target:      ${APP_DIR}"
echo "    service:     ${SERVICE_NAME}"
echo "    wsgi:        ${WSGI_MODULE}"

if [[ -d "${APP_DIR}" ]]; then
    APP_DIR_REAL="$(cd "${APP_DIR}" && pwd)"
    if [[ "${SOURCE_APP}" == "${APP_DIR_REAL}" ]]; then
        echo "Error: source and deploy directory are the same path (${SOURCE_APP})." >&2
        echo "Sync into ${APP_ROOT}/app, not the git clone." >&2
        exit 1
    fi
fi

warn_settings_contract
install_kit

echo "==> Creating application directories"
sudo mkdir -p "${APP_DIR}/media"
sudo chown -R "${DEPLOY_USER}:www-data" "${APP_ROOT}"
if ! id -nG "${DEPLOY_USER}" | grep -qw www-data; then
    sudo usermod -aG www-data "${DEPLOY_USER}"
fi

if [[ "${SKIP_SYNC}" -eq 0 ]]; then
    echo "==> Syncing application files"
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
    if [[ -f "${SOURCE_REPO}/requirements.txt" && ! -f "${APP_DIR}/requirements.txt" ]]; then
        cp "${SOURCE_REPO}/requirements.txt" "${APP_DIR}/requirements.txt"
    fi
fi

if [[ ! -f "${APP_DIR}/manage.py" ]]; then
    echo "Error: ${APP_DIR}/manage.py not found after sync." >&2
    exit 1
fi

if [[ ! -f "${ENV_FILE}" ]]; then
    echo "==> Creating ${ENV_FILE}"
    SECRET_KEY="$("${PYTHON_BIN}" -c 'import secrets; print(secrets.token_urlsafe(50))')"
    PREVIOUS_UMASK="$(umask)"
    umask 077
    cat > "${ENV_FILE}" <<EOF
DJANGO_SECRET_KEY='${SECRET_KEY}'
DJANGO_DEBUG=False
DJANGO_ALLOWED_HOSTS='${ALLOWED_HOSTS}'
DJANGO_CSRF_TRUSTED_ORIGINS='${CSRF_ORIGINS}'
EOF
    umask "${PREVIOUS_UMASK}"
    echo "    Generated a secret key. DEBUG is off. Allowed hosts: ${ALLOWED_HOSTS}"
else
    echo "==> Keeping existing ${ENV_FILE}"
fi
sudo chown "${DEPLOY_USER}:www-data" "${ENV_FILE}"
sudo chmod 640 "${ENV_FILE}"

echo "==> Installing permission helper and deploy config"
sudo tee "${PERMS_HELPER}" > /dev/null <<EOF
#!/usr/bin/env bash
exec ${LIB_DIR}/fix-permissions.sh "${APP_DIR}" "${DEPLOY_USER}"
EOF
sudo chmod 755 "${PERMS_HELPER}"
write_config
sudo tee "${APP_DEPLOY_WRAPPER}" > /dev/null <<EOF
#!/usr/bin/env bash
exec ${LIB_DIR}/app-deploy.sh --config "${CONFIG_FILE}" "\$@"
EOF
sudo chmod 755 "${APP_DEPLOY_WRAPPER}"

echo "==> Installing Nginx site"
render_template "${SCRIPT_DIR}/nginx.conf.template" | sudo tee "${NGINX_SITE}" > /dev/null
sudo ln -sf "${NGINX_SITE}" "/etc/nginx/sites-enabled/${SERVICE_NAME}"
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl enable nginx
sudo systemctl reload nginx

if [[ "${SKIP_HTTPS}" -eq 0 ]]; then
    echo "==> Enabling HTTPS (reinstalls an existing cert into the new Nginx site)"
    HTTPS_ARGS=(--hostname "${HOSTNAME}")
    if [[ -n "${EXTRA_HOSTNAMES}" ]]; then
        HTTPS_ARGS+=(--extra-hostnames "${EXTRA_HOSTNAMES}")
    fi
    if [[ -n "${CERTBOT_EMAIL_FLAG}" ]]; then
        HTTPS_ARGS+=(--email "${CERTBOT_EMAIL_FLAG}")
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
# /bin and /usr/bin are the same files on Ubuntu, but sudo matches the
# path used to invoke the command, so allow both.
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
    echo "==> Installing Python dependencies and starting the app"
    "${APP_DEPLOY_WRAPPER}" "${SOURCE_REPO}"
    echo "==> Verifying Gunicorn can run as www-data"
    if ! sudo -u www-data "${APP_DIR}/.venv/bin/python3" -m gunicorn --version &>/dev/null; then
        echo "Error: www-data cannot execute Gunicorn. Check permissions on ${APP_DIR}/.venv" >&2
        exit 1
    fi
    sudo systemctl --no-pager --full status "${SERVICE_NAME}"
else
    set_app_permissions
fi

WORKFLOW_COPY="/home/${DEPLOY_USER}/${SERVICE_NAME}-github-actions-deploy.yml"
if [[ "${SKIP_GITHUB_ACTIONS}" -eq 0 ]]; then
    echo "==> Configuring GitHub Actions"
    write_workflow "${WORKFLOW_COPY}"
    echo "    Wrote ${WORKFLOW_COPY}"

    REPO_WORKFLOW="${SOURCE_REPO}/.github/workflows/deploy.yml"
    if [[ ! -f "${REPO_WORKFLOW}" ]]; then
        write_workflow "${REPO_WORKFLOW}"
        echo "    Wrote ${REPO_WORKFLOW} (commit and push this file)"
    else
        echo "    Keeping existing ${REPO_WORKFLOW}"
        echo "    Compare it with ${WORKFLOW_COPY} if deploys do not run."
    fi

    if [[ -n "${GITHUB_REPO}" ]]; then
        install_github_runner "${RUNNER_DIR}"
    else
        echo "    No GitHub repo detected. Pass --github-repo OWNER/REPO to install the runner."
    fi
else
    echo "==> Skipping GitHub Actions (--skip-github-actions)"
fi

cat <<EOF

Done.

Next steps:
  1. Review ${ENV_FILE} if you want to change the generated secret or hosts.
  2. Visit ${CSRF_SCHEME}://${HOSTNAME}/ and confirm the site loads.
  3. Create an admin user as www-data so the database stays group-writable:
       sudo -u www-data ${APP_DIR}/.venv/bin/python ${APP_DIR}/manage.py createsuperuser
  4. Commit .github/workflows/deploy.yml if this script created it, then push to main.

Ongoing deploys: push to main. The self-hosted runner runs ${APP_DEPLOY_WRAPPER}.
HTTPS is re-applied on every run of deploy.sh so the HTTP-only Nginx template does not stick.
EOF
