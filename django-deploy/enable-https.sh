#!/usr/bin/env bash
# Obtain a Let's Encrypt certificate and configure Nginx for HTTPS.
#
# Prerequisites:
#   - DNS for the hostname points to this server
#   - HTTP already works (port 80)
#   - EC2 security group allows inbound TCP 443
#
# Example:
#   ./enable-https.sh --hostname app.example.com --email you@example.com
#   ./enable-https.sh --hostname www.example.com --extra-hostnames example.com

set -euo pipefail

HOSTNAME=""
EXTRA_HOSTNAMES=""
EMAIL="${CERTBOT_EMAIL:-}"
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: enable-https.sh --hostname NAME [options]

Required:
  --hostname NAME          Primary domain for the certificate

Options:
  --extra-hostnames LIST   Comma-separated additional names (e.g. example.com)
  --email ADDRESS          Let's Encrypt contact email (or set CERTBOT_EMAIL)
  --dry-run                Test certbot without issuing a real certificate
  -h, --help               Show this help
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
        --email)
            EMAIL="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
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

DOMAINS=(-d "${HOSTNAME}")
if [[ -n "${EXTRA_HOSTNAMES}" ]]; then
    IFS=',' read -ra EXTRA <<< "${EXTRA_HOSTNAMES}"
    for name in "${EXTRA[@]}"; do
        name="${name// /}"
        [[ -n "${name}" ]] && DOMAINS+=(-d "${name}")
    done
fi

if ! command -v certbot >/dev/null; then
    echo "==> Installing Certbot"
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y certbot python3-certbot-nginx
fi

echo "==> Checking Nginx is listening on port 80"
if ! sudo ss -tlnp | grep -q ':80 '; then
    echo "Error: nothing is listening on port 80. Fix HTTP first." >&2
    exit 1
fi

if ! sudo ss -tlnp | grep -q ':443 '; then
    echo "    Port 443 is not open yet (expected before certbot runs)."
    echo "    Ensure your EC2 security group allows inbound TCP 443."
fi

# --keep-until-expiring reinstalls an existing cert into Nginx after deploy.sh
# rewrites the HTTP-only site file. A new cert is issued only when none exists
# or renewal is due.
CERTBOT_ARGS=(--nginx --agree-tos --redirect --non-interactive --keep-until-expiring "${DOMAINS[@]}")
if [[ -n "${EMAIL}" ]]; then
    CERTBOT_ARGS+=(--email "${EMAIL}")
elif [[ -d "/etc/letsencrypt/live/${HOSTNAME}" ]]; then
    CERTBOT_ARGS+=(--register-unsafely-without-email)
else
    echo "Error: --email or CERTBOT_EMAIL is required to issue the first certificate." >&2
    exit 1
fi
if [[ "${DRY_RUN}" -eq 1 ]]; then
    CERTBOT_ARGS+=(--dry-run)
fi

echo "==> Enabling HTTPS for: ${HOSTNAME}${EXTRA_HOSTNAMES:+, ${EXTRA_HOSTNAMES}}"
sudo certbot "${CERTBOT_ARGS[@]}"

echo "==> Verifying HTTPS"
if [[ "${DRY_RUN}" -eq 0 ]]; then
    curl -fsSI "https://${HOSTNAME}/" | head -n 5 || true
    sudo systemctl status nginx --no-pager
    echo
    echo "Done. Certbot will auto-renew via systemd timer."
    echo "Test renewal: sudo certbot renew --dry-run"
fi
