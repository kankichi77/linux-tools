#!/usr/bin/env python3
"""Stop unless this Django app reads the production environment.

The deploy scripts load .env, then run this with the app virtualenv.
Required environment: SECRET_KEY, DEBUG, ALLOWED_HOSTS, CSRF_TRUSTED_ORIGINS.
Required settings: values that match that environment.
STATIC_ROOT is optional. If it is unset, the deploy skips collectstatic and the
Nginx static location.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path


def fail(message: str) -> None:
    print(f"Error: {message}", file=sys.stderr)
    raise SystemExit(1)


def env_list(name: str) -> list[str]:
    raw = os.environ.get(name, "")
    return [item.strip() for item in raw.split(",") if item.strip()]


def main() -> None:
    app_dir = Path(os.environ.get("APP_DIR", "")).resolve()
    if not app_dir.is_dir():
        fail("APP_DIR is not a directory.")

    settings_module = os.environ.get("DJANGO_SETTINGS_MODULE", "").strip()
    if not settings_module:
        fail("DJANGO_SETTINGS_MODULE is not set.")

    missing = [
        name
        for name in ("SECRET_KEY", "DEBUG", "ALLOWED_HOSTS", "CSRF_TRUSTED_ORIGINS")
        if not os.environ.get(name)
    ]
    if missing:
        fail("missing environment variables: " + ", ".join(missing))

    sys.path.insert(0, str(app_dir))
    os.environ.setdefault("DJANGO_SETTINGS_MODULE", settings_module)

    import django
    from django.conf import settings

    django.setup()

    if settings.SECRET_KEY != os.environ["SECRET_KEY"]:
        fail("settings.SECRET_KEY does not match SECRET_KEY from the environment.")

    debug_raw = os.environ["DEBUG"].strip().lower()
    if debug_raw not in {"0", "false", "no", "off"}:
        fail("DEBUG in the environment must be false for this deploy.")
    if settings.DEBUG:
        fail("settings.DEBUG is still true. Read DEBUG from the environment and turn it off.")

    expected_hosts = env_list("ALLOWED_HOSTS")
    actual_hosts = list(settings.ALLOWED_HOSTS)
    missing_hosts = [
        host
        for host in expected_hosts
        if host not in actual_hosts and "*" not in actual_hosts
    ]
    if missing_hosts:
        fail(
            "settings.ALLOWED_HOSTS does not include: " + ", ".join(missing_hosts)
        )

    expected_origins = env_list("CSRF_TRUSTED_ORIGINS")
    actual_origins = list(getattr(settings, "CSRF_TRUSTED_ORIGINS", []))
    missing_origins = [
        origin for origin in expected_origins if origin not in actual_origins
    ]
    if missing_origins:
        fail(
            "settings.CSRF_TRUSTED_ORIGINS does not include: "
            + ", ".join(missing_origins)
        )

    static_root = getattr(settings, "STATIC_ROOT", None)
    if static_root:
        static_path = Path(static_root)
        if not static_path.is_absolute():
            static_path = (app_dir / static_path).resolve()
        else:
            static_path = static_path.resolve()
    else:
        static_path = ""
        print(
            "Warning: STATIC_ROOT is not set. Skipping collectstatic and the Nginx static location.",
            file=sys.stderr,
        )

    media_root = getattr(settings, "MEDIA_ROOT", None)
    if media_root:
        media_path = Path(media_root)
        if not media_path.is_absolute():
            media_path = (app_dir / media_path).resolve()
        else:
            media_path = media_path.resolve()
    else:
        media_path = (app_dir / "media").resolve()

    print(f"STATIC_ROOT={static_path}")
    print(f"MEDIA_ROOT={media_path}")


if __name__ == "__main__":
    main()
