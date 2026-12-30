#!/usr/bin/env python3
"""
Interactive Nginx Access Log Query Tool

Allows filtering by date range, IP address, HTTP method, requested path/URL, and status.
Shows: timestamp | IP | method | path | status
"""

import os
import re
import gzip
import sys
from datetime import datetime
from pathlib import Path

# Default log directory
LOG_DIR = "/var/log/nginx"
LOG_PATTERN = "access.log*"
OUTPUT_DIR = Path("nginx_log_results")

# Regex for standard Nginx combined log format
# Example: 1.2.3.4 - - [17/Dec/2026:14:22:01 +0800] "GET /path/to/file HTTP/1.1" 200 1234 "-" "Mozilla/..."
LOG_RE = re.compile(
    r'^(?P<ip>\S+) \S+ \S+ \[(?P<timestamp>[^\]]+)\] '
    r'"(?P<method>\S+) (?P<path>\S+) \S+" (?P<status>\d+)'
)

def parse_timestamp(ts_str: str) -> datetime | None:
    """Parse Nginx timestamp like '17/Dec/2026:14:22:01 +0800'"""
    try:
        # Remove timezone for simple parsing
        ts_clean = ts_str.split()[0]
        return datetime.strptime(ts_clean, "%d/%b/%Y:%H:%M:%S")
    except Exception:
        return None

def load_logs(log_dir: str = LOG_DIR) -> list[dict]:
    """Load and parse all access.log* files (plain and .gz)"""
    entries = []
    log_path = Path(log_dir)

    if not log_path.exists():
        print(f"Error: Log directory not found: {log_dir}")
        return entries

    # Collect matching files, sorted so newest are last
    files = sorted(log_path.glob(LOG_PATTERN))

    if not files:
        print(f"No log files matching '{LOG_PATTERN}' in {log_dir}")
        return entries

    print(f"Loading logs from {len(files)} file(s)...")

    for fpath in files:
        opener = gzip.open if fpath.suffix == ".gz" else open
        mode = "rt" if fpath.suffix == ".gz" else "r"

        try:
            with opener(fpath, mode, encoding="utf-8", errors="ignore") as f:
                for line in f:
                    m = LOG_RE.match(line.strip())
                    if not m:
                        continue
                    ts = parse_timestamp(m.group("timestamp"))
                    if not ts:
                        continue
                    entries.append({
                        "ip": m.group("ip"),
                        "timestamp": ts,
                        "timestamp_str": m.group("timestamp"),
                        "method": m.group("method"),
                        "path": m.group("path"),
                        "status": m.group("status"),
                    })
        except Exception as e:
            print(f"Warning: Could not read {fpath.name}: {e}")

    print(f"Loaded {len(entries):,} log entries.\n")
    return entries

def prompt_date(label: str) -> datetime | None:
    """Prompt for a date in YYYY-MM-DD or DD/Mon/YYYY format"""
    while True:
        raw = input(f"{label} (YYYY-MM-DD or DD/Mon/YYYY, empty to skip): ").strip()
        if not raw:
            return None
        for fmt in ("%Y-%m-%d", "%d/%b/%Y", "%d/%m/%Y"):
            try:
                return datetime.strptime(raw, fmt)
            except ValueError:
                continue
        print("Invalid date format. Try again.")

def query_interactive(entries: list[dict]):
    """Interactive query loop"""
    if not entries:
        print("No log entries loaded.")
        return

    print("=" * 60)
    print("Interactive Nginx Log Query")
    print("Filters: date range, IP (exact or partial), method, path contains, status")
    print("Type 'q' at any prompt to quit.")
    print("=" * 60)

    while True:
        print()
        start = prompt_date("Start date")
        if start is None and input("No start date — continue? [y/N]: ").lower() != "y":
            continue
        end = prompt_date("End date (inclusive)")

        ip_filter = input("IP address (partial match OK, empty for all): ").strip()
        method_filter = input("Method (e.g. GET, POST, empty for all): ").strip().upper()
        path_filter = input("Path contains (empty for all): ").strip().lower()
        status_filter = input("Status code (e.g. 200, 404, empty for all): ").strip()

        # Apply filters
        results = []
        for e in entries:
            # Date range
            if start and e["timestamp"] < start:
                continue
            if end and e["timestamp"].date() > end.date():
                continue
            # IP
            if ip_filter and ip_filter not in e["ip"]:
                continue
            # Method
            if method_filter and e["method"].upper() != method_filter:
                continue
            # Path
            if path_filter and path_filter not in e["path"].lower():
                continue
            # Status
            if status_filter and e["status"] != status_filter:
                continue
            results.append(e)

        print(f"\nFound {len(results):,} matching entries.")
        if not results:
            continue

        # Sort by timestamp
        results.sort(key=lambda x: x["timestamp"])

        # Display options
        show = input("Show all results? [y/N] or enter a number to limit: ").strip().lower()
        limit = None
        if show == "y":
            limit = len(results)
        elif show.isdigit():
            limit = int(show)

        if limit is None:
            continue

        print()
        print(f"{'Timestamp':<25} {'IP':<20} {'Method':<7} {'Status':<6} Path")
        print("-" * 100)

        for e in results[:limit]:
            print(f"{e['timestamp_str']:<25} {e['ip']:<20} {e['method']:<7} {e['status']:<6} {e['path']}")

        if limit < len(results):
            print(f"\n... showing {limit} of {len(results)} results")

        # Optional export
        export = input("\nExport full results to file? [y/N]: ").strip().lower()
        if export == "y":
            default_name = f"results_{datetime.now().strftime('%Y%m%d_%H%M%S')}.txt"
            filename = Path(input(f"Filename [{default_name}]: ").strip() or default_name).name
            OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
            outfile = OUTPUT_DIR / filename
            with open(outfile, "w") as f:
                f.write(f"{'Timestamp':<25} {'IP':<20} {'Method':<7} {'Status':<6} Path\n")
                for e in results:
                    f.write(f"{e['timestamp_str']:<25} {e['ip']:<20} {e['method']:<7} {e['status']:<6} {e['path']}\n")
            print(f"Saved {len(results)} entries to {outfile}")

        again = input("\nRun another query? [Y/n]: ").strip().lower()
        if again == "n":
            break

def main():
    print("Nginx Interactive Log Query Tool")
    print("-" * 40)

    # Allow overriding log directory via argument
    log_dir = sys.argv[1] if len(sys.argv) > 1 else LOG_DIR
    print(f"Using log directory: {log_dir}")

    entries = load_logs(log_dir)
    if not entries:
        print("No usable log entries found. Check permissions (try sudo) or path.")
        sys.exit(1)

    try:
        query_interactive(entries)
    except KeyboardInterrupt:
        print("\n\nExiting.")

    print("Done.")

if __name__ == "__main__":
    main()

