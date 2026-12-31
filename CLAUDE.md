# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`linux-tools` is a personal collection of independent, single-purpose utilities — not a
cohesive application. There is no build system, package manifest, test suite, or shared
library; each file stands alone and is meant to be copied or run directly. Treat each
top-level directory as its own unrelated mini-tool.

## Layout

- `jenkins/install.sh` — installs Jenkins LTS on Debian/Ubuntu (adds the apt keyring/repo, installs `default-jre` + `jenkins`).
- `run-apt/install.sh` — writes a `run-apt.sh` helper into `$HOME/.local/bin` that runs `apt-get update && apt-get upgrade -y`. **Must be sourced, not executed** (`. ./install.sh`), because it re-sources `~/.profile` to pick up the new PATH entry.
- `python/randgen.py` — standalone CLI random-string generator. Run: `python3 python/randgen.py -l <length> -c <chars>`. `-c` is a flag-string where `1`=digits, `A`=uppercase, `a`=lowercase, `;`=symbols (default `1Aa`).
- `python/django/myutils.py` — a snippet library of Django/Python helpers (HTML tag stripping, month-boundary dates, currency/percent formatting, JSON). Depends on `django`; intended to be dropped into a Django project, not run on its own.
- `django-deploy/` — generic Ubuntu bootstrap for a Django site already on the server: `deploy.sh` installs apt packages, Nginx, Gunicorn, and Let's Encrypt. GitHub Actions is optional via `--github-repo`. See `django-deploy/README.md`.

## Working here

- Shell scripts target Debian/Ubuntu with `apt`/`sudo`; there is nothing to lint or compile.
- `python/randgen.py` has a latent bug: `main()` calls `sys.exit(1)` but never imports `sys`. Fix imports before relying on its error path.
