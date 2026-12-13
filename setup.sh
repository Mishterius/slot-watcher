#!/data/data/com.termux/files/usr/bin/bash
# Termin checker - installer for Termux (Android).
# Run with:  bash setup.sh      (safe to run again to update or change settings)
set -e
DIR="$HOME/termin"
DEFAULT_TOPIC="termin-allm7gggijzp76cm"

echo "=== Termin checker setup ==="
mkdir -p "$DIR"

# ---------- settings ----------
OLD_TOPIC=""; OLD_HC=""; OLD_EMAIL=""; OLD_TOKEN=""
if [ -f "$DIR/config.env" ]; then . "$DIR/config.env"; OLD_TOPIC="$NTFY_TOPIC"; OLD_HC="$HC_URL"; OLD_EMAIL="$EMAIL"; OLD_TOKEN="$NTFY_TOKEN"; fi
T_DEF="${OLD_TOPIC:-$DEFAULT_TOPIC}"
read -r -p "ntfy topic [press Enter for $T_DEF]: " IN_TOPIC
NTFY_TOPIC="${IN_TOPIC:-$T_DEF}"
read -r -p "Healthchecks ping URL (https://hc-ping.com/...) ${OLD_HC:+[Enter keeps current]}: " IN_HC
HC_URL="${IN_HC:-$OLD_HC}"
case "$HC_URL" in https://*) ;; *) echo "WARNING: no valid Healthchecks URL - the 'silent for an hour' alert will NOT work."; HC_URL="";; esac
read -r -p "E-mail for a copy of important alerts (optional) ${OLD_EMAIL:+[Enter keeps $OLD_EMAIL]}: " IN_EMAIL
EMAIL="${IN_EMAIL:-$OLD_EMAIL}"
NTFY_TOKEN=""
if [ -n "$EMAIL" ]; then
  read -r -p "ntfy.sh access token (tk_...) for e-mail copies ${OLD_TOKEN:+[Enter keeps current]}: " IN_TOKEN
  NTFY_TOKEN="${IN_TOKEN:-$OLD_TOKEN}"
  case "$NTFY_TOKEN" in tk_*) ;; *) echo "No token - e-mail copies are OFF (phone pushes still work)."; NTFY_TOKEN="";; esac
fi

# ---------- packages ----------
echo; echo ">>> Installing packages (takes a few minutes)..."
pkg update -y
apt-get -y -o Dpkg::Options::="--force-confnew" upgrade
pkg install -y python cronie
pip install --quiet --upgrade requests beautifulsoup4 tzdata

# ---------- log location (Documents folder, visible in the Files app) ----------
if [ ! -d "$HOME/storage/shared" ]; then
  echo; echo ">>> Android will now ask for storage access. Tap ALLOW."
  termux-setup-storage || true
  for i in $(seq 1 30); do [ -d "$HOME/storage/shared" ] && break; sleep 1; done
fi
if [ -d "$HOME/storage/shared" ]; then
  mkdir -p "$HOME/storage/shared/Documents"
  TERMIN_LOG="$HOME/storage/shared/Documents/termin_log.csv"
else
  echo "No storage access - log stays inside Termux at $DIR/log.csv"
  TERMIN_LOG="$DIR/log.csv"
fi

cat > "$DIR/config.env" <<CFG
NTFY_TOPIC="$NTFY_TOPIC"
HC_URL="$HC_URL"
EMAIL="$EMAIL"
NTFY_TOKEN="$NTFY_TOKEN"
TERMIN_LOG="$TERMIN_LOG"
CFG

# ---------- the checker ----------
cat > "$DIR/termin_checker.py" <<'PYEOF'
#!/usr/bin/env python3
"""
Checks the Ausländeramt Aachen booking site (RWTH - Außenstelle Super C,
"RWTH Studenten") for free appointments. Runs once per call, from cron in
Termux on an Android phone.

Safeguards against "quietly checking nothing":
  - "no appointments" only counts if the page is the no-slots page AND it
    confirms the right concern (RWTH Studenten) and location (Außenstelle RWTH);
    anything else is reported as a problem, never as "no Termin"
  - bookable slots on the page always win over any "no slots" wording
  - Healthchecks.io is pinged only after a check that really worked, so it
    alerts after 60 min of silence OR 60 min of failing checks
  - if an alert can't be delivered (ntfy down), Healthchecks is told "fail"
    at once and e-mails you directly; the alert is retried every run
  - daily canary (20:02): the same code checks appointment types that have
    hundreds of free slots; if it can't see them, you get an alert
  - daily summary (20:02, silent push + e-mail): how many checks ran, what they found

Usage:
    python termin_checker.py                # one normal check (cron)
    python termin_checker.py --test-free    # full live test: real fetch of a type
                                            # with free slots -> real "free" push
    python termin_checker.py --canary       # run the canary + summary now
    python termin_checker.py --test-notify  # just send a test push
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

# --- settings (normally set in ~/termin/config.env) -------------------------
NTFY_TOPIC = os.environ.get("NTFY_TOPIC", "CHANGE-ME-termin-aachen-x7k2q9")
HC_URL = os.environ.get("HC_URL", "").strip()          # Healthchecks.io ping URL
EMAIL = os.environ.get("EMAIL", "").strip()            # optional e-mail copy of alerts
NTFY_TOKEN = os.environ.get("NTFY_TOKEN", "").strip()  # ntfy.sh access token (needed for e-mail)
LOG_FILE = Path(os.environ.get("TERMIN_LOG") or Path(__file__).with_name("log.csv"))
REMIND_EVERY = timedelta(minutes=60)   # repeat the "slots free" push this often
DAILY_HOUR = 20                        # canary + summary at the first run after 20:00
TZ = ZoneInfo("Europe/Berlin")
# ----------------------------------------------------------------------------

BASE = "https://termine.staedteregion-aachen.de/auslaenderamt"
START_URL = f"{BASE}/"
SELECT_URL = f"{BASE}/select2?md=1"  # Ausländer- und Staatsangehörigkeitsbehörde

CONCERN_IDS = [341, 361, 373, 372, 353, 367, 383, 359, 342, 368, 345,
               344, 347, 350, 346, 338, 339, 354, 355, 362, 358]
TARGET = 344                                  # RWTH Studenten
TARGET_MUST_SHOW = ("RWTH Studenten", "Außenstelle RWTH")
# Canaries: types that normally have hundreds of free slots
# (341 Beratungs- und Antragsservice, 359 Integrationskurs).
CANARIES = [341, 359]

NO_SLOTS_MARKERS = ("Kein freier Termin verfügbar", "Keine Zeiten verfügbar")
HEADERS = {
    "User-Agent": ("Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 "
                   "(KHTML, like Gecko) Chrome/131.0 Mobile Safari/537.36"),
    "Accept-Language": "de-DE,de;q=0.9,en;q=0.8",
}
LOG_FIELDS = ["time", "status", "notified", "detail"]
CHECK_STATUSES = ("none", "free", "error", "unknown")   # rows from normal checks


# --- site -------------------------------------------------------------------
def location_url(concern: int) -> str:
    return (f"{BASE}/location?mdt=95&select_cnc=1&"
            + "&".join(f"cnc-{c}={1 if c == concern else 0}" for c in CONCERN_IDS))


def fetch_suggest_page(concern: int = TARGET) -> str:
    """Walk the booking flow like a browser and return the step-4 HTML."""
    s = requests.Session()
    s.headers.update(HEADERS)
    s.cookies.set("tvo_cookie_accept", "0", domain="termine.staedteregion-aachen.de")
    s.get(START_URL, timeout=30).raise_for_status()
    s.get(SELECT_URL, timeout=30).raise_for_status()
    url = location_url(concern)
    r = s.get(url, timeout=30, headers={"Referer": SELECT_URL})
    r.raise_for_status()

    # Read the location form instead of hard-coding it (survives ID changes).
    soup = BeautifulSoup(r.text, "html.parser")
    form = next((f for f in soup.find_all("form")
                 if f.find(attrs={"name": "select_location"})), None)
    if form is None:
        raise RuntimeError("location step not found (booking flow changed?)")
    data = {i["name"]: i.get("value", "") for i in form.find_all("input", type="hidden")
            if i.get("name")}
    data["select_location"] = "Weiter"

    r = s.post(url, data=data, timeout=30, headers={"Referer": url})
    r.raise_for_status()
    return r.text


def analyse(html: str, must_show: tuple = TARGET_MUST_SHOW) -> tuple[str, str]:
    """Returns (status, detail); status is 'none', 'free' or 'unknown'."""
    soup = BeautifulSoup(html, "html.parser")
    text = soup.get_text(" ", strip=True)

    # 1) Bookable slots win over everything else.
    slots = soup.select("form.suggestion_form, button.suggest_btn")
    days = [h.get_text(" ", strip=True) for h in soup.select("#sugg_accordion h3")]
    if slots or days or soup.find(id="cal-reservation"):
        detail = f"{len(slots)} slots" + (f" - first: {', '.join(days[:3])}" if days else "")
        return "free", detail

    # 2) "No slots" only counts for the right concern and location.
    if any(m in text for m in NO_SLOTS_MARKERS):
        box = soup.find(id="infobox_content")
        box_text = box.get_text(" ", strip=True) if box else text
        missing = [m for m in must_show if m not in box_text]
        if missing:
            return "unknown", f"no-slots page, but for the wrong selection (missing: {', '.join(missing)})"
        return "none", "Kein freier Termin"

    # 3) A step-4 page we don't recognise: treat as a possible slot (false
    #    alarm is better than a missed slot).
    if "Schritt 4" in text:
        return "free", "unrecognised step-4 page - check the site manually"

    return "unknown", (soup.title.get_text(strip=True) if soup.title else text[:150]) or "empty page"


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


def check_rows(rows: list[dict]) -> list[dict]:
    return [r for r in rows if r.get("status") in CHECK_STATUSES]


def problem_already_reported(rows: list[dict]) -> bool:
    """True if a push for the current error/unknown streak was delivered."""
    for r in reversed(check_rows(rows)):
        if r["status"] not in ("error", "unknown"):
            return False
        if r["notified"] == "yes":
            return True
    return False


def last_free_push(rows: list[dict]) -> datetime | None:
    for r in reversed(check_rows(rows)):
        if r["status"] != "free":
            return None          # slots disappeared since; next hit is new
        if r["notified"] == "yes":
            return datetime.fromisoformat(r["time"])
    return None


# --- notify -----------------------------------------------------------------
def notify(title: str, message: str, priority: str = "high", tags: str = "calendar",
           email: bool = False) -> bool:
    """Push to the phone. Returns True if the PUSH worked. The optional e-mail
    copy is sent separately afterwards and can never make the push fail."""
    headers = {"Title": title.encode("utf-8"), "Priority": priority,
               "Click": START_URL, "Tags": tags}
    ok = False
    try:
        r = requests.post(f"https://ntfy.sh/{NTFY_TOPIC}", data=message.encode("utf-8"),
                          headers=headers, timeout=15)
        r.raise_for_status()
        ok = True
    except requests.RequestException as e:
        print(f"Notification failed: {e}", file=sys.stderr)

    if email and EMAIL and NTFY_TOKEN:
        # ntfy.sh only sends e-mail for logged-in users with a verified address.
        # Sent to a separate topic so the phone doesn't get the alert twice.
        try:
            r = requests.post(f"https://ntfy.sh/{NTFY_TOPIC}-mail",
                              data=message.encode("utf-8"),
                              headers={**headers, "Email": EMAIL,
                                       "Authorization": f"Bearer {NTFY_TOKEN}"},
                              timeout=15)
            r.raise_for_status()
        except requests.RequestException as e:
            print(f"E-mail copy failed (push unaffected): {e}", file=sys.stderr)
    return ok


def safe_check(concern: int, must_show: tuple) -> tuple[str, str]:
    try:
        return analyse(fetch_suggest_page(concern), must_show)
    except Exception as e:  # network error, HTTP error, parsing crash ...
        traceback.print_exc()
        return "error", f"{type(e).__name__}: {e}"[:300]


# --- daily canary + summary -------------------------------------------------
def canary_and_summary(now: datetime) -> bool:
    """Returns False if a push that had to go out could not be delivered."""
    results = []
    ok = False
    for c in CANARIES:
        st, det = safe_check(c, must_show=())
        results.append(f"type {c}: {st} ({det})")
        if st == "free":
            ok = True
            break

    if not ok:
        notified = notify(
            "Termin checker: CANARY FAILED",
            "The checker could not see free slots even for appointment types that "
            "normally have hundreds. It may be blind - check the booking site "
            "yourself and tell Claude.\n" + "\n".join(results),
            "high", "rotating_light", email=True)
    else:
        notified = False
    delivered = ok or notified
    append_log({"time": now.isoformat(timespec="seconds"),
                "status": "canary_ok" if ok else "canary_fail",
                "notified": "yes" if notified else "no", "detail": " | ".join(results)})

    # Summary of the last 24 h (silent push).
    since = now - timedelta(hours=24)
    recent = [r for r in check_rows(read_log())
              if datetime.fromisoformat(r["time"]) >= since]
    counts = {s: sum(r["status"] == s for r in recent) for s in CHECK_STATUSES}
    expected = 96
    lines = [f"Checks in the last 24 h: {len(recent)} of {expected} expected",
             ", ".join(f"{k}: {v}" for k, v in counts.items() if v),
             f"Canary: {'OK - slot detection works' if ok else 'FAILED'}"]
    if len(recent) < expected - 6:
        lines.append("WARNING: checks are missing - the phone may be pausing Termux.")
    report_sent = notify("Termin checker: daily report", "\n".join(lines),
                         "default" if (not ok or len(recent) < expected - 6) else "min",
                         "clipboard", email=True)
    return delivered and report_sent


# --- main -------------------------------------------------------------------
def run(force_daily: bool = False) -> int:
    rows = read_log()
    checks = check_rows(rows)
    prev = checks[-1]["status"] if checks else None
    now = datetime.now(TZ)

    status, detail = safe_check(TARGET, TARGET_MUST_SHOW)

    notified = False
    should_push = False
    if status == "free":
        last = last_free_push(rows)
        if last is None or now - last >= REMIND_EVERY - timedelta(minutes=2):
            should_push = True
            notified = notify("Freier Termin: Ausländeramt RWTH",
                              f"Appointments available: {detail}\nTap to open the booking site.",
                              "urgent", "calendar,rotating_light", email=last is None)
    elif status in ("error", "unknown"):
        if not problem_already_reported(rows):        # once per outage, retried until sent
            should_push = True
            what = ("The page looks different, the site may have changed"
                    if status == "unknown" else "The check failed")
            notified = notify("Termin checker: problem", f"{what}: {detail}",
                              "high", "warning", email=True)
    elif prev in ("error", "unknown"):                # recovered
        notified = notify("Termin checker: working again",
                          "Checks are running normally again.", "low", "white_check_mark")

    append_log({"time": now.isoformat(timespec="seconds"), "status": status,
                "notified": "yes" if notified else "no", "detail": detail})
    print(f"{now:%Y-%m-%d %H:%M} status={status} notified={notified} ({detail})")

    delivery_failed = should_push and not notified

    if force_daily or (now.hour == DAILY_HOUR and now.minute < 15):
        if not canary_and_summary(now):
            delivery_failed = True

    # Healthchecks (independent of ntfy):
    #  - an alert that had to go out could NOT be delivered -> report "fail" now,
    #    Healthchecks e-mails you immediately from its own servers
    #  - check really worked and nothing failed -> normal "I'm alive" ping
    #  - check failed -> no ping; 60 min of that -> Healthchecks alerts you
    if HC_URL:
        try:
            if delivery_failed:
                requests.post(f"{HC_URL}/fail", timeout=10,
                              data=f"ALERT COULD NOT BE DELIVERED (ntfy down?). "
                                   f"Check status: {status} - {detail}"[:1000].encode("utf-8"))
            elif status in ("none", "free"):
                requests.get(HC_URL, timeout=10)
        except requests.RequestException as e:
            print(f"Healthchecks ping failed: {e}", file=sys.stderr)

    return 1 if delivery_failed else 0


def test_free() -> int:
    """End-to-end test on the live site with a type that has free slots."""
    for c in CANARIES:
        st, det = safe_check(c, must_show=())
        print(f"type {c}: {st} ({det})")
        if st == "free":
            ok = notify("TEST: Freier Termin detected",
                        f"End-to-end test passed: the checker fetched the live site and "
                        f"recognised free slots for a test type ({det}). Real alerts look like this.",
                        "urgent", "calendar,rotating_light", email=True)
            print("Test push sent." if ok else "Test push FAILED.")
            return 0 if ok else 1
    print("TEST FAILED: no free slots detected for the test types.")
    notify("TEST FAILED", "The checker could not detect free slots for the test types.",
           "high", "warning")
    return 1


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--test-notify", action="store_true", help="send a test push and exit")
    ap.add_argument("--test-free", action="store_true", help="end-to-end free-slot test")
    ap.add_argument("--canary", action="store_true", help="run check + canary + summary now")
    args = ap.parse_args()
    if args.test_notify:
        sys.exit(0 if notify("Termin checker test", "If you see this, notifications work.",
                             "default") else 1)
    if args.test_free:
        sys.exit(test_free())
    sys.exit(run(force_daily=args.canary))


if __name__ == "__main__":
    main()
PYEOF

cat > "$DIR/run.sh" <<'RUN'
#!/data/data/com.termux/files/usr/bin/bash
cd "$HOME/termin" || exit 1
set -a; . ./config.env; set +a
if [ $# -gt 0 ]; then python termin_checker.py "$@"; exit $?; fi   # manual tests: show output
python termin_checker.py >> run.log 2>&1
# keep run.log small
tail -n 2000 run.log > run.log.tmp && mv run.log.tmp run.log
RUN
chmod +x "$DIR/run.sh"

# ---------- schedule: 2, 17, 32, 47 minutes past every hour ----------
{ crontab -l 2>/dev/null | grep -v 'termin/run.sh' || true; echo "2,17,32,47 * * * * $DIR/run.sh"; } | crontab -

# ---------- start on boot (needs the Termux:Boot app) ----------
mkdir -p "$HOME/.termux/boot"
cat > "$HOME/.termux/boot/start-termin" <<'BOOT'
#!/data/data/com.termux/files/usr/bin/sh
termux-wake-lock
pgrep -x crond >/dev/null || crond
BOOT
chmod +x "$HOME/.termux/boot/start-termin"

# ---------- start now ----------
termux-wake-lock
pkill -x crond 2>/dev/null || true
crond

# ---------- test ----------
echo; echo ">>> Sending a test notification..."
curl -s -o /dev/null -H "Title: Termin checker installed" -H "Tags: white_check_mark" \
  -d "Setup finished on your phone. You'll only hear from me when something happens." \
  "https://ntfy.sh/$NTFY_TOPIC" && echo "Sent - check your phone."
echo; echo ">>> Running one check now..."
"$DIR/run.sh"
tail -n 1 "$DIR/run.log"

echo
echo "=========================================="
echo " DONE. Checks run at :02 :17 :32 :47."
echo " Log: Documents/termin_log.csv (Files app)"
echo " Is it scheduled?  ->  crontab -l"
echo " Run one check now ->  ~/termin/run.sh"
echo "=========================================="
