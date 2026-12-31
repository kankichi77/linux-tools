# Django deploy (Ubuntu)

Generic local bootstrap for a Django site already present on an Ubuntu server. One run installs apt packages, Nginx, Gunicorn, and Let's Encrypt HTTPS. GitHub Actions is optional.

The app stays in the directory you pass. This kit does not clone, copy, or fetch the project.

Server user: **`ubuntu`**

Use a current Ubuntu LTS image. Open the security group for inbound **22** (your SSH), **80**, and **443**. Point DNS at the instance before requesting a certificate.

## Django project contract

The live process reads these environment variables from systemd. The app must honour them:

| Variable | Purpose |
|----------|---------|
| `SECRET_KEY` | Secret key |
| `DEBUG` | `False` in production |
| `ALLOWED_HOSTS` | Comma-separated hostnames |
| `CSRF_TRUSTED_ORIGINS` | Comma-separated `https://` origins |

`STATIC_ROOT` is optional. If it is set, typically `staticfiles/` next to `manage.py`, deploy runs `collectstatic` and Nginx serves `/static/`. If it is missing, those steps are skipped. `MEDIA_ROOT` should be `media/` when the app stores uploads. Put the app's packages in `requirements.txt`. Gunicorn is installed if that file omits it.

When `DEBUG` is off, trust the proxy:

```python
SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
SESSION_COOKIE_SECURE = True
CSRF_COOKIE_SECURE = True
```

`deploy.sh` stops if `settings.py` does not mention the four environment names, and again if the running settings do not match `.env`.

`manage.py` may sit at the repo root or in one subdirectory (`web/`, `app/`, …). Pass `--app-subdir` if auto-detect is not enough.

## Layout on the instance

```
/home/ubuntu/github/<repo>/     # the live Django project
├── manage.py
├── .env                        # generated secrets; not overwritten on re-run
├── .venv/
├── staticfiles/                # only when STATIC_ROOT is set
├── media/
└── db.sqlite3
/etc/django-deploy/<service>.conf
/usr/local/sbin/<service>-deploy
```

If `manage.py` is in a subdirectory, `.env` is written next to `manage.py`.

## Fresh server

Put the Django project on the instance yourself, then run the kit as `ubuntu`:

```bash
cd /path/to/linux-tools/django-deploy
chmod +x deploy.sh enable-https.sh fix-permissions.sh app-deploy.sh check_settings.py

./deploy.sh \
  --hostname app.example.com \
  --email you@example.com \
  --source-repo /home/ubuntu/github/myapp
```

`--email` is required unless you pass `--skip-https`. The script checks for it before changing Nginx or requesting a certificate.

The script will:

1. Install `git`, Python, `nginx`, `gettext`, Certbot, and build tools.
2. Use the local `--source-repo` tree as the live app.
3. Create `media/` and a `.env` if `.env` is missing, with `SECRET_KEY`, `DEBUG=False`, `ALLOWED_HOSTS`, and `CSRF_TRUSTED_ORIGINS`.
4. Install the virtualenv and stop unless the app reads those variables.
5. Install the Nginx site, then enable HTTPS. The `/static/` location is added only when `STATIC_ROOT` is set.
6. Install and enable the systemd Gunicorn service (`python3 -m gunicorn`, unix socket).
7. Allow `ubuntu` to restart the service and fix media/DB permissions without a password.
8. Migrate, collectstatic when `STATIC_ROOT` is set, and start Gunicorn.
9. Leave GitHub Actions alone unless you pass `--github-repo`.

## Useful flags

| Flag | Purpose |
|------|---------|
| `--extra-hostnames LIST` | Comma-separated extra server names |
| `--app-subdir DIR` | Directory that contains `manage.py` |
| `--service-name NAME` | systemd / Nginx site name |
| `--wsgi-module MODULE` | e.g. `config.wsgi:application` |
| `--skip-apt` | Skip package install |
| `--skip-app-install` | Skip pip, migrate, collectstatic, and restart |
| `--skip-https` | Leave TLS alone |
| `--email ADDRESS` | Let's Encrypt contact (or `CERTBOT_EMAIL`) |
| `--github-repo OWNER/REPO` | Enable GitHub Actions for this repository |
| `--runner-token TOKEN` | Register the self-hosted runner |
| `--runner-label LABEL` | Extra Actions label when one repo has two servers |

## Admin user

Create the first admin as `www-data` so the sqlite file is not re-owned by `ubuntu`:

```bash
sudo -u www-data /home/ubuntu/github/myapp/.venv/bin/python \
    /home/ubuntu/github/myapp/manage.py createsuperuser
```

## GitHub Actions

Pass `--github-repo` to turn Actions on. The script looks up the latest runner release itself. `--runner-token` comes from GitHub → **Settings** → **Actions** → **Runners** → **New self-hosted runner**. The token expires after about an hour. If you omit it, the script still writes the workflow and downloads the runner; re-run with the token to register.

```bash
./deploy.sh \
  --hostname app.example.com \
  --email you@example.com \
  --source-repo /home/ubuntu/github/myapp \
  --github-repo you/myapp \
  --runner-token TOKEN
```

The live tree must be a git clone that can fetch `origin/main`. Commit `.github/workflows/deploy.yml` if the script created it.

| Job | Where it runs | What it does |
|-----|---------------|--------------|
| `test` | `ubuntu-latest` | `check`, `migrate`, `test` |
| `deploy` | self-hosted runner on the server | `git fetch`, reset to `origin/main`, then `/usr/local/sbin/<service>-deploy` |

Keep `.env`, `.venv/`, `media/`, and `db.sqlite3` gitignored so the reset does not remove them.

A successful Actions run already migrated and restarted. Do not run the deploy helper again after that unless the Action failed.

## HTTPS

`deploy.sh` writes the HTTP Nginx template, then runs Certbot so HTTPS is re-applied. Existing certificates are reused. Pass `--email` on every HTTPS run. `enable-https.sh` can refresh a certificate without a full deploy.

If 443 is missing, confirm the security group allows inbound TCP 443, then re-run `deploy.sh` with `--email`.

## Re-run

Safe to repeat on the same local tree:

```bash
/usr/local/lib/django-deploy/deploy.sh \
  --hostname app.example.com \
  --email you@example.com \
  --source-repo /home/ubuntu/github/myapp
```

An existing `.env` is left alone. If you first bootstrapped with `--skip-https`, edit `CSRF_TRUSTED_ORIGINS` to `https://` after certificates are in place.

Later app updates on the same server:

```bash
/usr/local/sbin/<service>-deploy
```

That installs requirements, checks settings, migrates, collects static files when `STATIC_ROOT` is set, and restarts. It does not copy code.

## Troubleshooting

| Symptom | Check |
|---------|--------|
| 502 Bad Gateway | `sudo journalctl -u <service> -n 50` |
| CSS or JS 404 | `STATIC_ROOT` in settings, then the collected files in that directory |
| DisallowedHost | `ALLOWED_HOSTS` in the app `.env`, and that settings read it |
| CSRF failure on login | `CSRF_TRUSTED_ORIGINS` should list `https://` plus each hostname |
| Settings check failed | `settings.py` must read `SECRET_KEY`, `DEBUG`, `ALLOWED_HOSTS`, and `CSRF_TRUSTED_ORIGINS` |
| Deploy job queued forever | Runner offline: `sudo /home/ubuntu/actions-runner-<service>/svc.sh status` |
| Gunicorn `status=203/EXEC` | `.venv/bin` lost execute bits; re-run `deploy.sh` |
| Gunicorn `status=200/CHDIR` | `www-data` cannot enter the app directory. Home dirs are often `750`. Re-run `deploy.sh`, or `sudo chmod o+x` on each parent of the app path |
| Certificate failed | DNS must point at this instance; ports 80 and 443 must be open |
| `manage.py` not found | Pass `--app-subdir` |

Logs:

```bash
sudo journalctl -u <service> -f
sudo tail -f /var/log/nginx/error.log
```
