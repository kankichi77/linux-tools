# Django deploy (Ubuntu EC2)

Generic bootstrap for a Django site on a freshly created Ubuntu EC2 instance. One run installs apt packages, Nginx, Gunicorn, Let's Encrypt HTTPS, and a GitHub Actions self-hosted runner.

This follows the same layout used on Family Hub and Heichinrou: the git clone stays in the home directory, the live app is rsynced to `/var/www/<service>/app`, secrets live in `/var/www/<service>/.env`, Gunicorn runs as `www-data`, and later deploys come from GitHub Actions on the box (no inbound SSH from GitHub).

Server user: **`ubuntu`**

Use a current Ubuntu LTS image. Open the security group for inbound **22** (your SSH), **80**, and **443**. Point DNS at the instance before requesting a certificate.

## Django project contract

The live process reads environment variables from systemd. The app should honour:

| Variable | Purpose |
|----------|---------|
| `DJANGO_SECRET_KEY` | Secret key |
| `DJANGO_DEBUG` | `False` in production |
| `DJANGO_ALLOWED_HOSTS` | Comma-separated hostnames |
| `DJANGO_CSRF_TRUSTED_ORIGINS` | Comma-separated `https://` origins |

Also set `STATIC_ROOT` to `staticfiles/` next to `manage.py`, `MEDIA_ROOT` to `media/`, and put `gunicorn` in `requirements.txt`. When `DEBUG` is off, trust the proxy:

```python
SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
SESSION_COOKIE_SECURE = True
CSRF_COOKIE_SECURE = True
```

`manage.py` may sit at the repo root or in one subdirectory (`web/`, `app/`, …). Pass `--app-subdir` if auto-detect is not enough.

## Layout on the instance

```
/home/ubuntu/github/<repo>/          # git clone
/var/www/<service>/
├── .env                             # generated secrets; not overwritten on re-run
└── app/                             # rsync of the Django project
    ├── manage.py
    ├── .venv/
    ├── staticfiles/
    ├── media/
    └── db.sqlite3
/etc/django-deploy/<service>.conf    # paths used by later deploys
/usr/local/sbin/<service>-deploy     # called by GitHub Actions
```

`.env` sits outside `app/` so `rsync --delete` cannot remove it.

## Fresh server

SSH in as `ubuntu`. Copy this directory onto the instance, or clone `linux-tools`. Private Django repos need a deploy key before `git clone`.

```bash
# After DNS points at the instance:
cd django-deploy
chmod +x deploy.sh enable-https.sh fix-permissions.sh app-deploy.sh

./deploy.sh \
  --hostname app.example.com \
  --email you@example.com \
  --git-url git@github.com:you/myapp.git \
  --github-repo you/myapp \
  --runner-token TOKEN
```

`--runner-token` comes from GitHub → **Settings** → **Actions** → **Runners** → **New self-hosted runner**. The token expires after about an hour. If you omit it, the script still writes the workflow and downloads the runner; re-run with the token to register.

If the Django repo is already cloned:

```bash
./deploy.sh \
  --hostname app.example.com \
  --email you@example.com \
  --source-repo /home/ubuntu/github/myapp \
  --github-repo you/myapp \
  --runner-token TOKEN
```

The script will:

1. Install `git`, Python, `nginx`, `rsync`, `gettext`, Certbot, and build tools.
2. Clone the repo when `--git-url` is set and the clone is missing.
3. Create `/var/www/<service>/app/` and `app/media/` (`ubuntu:www-data`, setgid on media).
4. Rsync the project into `app/`, excluding `.git`, the virtualenv, `db.sqlite3`, `.env`, `media/`, and `staticfiles/`.
5. Create `.env` if it is missing, with a generated secret key, `DEBUG=False`, and hosts/CSRF origins for the names you passed.
6. Install the Nginx site, then enable HTTPS (HTTP redirects to HTTPS).
7. Install and enable the systemd Gunicorn service (`python3 -m gunicorn`, unix socket).
8. Allow `ubuntu` to restart the service and fix media/DB permissions without a password.
9. Create the venv, install requirements, migrate, collectstatic, and start Gunicorn.
10. Write `.github/workflows/deploy.yml` when that file is missing, and register a self-hosted runner when a token is provided.

Commit the generated workflow if the script created it, then push to `main`.

## Useful flags

| Flag | Purpose |
|------|---------|
| `--extra-hostnames LIST` | Comma-separated extra server names |
| `--app-subdir DIR` | Directory that contains `manage.py` |
| `--service-name NAME` | systemd / Nginx site name |
| `--wsgi-module MODULE` | e.g. `config.wsgi:application` |
| `--app-root PATH` | Deploy root (default `/var/www/<service>`) |
| `--runner-label LABEL` | Extra Actions label when one repo has two servers |
| `--skip-apt` | Skip package install |
| `--skip-sync` | Only refresh Nginx, systemd, and permissions |
| `--skip-app-install` | Skip pip, migrate, collectstatic, and restart |
| `--skip-https` | Leave TLS alone |
| `--skip-github-actions` | Skip runner install and workflow generation |
| `--email ADDRESS` | Let's Encrypt contact (or `CERTBOT_EMAIL`) |

## Admin user

Create the first admin as `www-data` so the sqlite file is not re-owned by `ubuntu`:

```bash
sudo -u www-data /var/www/<service>/app/.venv/bin/python \
    /var/www/<service>/app/manage.py createsuperuser
```

## GitHub Actions

Workflow: `.github/workflows/deploy.yml`

| Job | Where it runs | What it does |
|-----|---------------|--------------|
| `test` | `ubuntu-latest` | `check`, `migrate`, `test` |
| `deploy` | self-hosted runner on EC2 | rsync, pip, migrate, collectstatic, restart |

The deploy job checks out the repo on the runner and calls `/usr/local/sbin/<service>-deploy`. It does not overwrite `.env`, `db.sqlite3`, or `media/`.

If one GitHub repo deploys to two servers, give each runner a distinct `--runner-label` and re-run so the workflow `runs-on` line includes that label.

A successful Actions run already migrated and restarted. Do not run the deploy helper again after that unless the Action failed.

## HTTPS

`deploy.sh` writes the HTTP Nginx template, then runs Certbot so HTTPS is re-applied. Existing certificates are reused. Pass `--email` on the first issue. `enable-https.sh` can refresh a certificate without a full deploy.

If 443 is missing, confirm the security group allows inbound TCP 443, then re-run `deploy.sh` with `--email`.

## Re-run

Safe to repeat after pulling clone updates, or to refresh Nginx/systemd:

```bash
cd /home/ubuntu/github/myapp
git pull
/usr/local/lib/django-deploy/deploy.sh \
  --hostname app.example.com \
  --source-repo /home/ubuntu/github/myapp
```

An existing `.env` is left alone. If you first bootstrapped with `--skip-https`, edit `DJANGO_CSRF_TRUSTED_ORIGINS` to `https://` after certificates are in place.

## Troubleshooting

| Symptom | Check |
|---------|--------|
| 502 Bad Gateway | `sudo journalctl -u <service> -n 50` |
| CSS or JS 404 | `STATIC_ROOT`, then `ls /var/www/<service>/app/staticfiles/` |
| DisallowedHost | `DJANGO_ALLOWED_HOSTS` in `/var/www/<service>/.env` |
| CSRF failure on login | `DJANGO_CSRF_TRUSTED_ORIGINS` should list `https://` plus each hostname |
| Deploy job queued forever | Runner offline: `sudo /home/ubuntu/actions-runner-<service>/svc.sh status` |
| Gunicorn `status=203/EXEC` | `.venv/bin` lost execute bits; re-run `deploy.sh` |
| Certificate failed | DNS must point at this instance; ports 80 and 443 must be open |
| `manage.py` not found | Pass `--app-subdir` |

Logs:

```bash
sudo journalctl -u <service> -f
sudo tail -f /var/log/nginx/error.log
```
