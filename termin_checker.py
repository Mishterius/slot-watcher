#!/usr/bin/env python3
"""
Checks the Ausländeramt Aachen booking site (RWTH - Außenstelle Super C,
"RWTH Studenten") for free appointments.

Designed to run once per call (GitHub Actions, triggered by cron-job.org):
  - appends one line per run to log.csv (the workflow commits it to the repo)
  - push to your phone via ntfy.sh when slots appear (then hourly while
    they stay available)
  - push when the check starts failing, and again when it recovers
  - no push for uneventful runs

Usage:
    python termin_checker.py                # one check
    python termin_checker.py --test-notify  # send a test push
"""

import argparse
import csv
import os
import sys
import traceback
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

import requests
from bs4 import BeautifulSoup

# --- settings ---------------------------------------------------------------
NTFY_TOPIC = os.environ.get("NTFY_TOPIC", "CHANGE-ME-termin-aachen-x7k2q9")
REMIND_EVERY = timedelta(minutes=60)   # repeat the "slots free" push this often
LOG_FILE = Path(__file__).with_name("log.csv")
TZ = ZoneInfo("Europe/Berlin")
# ----------------------------------------------------------------------------

BASE = "https://termine.staedteregion-aachen.de/auslaenderamt"
START_URL = f"{BASE}/"
SELECT_URL = f"{BASE}/select2?md=1"  # Ausländer- und Staatsangehörigkeitsbehörde

# One "RWTH Studenten" (cnc-344=1), every other concern 0.
CONCERN_IDS = [341, 361, 373, 372, 353, 367, 383, 359, 342, 368, 345,
               344, 347, 350, 346, 338, 339, 354, 355, 362, 358]
RWTH_STUDENTEN = 344
LOCATION_URL = (
    f"{BASE}/location?mdt=95&select_cnc=1&"
    + "&".join(f"cnc-{c}={1 if c == RWTH_STUDENTEN else 0}" for c in CONCERN_IDS)
)
LOCATION_FORM = {  # location "Außenstelle RWTH, Templergraben 57"
    "loc": "50",
    "gps_lat": "50.77858",
    "gps_long": "6.07867",
    "select_location": "Weiter",
}

NO_SLOTS_MARKERS = ("Kein freier Termin verfügbar", "Keine Zeiten verfügbar")
HEADERS = {
    "User-Agent": ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                   "AppleWebKit/537.36 (KHTML, like Gecko) "
                   "Chrome/131.0 Safari/537.36"),
    "Accept-Language": "de-DE,de;q=0.9,en;q=0.8",
}
LOG_FIELDS = ["time", "status", "notified", "detail"]


# --- site -------------------------------------------------------------------
def fetch_suggest_page() -> str:
    """Walk the booking flow like a browser and return the step-4 HTML."""
    s = requests.Session()
    s.headers.update(HEADERS)
    s.cookies.set("tvo_cookie_accept", "0", domain="termine.staedteregion-aachen.de")
    s.get(START_URL, timeout=30).raise_for_status()
    s.get(SELECT_URL, timeout=30).raise_for_status()
    s.get(LOCATION_URL, timeout=30, headers={"Referer": SELECT_URL}).raise_for_status()
    r = s.post(LOCATION_URL, data=LOCATION_FORM, timeout=30,
               headers={"Referer": LOCATION_URL})
    r.raise_for_status()
    return r.text


def analyse(html: str) -> tuple[str, str]:
    """Returns (status, detail); status is 'none', 'free' or 'unknown'."""
    soup = BeautifulSoup(html, "html.parser")
    text = soup.get_text(" ", strip=True)

    if any(m in text for m in NO_SLOTS_MARKERS):
        return "none", "Kein freier Termin"

    # Broad on purpose: a false alarm is better than a missed slot.
    if soup.find(id="sugg_accordion") or "Schritt 4" in text:
        days = [h.get_text(" ", strip=True)
                for h in soup.select("#sugg_accordion h3, #sugg_accordion .ui-accordion-header")]
        return "free", "; ".join(days[:5]) if days else "slots shown (days not parsed)"

    return "unknown", (soup.title.get_text(strip=True) if soup.title else text[:150])


# --- log --------------------------------------------------------------------
def read_log() -> list[dict]:
    if not LOG_FILE.exists():
        return []
    with LOG_FILE.open(newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def append_log(row: dict) -> None:
    new = not LOG_FILE.exists()
    with LOG_FILE.open("a", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=LOG_FIELDS)
        if new:
            w.writeheader()
        w.writerow(row)


def last_free_push(rows: list[dict]) -> datetime | None:
    for r in reversed(rows):
        if r["status"] != "free":
            return None          # slots disappeared since; next hit is new
        if r["notified"] == "yes":
            return datetime.fromisoformat(r["time"])
    return None


# --- notify -----------------------------------------------------------------
def notify(title: str, message: str, priority: str = "high", tags: str = "calendar") -> bool:
    try:
        r = requests.post(
            f"https://ntfy.sh/{NTFY_TOPIC}",
            data=message.encode("utf-8"),
            headers={"Title": title.encode("utf-8"), "Priority": priority,
                     "Click": START_URL, "Tags": tags},
            timeout=15,
        )
        r.raise_for_status()
        return True
    except requests.RequestException as e:
        print(f"Notification failed: {e}", file=sys.stderr)
        return False


# --- main -------------------------------------------------------------------
def run() -> int:
    rows = read_log()
    prev = rows[-1]["status"] if rows else None
    now = datetime.now(TZ)

    try:
        status, detail = analyse(fetch_suggest_page())
    except Exception as e:  # network error, HTTP error, parsing crash ...
        status, detail = "error", f"{type(e).__name__}: {e}"[:300]
        traceback.print_exc()

    notified = False
    should_push = False
    if status == "free":
        last = last_free_push(rows)
        if last is None or now - last >= REMIND_EVERY - timedelta(minutes=2):
            should_push = True
            notified = notify("Freier Termin: Ausländeramt RWTH",
                              f"Appointments available: {detail}\nTap to open the booking site.")
    elif status in ("error", "unknown"):
        if prev not in ("error", "unknown"):          # only on the first failure
            should_push = True
            what = ("The page looks different, the site may have changed"
                    if status == "unknown" else "The check failed")
            notified = notify("Termin checker: problem", f"{what}: {detail}",
                              "default", "warning")
    elif prev in ("error", "unknown"):                # recovered
        notified = notify("Termin checker: working again",
                          "Checks are running normally again.", "low", "white_check_mark")

    append_log({"time": now.isoformat(timespec="seconds"), "status": status,
                "notified": "yes" if notified else "no", "detail": detail})
    print(f"{now:%Y-%m-%d %H:%M} status={status} notified={notified} ({detail})")

    # A failed check is handled (logged + pushed), so exit 0 and let the
    # workflow save the log. Non-zero only if we couldn't push a needed alert.
    return 1 if should_push and not notified else 0


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--test-notify", action="store_true", help="send a test push and exit")
    args = ap.parse_args()
    if args.test_notify:
        ok = notify("Termin checker test", "If you see this, notifications work.", "default")
        sys.exit(0 if ok else 1)
    sys.exit(run())


if __name__ == "__main__":
    main()
