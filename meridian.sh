#!/usr/bin/env bash
# Meridian | Author: Teo Espero
# Run: bash meridian.sh
# First launch installs missing dependencies and enables feeds and notifications.
# Revision history
# v1.6.6 (2026-12-04) Show calendar-feed refresh progress and failures in the interface.
# v1.6.5 (2026-12-04) Accept bracketed paste in the calendar feed URL dialog.
# v1.6.4 (2026-12-04) Add weekday selection to daily and weekly recurrence.
# v1.6.3 (2026-12-04) Let arrow keys select entries when the agenda/details panel is focused.
# v1.6.2 (2026-12-04) Start calendar weeks on Sunday.
# v1.6.1 (2026-12-04) Use one teal shade throughout the framed header.
# v1.6.0 (2026-12-04) Add planning tools, entry actions, Gmail drafts, and encrypted backup.
# v1.5.4 (2026-12-04) Enlarge the framed console header.
# v1.5.3 (2026-12-04) Enlarge the calendar and stack the feed and details panels.
# v1.5.2 (2026-12-04) Add an inset header, equal-size main panels, and Tab navigation.
# v1.5.1 (2026-12-04) Add entry grids, equal scrolling day cells, and padding around the main panels.
# v1.5.0 (2026-12-04) Add a unified entry form and refine the console background and grid.
# v1.4.5 (2026-12-04) Expand calendar and grids to 98 percent of the usable terminal area.
# v1.4.4 (2026-12-04) Scale calendar and grid panels to 90 percent of the terminal.
# v1.4.3 (2026-12-04) Center the console panels and restyle the background and bars.
# v1.4.2 (2026-12-04) Display search results in a five-column grid.
# v1.4.1 (2026-12-04) Add a single setup dialog for Outlook and Canvas calendar feeds.
# v1.4.0 (2026-12-04) Add teal header and footer, entry tags, and calendar search.
# v1.3.1 (2026-12-04) Accept month-day-year dates and AM/PM times.
# v1.3.0 (2026-12-04) Bordered calendar cells, recurring entries, and responsive startup.
# v1.2.0 (2026-12-04) Store calendar data in encrypted CSV files.
# v1.1.0 (2026-12-04) Encrypt local calendar data and require a password to open it.
# v1.0.1 (2026-12-04) Install missing dependencies on first launch.
# v1.0.0 (2026-12-04) Initial release: calendar, tasks, feeds and desktop alerts.
set -eu
export MERIDIAN_SCRIPT
MERIDIAN_SCRIPT=$(realpath -- "${BASH_SOURCE[0]}")
if ! command -v python3 >/dev/null 2>&1; then
    case "${1:-calendar}" in
        calendar|setup)
            if ! command -v apt-get >/dev/null 2>&1; then
                echo "Meridian requires Python 3. Install it with your package manager." >&2
                exit 1
            fi
            meridian_apt=(apt-get)
            if (( EUID != 0 )); then
                meridian_apt=(sudo apt-get)
            fi
            echo "Meridian is installing Python 3."
            "${meridian_apt[@]}" update
            "${meridian_apt[@]}" install -y python3
            ;;
        *)
            echo "Meridian requires Python 3. Run bash meridian.sh setup." >&2
            exit 1
            ;;
    esac
fi
exec "${MERIDIAN_PYTHON:-python3}" /dev/fd/3 "$@" 3<<'PY'
import argparse
import calendar
import curses as c
import csv
import fcntl
import hashlib
from getpass import getpass
from importlib.util import find_spec
import hmac
import io
import json
import locale
import os
import re
from pathlib import Path
import shutil
import tempfile
import subprocess
import sys
import time
import traceback
import textwrap
from copy import deepcopy
import zipfile
from contextlib import closing, contextmanager
from html import escape
from datetime import date, datetime, time as clock, timedelta
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, build_opener
from zoneinfo import ZoneInfo

VERSION = "1.6.6"
ROOT = Path(os.environ.get("XDG_DATA_HOME", Path.home()/".local/share")) / "meridian"
SETUP_VERSION = ROOT/"setup-version"
LEGACY_DATABASE = ROOT/"calendar.sqlite3"
VAULT = ROOT/"calendar.csv.enc"
SALT = ROOT/"password.salt"
SQLITE_HEADER = b"SQLite format 3\x00"
DAY = timedelta(days=1)
REPEATS = ("Does not repeat", "Daily", "Weekly", "Every two weeks", "Monthly", "Annual")
PRIORITIES = ("Low", "Normal", "High", "Urgent")
OFFSETS = ((86400, "1 day"), (7200, "2 hours"), (600, "10 minutes"))
WEEKDAYS = ("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat")
REPEAT_DAYS = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")


def initialize_storage():
    os.umask(0o077)
    ROOT.mkdir(parents=True, exist_ok=True)


def write_private(path, content):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def runtime_key_path():
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"))
    if not runtime.is_dir():
        return None
    settings = runtime.stat()
    if settings.st_uid != os.getuid() or settings.st_mode & 0o077:
        return None
    profile = hashlib.sha256(os.fsencode(ROOT.resolve())).hexdigest()[:20]
    return runtime/f"meridian-{profile}.key"


def cached_key():
    path = runtime_key_path()
    if path is None:
        return None
    try:
        data = path.read_bytes()
    except FileNotFoundError:
        return None
    return data if len(data) == 32 else None


SCHEMAS = {
    "items": ("id", "feed", "kind", "title", "start", "finish", "all_day",
              "priority", "notes", "done", "created", "series", "repeat", "repeat_end", "tags",
              "reminders", "checklist", "exception", "original_start", "repeat_days"),
    "feeds": ("id", "name", "url", "checked", "status"),
    "sent": ("id", "start", "seconds"),
}
INTEGER_FIELDS = {"feed", "start", "finish", "all_day", "priority", "done",
                  "created", "checked", "seconds", "exception"}
ITEM_DEFAULTS = {"series": "", "repeat": "", "repeat_end": "", "tags": "",
                 "reminders": "", "checklist": "", "exception": 0, "original_start": "",
                 "repeat_days": ""}
VAULT_HEADER = b"Meridian CSV 1\x00"
csv.field_size_limit(8_000_000)


class CalendarBusy(ValueError):
    pass


@contextmanager
def calendar_lock(name, timeout):
    with open(ROOT/f"{name}.lock", "a") as lock:
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise CalendarBusy(f"Calendar {name} is busy. Try again shortly.")
                time.sleep(0.04)
        yield


def vault_revision(metadata=None):
    info = VAULT.stat() if metadata is None else metadata
    return info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


class CsvStore:
    def __init__(self, key):
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
        self.cipher = AESGCM(hmac.digest(key, b"Meridian CSV vault v1", "sha256"))
        self.revision = self.snapshot = None

    def read(self):
        with VAULT.open("rb") as stream:
            revision = vault_revision(os.fstat(stream.fileno()))
            if revision == self.revision:
                return self.snapshot
            payload = stream.read()
        self.snapshot = self.decode(payload)
        self.revision = revision
        return self.snapshot

    def decode(self, payload):
        from cryptography.exceptions import InvalidTag

        start = len(VAULT_HEADER)
        if not payload.startswith(VAULT_HEADER) or len(payload) < start+28:
            raise ValueError("The calendar vault format is invalid.")
        try:
            contents = self.cipher.decrypt(payload[start:start+12], payload[start+12:], VAULT_HEADER)
            with zipfile.ZipFile(io.BytesIO(contents)) as archive:
                result = {}
                for name, columns in SCHEMAS.items():
                    with archive.open(f"{name}.csv") as binary:
                        reader = csv.DictReader(io.TextIOWrapper(binary, encoding="utf-8", newline=""))
                        fieldnames = reader.fieldnames
                        legacy_items = name == "items" and fieldnames in (
                            list(columns[:11]), list(columns[:14]), list(columns[:15]), list(columns[:19])
                        )
                        if not legacy_items and fieldnames != list(columns):
                            raise ValueError("The calendar CSV columns are invalid.")
                        rows = []
                        for row in reader:
                            if legacy_items:
                                row = {**ITEM_DEFAULTS,
                                       **{field: value for field, value in row.items() if value is not None}}
                            if name == "items" and row.get("repeat") == "Yearly":
                                row["repeat"] = "Annual"
                            for field in columns:
                                if field in INTEGER_FIELDS or (field == "id" and name == "feeds"):
                                    row[field] = None if field == "feed" and row[field] == "" else int(row[field])
                            rows.append(row)
                        result[name] = rows
                return result
        except (InvalidTag, zipfile.BadZipFile, KeyError) as error:
            raise ValueError("Wrong password or damaged calendar vault.") from error

    def save(self, data):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as archive:
            for name, columns in SCHEMAS.items():
                buffer = io.StringIO(newline="")
                writer = csv.DictWriter(buffer, fieldnames=columns)
                writer.writeheader()
                rows = ({**ITEM_DEFAULTS, **row} for row in data[name]) if name == "items" else data[name]
                writer.writerows(rows)
                archive.writestr(f"{name}.csv", buffer.getvalue().encode())
        nonce = os.urandom(12)
        write_private(VAULT, VAULT_HEADER + nonce +
                      self.cipher.encrypt(nonce, output.getvalue(), VAULT_HEADER))
        # Persist the rename before retiring a legacy plaintext database.
        directory = os.open(ROOT, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)

    @contextmanager
    def update(self):
        with calendar_lock("calendar", 1):
            old = self.read()
            data = deepcopy(old)
            yield data
            if data != old:
                self.save(data)


def legacy_plaintext():
    if not LEGACY_DATABASE.exists():
        return False
    with LEGACY_DATABASE.open("rb") as stream:
        return stream.read(len(SQLITE_HEADER)) == SQLITE_HEADER


def import_legacy(store, key, plaintext):
    if plaintext:
        import sqlite3 as sqlite
    else:
        from sqlcipher3 import dbapi2 as sqlite

    mode = "rw" if plaintext else "ro"
    try:
        with closing(sqlite.connect(f"{LEGACY_DATABASE.resolve().as_uri()}?mode={mode}",
                                    uri=True, timeout=15)) as old:
            if plaintext:
                old.execute("PRAGMA journal_mode=DELETE").fetchone()
                old.execute("BEGIN EXCLUSIVE")
            else:
                old.execute(f"""PRAGMA key = "x'{key.hex()}'" """)
                old.execute("BEGIN")
            data = {}
            for name, columns in SCHEMAS.items():
                legacy_columns = columns[:11] if name == "items" else columns
                rows = old.execute(f"SELECT {', '.join(legacy_columns)} FROM {name}")
                data[name] = [dict(zip(legacy_columns, row)) for row in rows]
                if name == "items":
                    for item in data[name]:
                        item.update(ITEM_DEFAULTS)
            store.save(data)
            try:
                if store.read() != data:
                    raise ValueError("The calendar migration failed verification.")
            except (OSError, ValueError):
                VAULT.unlink(missing_ok=True)
                raise
            if plaintext:
                LEGACY_DATABASE.unlink()
    except sqlite.DatabaseError as error:
        raise ValueError("Cannot read the old calendar. Check your password and close older Meridian windows.") from error


def unlock():
    if not sys.stdin.isatty():
        raise ValueError("Open Meridian from a terminal to enter your password.")
    migrating = not VAULT.exists() and LEGACY_DATABASE.exists()
    creating = not VAULT.exists() and (not migrating or legacy_plaintext())
    print("Password input is hidden. Press Enter when finished.", flush=True)
    if creating:
        password = getpass("Create Meridian password: ")
        if not password:
            raise ValueError("Enter a password to create the encrypted calendar.")
        if password != getpass("Confirm Meridian password: "):
            raise ValueError("The passwords did not match. Run Meridian again.")
    else:
        password = getpass("Meridian password: ")
    print("Unlocking Meridian…", flush=True)
    with calendar_lock("vault", 2):
        migrating = not VAULT.exists() and LEGACY_DATABASE.exists()
        plaintext = migrating and legacy_plaintext()
        if not SALT.exists():
            if VAULT.exists() or (migrating and not plaintext):
                raise ValueError("The calendar password salt file is missing.")
            write_private(SALT, os.urandom(32))
        salt = SALT.read_bytes()
        if len(salt) != 32:
            raise ValueError("The calendar password salt file is damaged.")
        key = derive_key(password, salt)
        del password
        store = CsvStore(key)
        if migrating:
            import_legacy(store, key, plaintext)
        elif not VAULT.exists():
            store.save({name: [] for name in SCHEMAS})
        else:
            store.read()
        path = runtime_key_path()
        if path is not None:
            write_private(path, key)
        else:
            print("Background reminders need an Ubuntu desktop session.")
        return store


def derive_key(password, salt):
    if len(salt) != 32:
        raise ValueError("Invalid calendar password salt.")
    return hashlib.scrypt(password.encode(), salt=salt, n=2**17, r=8, p=1,
                          maxmem=192*1024*1024, dklen=32)


def backup_calendar(path):
    with calendar_lock("vault", 2):
        if not VAULT.is_file() or not SALT.is_file():
            raise ValueError("Open Meridian to create or upgrade the calendar first.")
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w", zipfile.ZIP_STORED) as archive:
            archive.writestr("calendar.csv.enc", VAULT.read_bytes())
            archive.writestr("password.salt", SALT.read_bytes())
        with tempfile.NamedTemporaryFile(dir=path.parent) as temporary:
            temporary.write(output.getvalue())
            temporary.flush()
            os.fsync(temporary.fileno())
            os.link(temporary.name, path)
    print(f"Encrypted backup saved to {path}.")


def restore_calendar(path):
    if VAULT.exists() or LEGACY_DATABASE.exists():
        raise ValueError("Restore needs an empty Meridian data folder. The current calendar was preserved.")
    if not sys.stdin.isatty():
        raise ValueError("Run restore from a terminal to enter the backup password.")
    with zipfile.ZipFile(path) as archive:
        if sorted(archive.namelist()) != ["calendar.csv.enc", "password.salt"]:
            raise ValueError("This file is not a Meridian backup.")
        if archive.getinfo("password.salt").file_size != 32:
            raise ValueError("Invalid backup password salt.")
        salt = archive.read("password.salt")
        payload = archive.read("calendar.csv.enc")
    key = derive_key(getpass("Backup calendar password: "), salt)
    CsvStore(key).decode(payload)
    with calendar_lock("vault", 2):
        if VAULT.exists() or LEGACY_DATABASE.exists():
            raise ValueError("Restore needs an empty Meridian data folder. The current calendar was preserved.")
        write_private(SALT, salt)
        write_private(VAULT, payload)
    print("Calendar restored. Open Meridian with your existing password.")


def visible_item(item):
    return item.get("exception", 0) != 2


def occurrence_anchor(item):
    return int(item.get("original_start") or item["start"])


def reminder_offsets(value):
    if not value.strip() or value.strip().casefold() == "default":
        return OFFSETS
    if value.strip().casefold() == "off":
        return ()
    result = {}
    for part in value.split(","):
        match = re.fullmatch(r"\s*([1-9][0-9]{0,5})\s*([mhd])\s*", part, re.I)
        if not match:
            raise ValueError("Use Default, Off, or a list like 1d, 2h, 10m.")
        amount, unit = match.groups()
        factor, name = {"m": (60,"minute"), "h": (3600,"hour"), "d": (86400,"day")}[unit.lower()]
        seconds = int(amount)*factor
        if seconds > 365*86400:
            raise ValueError("Reminders can be set up to 365 days ahead.")
        result[seconds] = f"{int(amount)} {name}" + ("s" if int(amount) != 1 else "")
    return sorted(result.items(), reverse=True)


def quick_entry(text, today):
    tag_matches = re.findall(r"(?:^|\s)#([\w-]+)", text)
    text = re.sub(r"(?:^|\s)#[\w-]+", "", text).strip()
    match = re.fullmatch(
        r"(event|task)\s+(.+?)\s+(today|tomorrow|\d{1,2}-\d{1,2}-\d{4})"
        r"\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)", text, re.I,
    )
    if not match:
        raise ValueError("Example: task Review packet tomorrow 3 PM #work")
    kind, title, day, hour, minute, period = match.groups()
    relative = {"today": today, "tomorrow": today+DAY}
    target = relative[day.casefold()] if day.casefold() in relative else parse_date(day)
    start = format_when(parse_when(f"{format_date(target)} {hour}:{minute or '00'} {period}"))
    return {"Type": kind.title(), "Title": title.strip(), "Start": start,
            "Tags": clean_tags(",".join(tag_matches))}


def free_windows(items, first, last, minutes):
    if not 1 <= minutes <= 480:
        raise ValueError("Choose a duration from 1 to 480 minutes.")
    if first > last or (last-first).days > 365:
        raise ValueError("Choose an ordered date range of up to 366 days.")
    events = sorted((row for row in items if visible_item(row) and row["kind"] == "Event"
                     and row["finish"] > row["start"]), key=lambda row: row["start"])
    slots = []
    for offset in range((last-first).days+1):
        day = first+timedelta(days=offset)
        opening = int(datetime.combine(day, clock(9)).timestamp())
        closing_time = int(datetime.combine(day, clock(17)).timestamp())
        cursor = opening
        for event in events:
            if event["start"] >= closing_time:
                break
            if event["finish"] <= cursor:
                continue
            if event["start"]-cursor >= minutes*60:
                slots.append((cursor, event["start"]))
            cursor = max(cursor, event["finish"])
        if closing_time-cursor >= minutes*60:
            slots.append((cursor, closing_time))
    return slots


def gmail_draft_url(row, recipient):
    if not re.fullmatch(r"[^@\s,;]+@[^@\s,;]+\.[^@\s,;]+", recipient):
        raise ValueError("Enter one valid email address.")
    start = format_when(row["start"])
    if row["all_day"]:
        start = format_date(datetime.fromtimestamp(row["start"]).date())+" (all day)"
    lines = [row["title"], f"Start: {start}"]
    if row["finish"] > row["start"]:
        if row["all_day"]:
            final_day = datetime.fromtimestamp(row["finish"]-1).date()
            lines.append(f"Through: {format_date(final_day)}")
        else:
            lines.append(f"End: {format_when(row['finish'])}")
    lines.append(f"Timezone: {datetime.fromtimestamp(row['start']).astimezone().tzname()}")
    if row["notes"]:
        lines.extend(("", row["notes"]))
    return "https://mail.google.com/mail/?" + urlencode(
        {"tf": "cm", "to": recipient, "su": clean(row["title"]), "body": "\n".join(lines)},
    )


def stamp(day):
    return int(datetime.combine(day, clock()).timestamp())


def format_date(day):
    return f"{day.month:02d}-{day.day:02d}-{day.year:04d}"


def parse_date(value):
    value = value.strip()
    if re.fullmatch(r"\d{1,2}-\d{1,2}-\d{4}", value):
        month, day, year = map(int, value.split("-"))
        return date(year, month, day)
    return date.fromisoformat(value)


def format_time(value):
    period = "AM" if value.hour < 12 else "PM"
    return f"{value.hour % 12 or 12}:{value.minute:02d} {period}"


def short(value):
    return format_time(datetime.fromtimestamp(value))


def format_when(value):
    local = datetime.fromtimestamp(value)
    return f"{format_date(local.date())} {format_time(local)}"


def parse_when(value):
    display = re.fullmatch(r"(\S+)\s+(1[0-2]|0?[1-9]):([0-5]\d)\s*(AM|PM)", value.strip(), re.I)
    if display:
        day, hour, minute, period = display.groups()
        hour = int(hour) % 12 + (12 if period.upper() == "PM" else 0)
        local = datetime.combine(parse_date(day), clock(hour, int(minute)))
    else:
        local = datetime.strptime(value.strip(), "%Y-%m-%d %H:%M")
    result = int(local.timestamp())
    if datetime.fromtimestamp(result) != local:
        raise ValueError("That local time does not exist.")
    return result


def log(message):
    day = date.today()
    try:
        with (ROOT/f"meridian-{day.isoformat()}.log").open("a", encoding="utf-8") as stream:
            stream.write(f"{datetime.now():%H:%M:%S} {message}\n")
    except OSError:
        pass


def prune_logs():
    cutoff = (date.today()-timedelta(days=29)).isoformat()
    for path in ROOT.glob("meridian-????-??-??.log"):
        try:
            day = date.fromisoformat(path.stem.removeprefix("meridian-"))
            if day.isoformat() < cutoff:
                path.unlink(missing_ok=True)
        except (ValueError, OSError):
            continue


def month_shift(day, months):
    year, month = divmod(day.year*12+day.month-1+months, 12)
    return date(year, month+1, min(day.day, calendar.monthrange(year, month+1)[1]))


def parse_repeat_days(value):
    if not value.strip():
        raise ValueError("Choose one or more days, such as Mon, Wed, Fri.")
    lookup = {name.casefold(): index for index, name in enumerate(REPEAT_DAYS)}
    lookup.update({name[:3].casefold(): index for index, name in enumerate(REPEAT_DAYS)})
    result = set()
    for token in re.split(r"[,\s]+", value.strip()):
        if token.casefold() not in lookup:
            raise ValueError("Use weekday names like Mon, Wed, Fri.")
        result.add(lookup[token.casefold()])
    return tuple(index for index in range(7) if index in result)


def repeat_dates(first, frequency, end, repeat_days=""):
    if not frequency:
        return [first]
    result = []
    weekday_repeat = frequency in ("Daily", "Weekly", "Every two weeks")
    selected_days = set(parse_repeat_days(repeat_days)) if weekday_repeat else set()
    index = 0
    day = first
    while day <= end:
        weeks_from_start = ((day-first).days+first.weekday())//7
        on_selected_day = (not weekday_repeat or day.weekday() in selected_days and
                           (frequency != "Every two weeks" or weeks_from_start % 2 == 0))
        if on_selected_day:
            result.append(day)
        if len(result) > 5000:
            raise ValueError("Choose an end date within 5,000 occurrences.")
        if day == end:
            break
        try:
            if weekday_repeat:
                day += DAY
            else:
                index += 1
                month_step = 12 if frequency in ("Annual", "Yearly") else 1
                day = month_shift(first, index*month_step)
        except (ValueError, OverflowError):
            break
    return result


def us_holidays(year):
    def weekday(month, target, nth):
        first = date(year, month, 1)
        return first + timedelta(days=(target-first.weekday()) % 7 + 7*(nth-1))

    fixed = [(date(year, 1, 1), "New Year’s Day"),
             (date(year, 7, 4), "Independence Day"),
             (date(year, 11, 11), "Veterans Day"),
             (date(year, 12, 25), "Christmas Day")]
    if year >= 2021:
        fixed.append((date(year, 6, 19), "Juneteenth National Independence Day"))
    holidays = [(day + timedelta(days={5: -1, 6: 1}[day.weekday()]), f"{name} (observed)")
                for day, name in fixed if day.weekday() >= 5]
    last_may = date(year, 5, 31)
    return fixed + holidays + [
        (weekday(1, 0, 3), "Birthday of Martin Luther King, Jr."),
        (weekday(2, 0, 3), "Washington’s Birthday"),
        (last_may-timedelta(days=last_may.weekday()), "Memorial Day"),
        (weekday(9, 0, 1), "Labor Day"),
        (weekday(10, 0, 2), "Columbus Day"),
        (weekday(11, 3, 4), "Thanksgiving Day"),
    ]


def holiday_rows(first, last):
    for year in range(first.year, min(9999, last.year+1)+1):
        for day, title in us_holidays(year):
            if first <= day < last:
                yield dict(id=f"holiday:{day}:{title}", feed="holiday", kind="Holiday",
                           title=title, all_day=1, priority=1, done=0,
                           start=stamp(day), finish=stamp(day+DAY),
                           source="U.S. federal holiday", notes="", **ITEM_DEFAULTS)


def items_between(store, first, last):
    data = store.read()
    names = {feed["id"]: feed["name"] for feed in data["feeds"]}
    rows = [dict(row, source=names.get(row["feed"])) for row in data["items"]
            if visible_item(row) and row["start"] < last and (row["start"] >= first or row["finish"] > first)]
    rows.extend(holiday_rows(datetime.fromtimestamp(first).date(), datetime.fromtimestamp(last).date()))
    return sorted(rows, key=lambda row: (row["start"], -row["priority"], row["title"].casefold()))


def clean_tags(value):
    tags = {}
    for part in value.split(","):
        tag = part.strip().lstrip("#").strip()
        if tag:
            tags.setdefault(tag.casefold(), tag)
    return ", ".join(tags.values())


def search_items(store, keywords, title="", first=None, last=None):
    terms = [part.lstrip("#") for part in re.split(r"[\s,]+", keywords.casefold()) if part.lstrip("#")]
    title = title.casefold().strip()
    now = stamp(date.today())
    first_stamp = stamp(first) if first else None
    rows = []
    for row in store.read()["items"]:
        if not visible_item(row):
            continue
        if first_stamp is not None and row["start"] < first_stamp and row["finish"] <= first_stamp:
            continue
        if last and datetime.fromtimestamp(row["start"]).date() > last:
            continue
        if title not in row["title"].casefold():
            continue
        text = " ".join(row[field] for field in ("title", "notes", "tags")).casefold()
        if all(term in text for term in terms):
            rows.append(row)
    return sorted(rows, key=lambda row: (
        row["start"] < now, row["start"] if row["start"] >= now else -row["start"],
        row["title"].casefold(),
    ))


def normalize_url(value):
    if value.lower().startswith("webcal://"):
        value = "https://" + value[9:]
    if any(ch.isspace() or ord(ch) < 32 for ch in value):
        raise ValueError("Use an HTTPS calendar feed URL.")
    parts = urlsplit(value)
    if parts.scheme != "https" or not parts.hostname or parts.username or parts.password:
        raise ValueError("Use an HTTPS calendar feed URL.")
    return value


class HTTPSRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return super().redirect_request(req, fp, code, msg, headers, normalize_url(newurl))


def feed_items(blob, feed, today):
    from icalendar import Calendar
    import recurring_ical_events

    source = Calendar.from_ical(blob)
    with open("/etc/localtime", "rb") as zone_file:
        zone = ZoneInfo.from_file(zone_file)
    first = today - timedelta(days=31)
    last = today + timedelta(days=367)
    bounds = [datetime.combine(day, clock(), zone) for day in (first, last)]
    entries = recurring_ical_events.of(source, components=("VEVENT",)).between(*bounds)
    for entry in entries:
        if str(entry.get("STATUS", "")).upper() == "CANCELLED":
            continue
        start = entry.decoded("DTSTART")
        all_day = not isinstance(start, datetime)
        finish = entry.decoded("DTEND", None)
        if finish is None:
            finish = start + entry.decoded("DURATION", DAY if all_day else timedelta())
        convert = stamp if all_day else lambda value: int(value.timestamp())
        start, finish = convert(start), convert(finish)
        uid = str(entry.get("UID", ""))
        recurrence = str(entry.get("RECURRENCE-ID", ""))
        key = json.dumps([feed, uid, recurrence, start])
        item_id = hashlib.sha256(key.encode()).hexdigest()
        yield dict(id=item_id, feed=feed, kind="Event", title=str(entry.get("SUMMARY", "(Untitled)")),
                   start=start, finish=finish, all_day=int(all_day), priority=1,
                   notes=str(entry.get("DESCRIPTION", "")), done=0, created=0, **ITEM_DEFAULTS)


def sync(store, force=False):
    try:
        import icalendar
        import recurring_ical_events
    except ImportError:
        return "Feed support needs setup. Run meridian.sh setup."
    now = int(time.time())
    feeds = [feed for feed in store.read()["feeds"] if feed["checked"] <= (now if force else now-900)]
    failed = 0
    for feed in feeds:
        rows = None
        try:
            with build_opener(HTTPSRedirect()).open(normalize_url(feed["url"]), timeout=12) as response:
                payload = response.read(8_000_001)
            if len(payload) > 8_000_000:
                raise ValueError("Feed too large")
            rows = list({row["id"]: row for row in feed_items(payload, feed["id"], date.today())}.values())
        except Exception as error:
            log(f"Feed {feed['id']} refresh failed ({type(error).__name__})")
            failed += 1
        with store.update() as data:
            current = next((item for item in data["feeds"] if item["id"] == feed["id"]), None)
            if not current or current["url"] != feed["url"] or current["checked"] > now:
                continue
            current["checked"] = now
            if rows is None:
                current["status"] = "Sync failed · kept previous events"
            else:
                data["items"] = [item for item in data["items"] if item["feed"] != feed["id"]] + rows
                current["status"] = f"Synced · {len(rows)} items"
    log(f"Sync complete: {len(feeds)} checked, {failed} failed")
    return f"Feeds checked: {len(feeds)}. Failed: {failed}."


def clean(value):
    return "".join(ch if ch.isprintable() else " " for ch in value)


def reminders(store, now=None, send=None):
    now = int(time.time()) if now is None else now
    if send is None:
        def send(title, body, priority):
            return subprocess.run(
                ["notify-send", "-a", "Meridian", "-u", "critical" if priority == 3 else "normal",
                 "--", title, escape(body)], check=False, timeout=10,
            ).returncode == 0

    snapshot = store.read()
    rows = [item for item in snapshot["items"] if visible_item(item) and not item["done"]
            and now-86400 <= item["start"] <= now+365*86400]
    sent = {(row["id"], row["start"], row["seconds"]) for row in snapshot["sent"]}
    for item in rows:
        start = item["start"]
        if item["all_day"]:
            day = datetime.fromtimestamp(start).date()
            start = int(datetime.combine(day, clock(9)).timestamp())
        if start <= now:
            continue
        for seconds, label in reminder_offsets(item.get("reminders", "")):
            due = start - seconds
            if not max(now-120, item["created"]) <= due <= now:
                continue
            key = (item["id"], start, seconds)
            if key in sent:
                continue
            try:
                delivered = send(clean(item["title"])[:180],
                                 f"{item['kind']} in {label} · {format_when(start)}",
                                 item["priority"])
            except (OSError, subprocess.TimeoutExpired) as error:
                log(f"Desktop reminder failed ({type(error).__name__})")
                delivered = False
            if delivered:
                with store.update() as data:
                    data["sent"].append(dict(id=item["id"], start=start, seconds=seconds))
                sent.add(key)
    cutoff = now-7*86400
    if any(row["start"] < cutoff for row in snapshot["sent"]):
        with store.update() as data:
            data["sent"] = [row for row in data["sent"] if row["start"] >= cutoff]


def setup_current():
    return (SETUP_VERSION.is_file() and SETUP_VERSION.read_text().strip() == VERSION
            and shutil.which("notify-send") and (ROOT/"venv/bin/python").is_file())


def has_modules(interpreter, statement):
    return interpreter.is_file() and subprocess.run(
        [str(interpreter), "-c", statement],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode == 0


def setup(force=False):
    with calendar_lock("setup", 2):
        if force or not setup_current():
            print("Checking Meridian dependencies…", flush=True)
            install_dependencies()
            print("Starting Meridian background timers…", flush=True)
            install_services()
            SETUP_VERSION.write_text(VERSION + "\n")


def install_dependencies():
    env = ROOT/"venv"
    interpreter = env/"bin/python"
    needs_pip = not has_modules(interpreter, "import pip")
    packages = []
    if not shutil.which("notify-send"):
        packages.append("libnotify-bin")
    if needs_pip and find_spec("ensurepip") is None:
        packages.append("python3-venv")
    if packages:
        if not shutil.which("apt-get"):
            raise ValueError("Install the required packages: " + ", ".join(packages))
        apt = ["apt-get"] if os.geteuid() == 0 else ["sudo", "apt-get"]
        print("Meridian is installing " + ", ".join(packages) + ".", flush=True)
        subprocess.run([*apt, "update"], check=True)
        subprocess.run([*apt, "install", "-y", *packages], check=True)
    if needs_pip:
        subprocess.run([sys.executable, "-m", "venv", str(env)], check=True)
    dependencies = []
    if not has_modules(interpreter, "import icalendar, recurring_ical_events"):
        dependencies.extend(("icalendar>=6,<8", "recurring-ical-events>=3,<4"))
    if not has_modules(interpreter, "import cryptography"):
        dependencies.append("cryptography>=43")
    if (not VAULT.exists() and LEGACY_DATABASE.exists() and not legacy_plaintext()
            and not has_modules(interpreter, "import sqlcipher3")):
        dependencies.append("sqlcipher3-binary>=0.5,<1")
    if dependencies:
        print("Meridian is installing calendar feed or encryption support.", flush=True)
        subprocess.run([str(interpreter), "-m", "pip", "install", "--timeout", "15", "--retries", "2", *dependencies], check=True)


def install_services():
    if not shutil.which("systemctl"):
        raise ValueError("Meridian reminders require an Ubuntu systemd user session.")
    script = Path(os.environ["MERIDIAN_SCRIPT"])
    target = ROOT/"meridian.sh"
    if script != target:
        temporary = target.with_suffix(".tmp")
        shutil.copyfile(script, temporary)
        temporary.chmod(0o700)
        temporary.replace(target)
    units = Path(os.environ.get("XDG_CONFIG_HOME", Path.home()/".config"))/"systemd/user"
    units.mkdir(parents=True, exist_ok=True)
    executable = str(target).replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%").replace("$", "$$")
    for job, every in (("notify", "1min"), ("sync", "15min")):
        name = f"meridian-{job}"
        (units/f"{name}.service").write_text(
            f'[Unit]\nDescription=Meridian {job}\n[Service]\nType=oneshot\nExecStart=/bin/bash "{executable}" {job}\n'
        )
        (units/f"{name}.timer").write_text(
            f"[Unit]\nDescription=Meridian {job} timer\n[Timer]\n"
            f"OnActiveSec=5s\nOnUnitInactiveSec={every}\nAccuracySec=1s\n[Install]\nWantedBy=timers.target\n"
        )
    subprocess.run(["systemctl", "--user", "daemon-reload"], check=True, timeout=20)
    subprocess.run(["systemctl", "--user", "enable", "--now",
                    "meridian-notify.timer", "meridian-sync.timer"], check=True, timeout=20)
    print("Meridian reminders and calendar refresh are enabled.")


def put(win, y, x, message, attr=0, width=None):
    height, columns = win.getmaxyx()
    if not (0 <= y < height and 0 <= x < columns):
        return
    limit = columns-x-1 if width is None else min(width, columns-x-1)
    if limit > 0:
        try:
            win.addnstr(y, x, clean(str(message)), limit, attr)
        except c.error:
            pass


def read_bracketed_paste(window):
    """Return text pasted with terminal bracketed-paste mode, or None for Escape."""
    start, end = "[200~", "\x1b[201~"
    window.timeout(100)
    try:
        for expected in start:
            if window.get_wch() != expected:
                return None
        payload = []
        suffix = ""
        length = 0
        while length <= 4096:
            value = window.get_wch()
            if not isinstance(value, str):
                continue
            suffix += value
            if suffix.endswith(end):
                return "".join(payload)+suffix[:-len(end)]
            if len(suffix) > len(end):
                payload.append(suffix[0])
                suffix = suffix[1:]
                length += 1
        return None
    except c.error:
        return None
    finally:
        window.timeout(-1)


class Interface:
    def __init__(self, screen, store):
        self.screen, self.store = screen, store
        self.day = date.today()
        self.month = True
        self.index = self.top = 0
        self.status = "Local time · changes save automatically"
        self.rows = []
        self.jump_to_id = None
        self.panel_index = 0
        self.feed_top = 0
        self.feed_refreshing = False
        self.hidden_sources = set()
        self.entry_filter = "All entries"
        self.tag_filter = ""
        screen.keypad(True)
        screen.timeout(750)
        c.set_escdelay(35)
        c.curs_set(0)
        if c.has_colors():
            c.start_color()
            if c.COLORS >= 256:
                background = 17
                palette = (117, 120, 222, 210, 219, 255, 255)
                chrome_ink, cyan, status, silver, texture, header_teal = 17, 51, 37, 250, 25, 37
            else:
                background = c.COLOR_BLUE
                palette = (c.COLOR_CYAN, c.COLOR_GREEN, c.COLOR_YELLOW, c.COLOR_RED,
                           c.COLOR_MAGENTA, c.COLOR_WHITE, c.COLOR_WHITE)
                chrome_ink, cyan, status, silver, texture, header_teal = (
                    c.COLOR_BLUE, c.COLOR_CYAN, c.COLOR_GREEN, c.COLOR_WHITE, c.COLOR_CYAN, c.COLOR_CYAN
                )
            for index, foreground in enumerate(palette, 1):
                c.init_pair(index, foreground, background)
            c.init_pair(8, chrome_ink, header_teal)
            c.init_pair(9, c.COLOR_BLACK, status)
            c.init_pair(10, chrome_ink, silver)
            c.init_pair(11, texture, background)
            c.init_pair(12, chrome_ink, header_teal)
            screen.bkgd(" ", self.color(6))

    def color(self, index):
        return c.color_pair(index) if c.has_colors() else 0

    def item_color(self, row):
        return self.color(5 if row["kind"] == "Holiday" else row["priority"]+1)

    def panel(self, y, x, height, width, title):
        window = self.screen.derwin(height, width, y, x)
        window.bkgd(" ", self.color(6))
        window.erase()
        window.attrset(self.color(7))
        window.box()
        window.attrset(self.color(6))
        put(window, 0, 2, f" {title} ", self.color(3) | c.A_BOLD, width-4)
        return window

    def bar(self, y, text, color):
        _, width = self.screen.getmaxyx()
        attr = self.color(color) | (0 if c.has_colors() else c.A_REVERSE)
        self.screen.hline(y, 0, " ", width, attr)
        put(self.screen, y, 1, text, attr)

    def header(self, title, label):
        height, width = self.screen.getmaxyx()
        header_height = 3 if height < 28 else 5
        for row in range(header_height):
            self.bar(row, "", 8)
        inner_width = width-2
        frame = self.screen.derwin(header_height, inner_width, 0, 1)
        attr = self.color(12) | (0 if c.has_colors() else c.A_REVERSE)
        frame.bkgd(" ", attr)
        frame.erase()
        frame.attrset(attr)
        frame.box()
        label_width = len(label)+2 if inner_width >= len(title)+len(label)+7 else 0
        text_y = header_height//2
        put(frame, text_y, 2, title, attr | c.A_BOLD, inner_width-label_width-4)
        if label_width:
            put(frame, text_y, inner_width-label_width, label, attr)
        return header_height

    def workspace(self, header, footer, minimum):
        height, width = self.screen.getmaxyx()
        available = height-header-footer
        pattern = ". " * ((width+1)//2)
        for y in range(header, height-footer):
            offset = y % 2
            self.screen.addnstr(y, 0, (pattern+" ")[offset:offset+width], width, self.color(11))
        # Reserve one cell on each edge when the panels still fit.
        side_padding = int(width >= 48)
        vertical_padding = min(2, max(0, available-minimum))
        inner_width = min(width-2*side_padding, max(46, (width*98+50)//100))
        inner_height = min(available-vertical_padding, max(minimum, (available*98+50)//100))
        top = (available-inner_height+1)//2
        return header+top, (width-inner_width)//2, inner_height, inner_width

    def render(self, feed_mode=False):
        s = self.screen
        s.erase()
        height, width = s.getmaxyx()
        if height < 24 or width < 46:
            put(s, 0, 0, "Meridian · enlarge terminal to 46 × 24 · Q quit")
            s.refresh()
            return False

        heading = f"MERIDIAN {VERSION}   {self.day:%B %Y} [{('MONTH' if self.month else 'WEEK')}]"
        header_height = self.header(heading, "Calendar subscriptions" if feed_mode else "Calendar & Tasks")
        cal = calendar.Calendar(firstweekday=calendar.SUNDAY)
        weeks = cal.monthdatescalendar(self.day.year, self.day.month) if self.month else [
            [self.day - timedelta(days=(self.day.weekday()+1) % 7) + timedelta(days=n)
             for n in range(7)]
        ]
        first, last = weeks[0][0], weeks[-1][-1] + DAY
        window_rows = [row for row in items_between(self.store, stamp(first), stamp(last))
                       if self.filter_item(row)]
        days = {}
        for week in weeks:
            for day in week:
                lo, hi = stamp(day), stamp(day+DAY)
                days[day] = [row for row in window_rows if row["start"] < hi and
                             (row["start"] >= lo or row["finish"] > lo)]
        self.rows = days[self.day]
        if self.jump_to_id is not None:
            self.index = next((index for index, row in enumerate(self.rows)
                               if row["id"] == self.jump_to_id), 0)
            self.jump_to_id = None
            self.panel_index = 1
        self.index = min(self.index, max(0, len(self.rows)-1))
        body_y, body_x, body_height, body_width = self.workspace(header_height, 3, 3+2*len(weeks))
        side_by_side = body_width >= 96
        gap = 1
        calendar_space = body_width*2//3 if side_by_side else body_width
        day_width = (calendar_space-1)//7
        stride = (body_height-3)//len(weeks)
        calendar_width = 7*day_width+1
        calendar_height = 3+len(weeks)*stride
        calendar_x = body_x+(calendar_space-calendar_width)//2
        y = body_y+(body_height-calendar_height)//2
        if side_by_side or (self.panel_index == 0 and not feed_mode):
            calendar_box = self.panel(y, calendar_x, calendar_height, calendar_width, "Calendar")
            if self.panel_index == 0 and not feed_mode:
                self.highlight_panel(calendar_box, "Calendar")
            self.draw_calendar(calendar_box, weeks, days, day_width, stride)
        if side_by_side or self.panel_index != 0 or feed_mode:
            stack_x = body_x+calendar_space+gap if side_by_side else body_x
            stack_width = body_x+body_width-stack_x
            top_height = (calendar_height-gap)//2
            top_title = "Feeds" if feed_mode else f"Agenda · {format_date(self.day)}"
            top = self.panel(y, stack_x, top_height, stack_width, top_title)
            if self.panel_index == 1 or feed_mode:
                self.highlight_panel(top, top_title)
            if feed_mode:
                self.draw_feeds(top)
            else:
                self.draw_agenda(top)
            details_y = y+top_height+gap
            details = self.panel(details_y, stack_x, calendar_height-top_height-gap,
                                 stack_width, "Details")
            if self.panel_index == 2 and not feed_mode:
                self.highlight_panel(details, "Details")
            self.draw_details(details)
        if feed_mode:
            self.bar(height-3, self.status, 9)
            self.bar(height-2, "Calendar subscriptions", 10)
            self.bar(height-1, "↑↓ Scroll A Add D Remove R Refresh Q Back", 10)
        else:
            self.bar(height-3, self.status if width < 90 else self.status[:width-42], 9)
            if width >= 90:
                for x, word, index in ((width-40, "Low", 1), (width-35, "Normal", 2), (width-27, "High", 3),
                                       (width-21, "Urgent", 4), (width-13, "★ Holiday", 5)):
                    put(s, height-3, x, word, self.color(index) | c.A_BOLD)
            self.bar(height-2, "Tab Panel · Arrows Date/Entry PgUp/Dn Month J/K ↵ View", 10)
            self.bar(height-1, "A Add E Edit D Del V View F Feed / Find ? Q", 10)
        s.refresh()
        return True

    def highlight_panel(self, window, title):
        _, width = window.getmaxyx()
        put(window, 0, 2, f" {title} ", self.color(3) | c.A_BOLD | c.A_REVERSE, width-4)

    def draw_calendar(self, cal_box, weeks, days, day_width, stride):
        cal_height, cal_width = cal_box.getmaxyx()
        cell_edges = [day_width*col for col in range(8)]
        for col, label in enumerate(WEEKDAYS):
            left, right = cell_edges[col:col+2]
            put(cal_box, 1, left+1, label.center(right-left-1), self.color(1) | c.A_BOLD, right-left-1)
            if col:
                cal_box.vline(1, left, c.ACS_VLINE, cal_height-2, self.color(7))
                cal_box.addch(cal_height-1, left, c.ACS_BTEE, self.color(7))
        for line in range(len(weeks)):
            boundary = 2+line*stride
            cal_box.hline(boundary, 1, c.ACS_HLINE, cal_width-2, self.color(7))
            cal_box.addch(boundary, 0, c.ACS_LTEE, self.color(7))
            cal_box.addch(boundary, cal_width-1, c.ACS_RTEE, self.color(7))
            for left in cell_edges[1:-1]:
                cal_box.addch(boundary, left, c.ACS_PLUS, self.color(7))
        for line, week in enumerate(weeks):
            for col, day in enumerate(week):
                day_rows = days[day]
                holiday = any(row["kind"] == "Holiday" for row in day_rows)
                count = sum(row["kind"] != "Holiday" for row in day_rows)
                selected = day == self.day
                slots = max(1, stride-2)
                start_index = max(0, self.index-slots+1) if selected else 0
                before = start_index > 0
                after = start_index+slots < len(day_rows)
                marker = "↕" if before and after else "↑" if before else "↓" if after else " "
                date_label = f"{day.day:2}" + (("★"+marker.strip()) if holiday else marker)
                label = date_label + (f"{count}" if count else "")
                highest = max((row["priority"] for row in day_rows
                               if not row["done"] and row["kind"] != "Holiday"), default=-1)
                attr = self.color(5) if holiday else (self.color(highest+1) if highest >= 0 else 0)
                if day == date.today():
                    attr |= c.A_BOLD | c.A_UNDERLINE
                if day.month != self.day.month:
                    attr |= c.A_DIM
                if selected:
                    attr |= c.A_REVERSE | c.A_BOLD
                left, right = cell_edges[col:col+2]
                y, x = 3+line*stride, left+1
                if selected and stride == 2 and day_rows:
                    label = date_label+day_rows[self.index]["title"]
                put(cal_box, y, x, label, attr, right-left-1)
                if stride > 2:
                    for offset, row in enumerate(day_rows[start_index:start_index+slots]):
                        row_attr = self.item_color(row)
                        if selected and start_index+offset == self.index:
                            row_attr |= c.A_REVERSE
                        put(cal_box, y+offset+1, x, row["title"], row_attr, right-left-1)

    def draw_agenda(self, agenda):
        agenda_height, agenda_width = agenda.getmaxyx()
        visible = agenda_height-2
        self.top = max(0, min(self.top, self.index), self.index-visible+1)
        if not self.rows:
            put(agenda, 1, 2, "No events or tasks")
        for line, row in enumerate(self.rows[self.top:self.top+visible], 1):
            index = self.top+line-1
            when = "All day" if row["all_day"] else short(row["start"])
            icon = {"Task": "T", "Event": "E", "Holiday": "★"}[row["kind"]]
            if row["done"]:
                icon = "✓"
            elif row["series"]:
                icon = "↻"
            attr = self.item_color(row) | (c.A_REVERSE if index == self.index else 0)
            put(agenda, line, 2, f"{icon}  {when:<8}  {row['title']}", attr, agenda_width-4)

    def draw_details(self, details):
        _, right_width = details.getmaxyx()
        if not self.rows:
            put(details, 1, 2, "No entry selected")
            return
        row = self.rows[self.index]
        put(details, 1, 2, row["title"], c.A_BOLD, right_width-4)
        when = "All day" if row["all_day"] else format_when(row["start"])
        if not row["all_day"] and row["finish"] > row["start"]:
            end = datetime.fromtimestamp(row["finish"])
            same_day = end.date() == datetime.fromtimestamp(row["start"]).date()
            when += " → " + (format_time(end) if same_day else format_when(row["finish"]))
        put(details, 2, 2, f"{when}  ·  {row['kind']}", width=right_width-4)
        source = row["source"] or "Local"
        meta = source if row["kind"] == "Holiday" else f"{PRIORITIES[row['priority']]} · {source}"
        if row["done"]:
            meta += " · Done"
        if row["repeat"]:
            meta += f" · {row['repeat']} through {format_date(parse_date(row['repeat_end']))}"
            if row.get("repeat_days"):
                meta += f" · {row['repeat_days']}"
        detail_height = details.getmaxyx()[0]
        notes_start = 4 if detail_height > 5 or not row["notes"] else 3
        if notes_start == 4:
            put(details, 3, 2, meta, self.item_color(row), right_width-4)
        lines = [line for paragraph in row["notes"].splitlines()
                 for line in (textwrap.wrap(paragraph, right_width-4) or [""])]
        if row["kind"] == "Task" and row.get("checklist"):
            checklist = json.loads(row["checklist"])
            lines.insert(0, f"Checklist: {sum(part['done'] for part in checklist)}/{len(checklist)}")
        if row["tags"]:
            lines.append(f"Tags: {row['tags']}")
        available_lines = max(0, detail_height-notes_start-1)
        if row["tags"] and available_lines and len(lines) > available_lines:
            lines = lines[:available_lines-1] + lines[-1:]
        for line, note in enumerate(lines[:available_lines], notes_start):
            put(details, line, 2, note, width=right_width-4)

    def prompt(self, label, default="", secret=False, multiline=False):
        height, width = self.screen.getmaxyx()
        prompt_width = min(width-2, 72)
        rows = 9 if multiline else 5
        window = c.newwin(rows, prompt_width, (height-rows)//2, (width-prompt_width)//2)
        window.keypad(True)
        window.bkgd(" ", self.color(6))
        window.box()
        put(window, 0, 2, f" {label} ", self.color(1), prompt_width-4)
        hint = "Enter save · F2 new line · Esc cancel" if multiline else "Enter accept · Esc cancel · Ctrl+U clear"
        put(window, rows-2, 2, hint, width=prompt_width-4)
        chars = list(default)
        replace_default = bool(default)
        window.redrawwin()
        c.curs_set(1)
        try:
            while True:
                value = "".join(chars) if not secret else "*"*len(chars)
                text_width = prompt_width-5
                if multiline:
                    lines = [line[n:n+text_width] for line in value.split("\n")
                             for n in range(0, max(1, len(line)), text_width)]
                    lines = lines[-(rows-4):]
                else:
                    lines = [value[-text_width:]]
                for slot in range(rows-4):
                    y = slot+2
                    window.move(y, 2)
                    window.clrtoeol()
                    window.addch(y, prompt_width-1, c.ACS_VLINE)
                    if slot < len(lines):
                        put(window, y, 2, lines[slot], width=prompt_width-4)
                window.move(len(lines)+1, min(2+len(lines[-1]), prompt_width-2))
                window.refresh()
                key = window.get_wch()
                if key in ("\n", "\r", c.KEY_ENTER):
                    return "".join(chars).strip()
                if key in ("\x1b", c.KEY_RESIZE):
                    return None
                if key in (c.KEY_BACKSPACE, "\x7f", "\b"):
                    replace_default = False
                    if chars:
                        chars.pop()
                elif key == "\x15":
                    replace_default = False
                    chars.clear()
                elif multiline and key == c.KEY_F2 and len(chars) < 4096:
                    replace_default = False
                    chars.append("\n")
                elif isinstance(key, str) and key.isprintable() and (replace_default or len(chars) < 4096):
                    if replace_default:
                        chars.clear()
                        replace_default = False
                    chars.append(key)
        finally:
            c.curs_set(0)
            self.screen.touchwin()

    def entry_window(self, row=None, read_only=False, seed=None, occurrence=False):
        height, width = self.screen.getmaxyx()
        box_height, box_width = min(height-2, 26), min(width-2, 100)
        window = c.newwin(box_height, box_width, (height-box_height)//2, (width-box_width)//2)
        window.bkgd(" ", self.color(6))
        window.keypad(True)
        window.redrawwin()
        initial = f"{format_date(self.day)} 9:00 AM"
        fields = {
            "Type": row["kind"] if row else "Event",
            "Title": row["title"] if row else "",
            "Start": format_when(row["start"]) if row else initial,
            "End": format_when(row["finish"]) if row and row["finish"] > row["start"] else "",
            "Priority": PRIORITIES[row["priority"]] if row else "Normal",
            "Repeat": row["repeat"] if row and row["repeat"] else REPEATS[0],
            "Days": row.get("repeat_days") or datetime.fromtimestamp(row["start"]).strftime("%a")
                    if row else self.day.strftime("%a"),
            "Through": format_date(parse_date(row["repeat_end"])) if row and row["repeat_end"] else "",
            "Tags": row["tags"] if row else "",
            "Details": row["notes"] if row else "",
        }
        if seed:
            fields.update(seed)
        if read_only and row["all_day"]:
            for label, name in (("Start", "start"), ("End", "finish")):
                if label == "Start" or fields[label]:
                    fields[label] = f"{format_date(datetime.fromtimestamp(row[name]).date())} All day"
        if read_only and row["kind"] == "Holiday":
            fields["Priority"] = "—"
        options = {"Type": ("Event", "Task"), "Priority": PRIORITIES, "Repeat": REPEATS}
        names = tuple(fields)
        locked_fields = {"Repeat", "Days", "Through"} if occurrence else set()
        weekday_repeats = ("Daily", "Weekly", "Every two weeks")
        start_weekday = datetime.fromtimestamp(row["start"]).strftime("%a") if row else self.day.strftime("%a")
        days_customized = bool(row and row.get("repeat_days"))

        def hidden_field(name):
            return (name in locked_fields or name == "Through" and fields["Repeat"] == REPEATS[0]
                    or name == "Days" and fields["Repeat"] not in weekday_repeats)
        focus = 0
        cursor = len(fields[names[focus]])
        details_top = 0
        error = ""
        heading = ("View Entry" if read_only else "Edit Occurrence" if occurrence else
                   "Edit Series" if row and row["series"] else "Edit Entry" if row else "Add Entry")
        value_x = 13
        value_width = box_width-value_x-2
        divider_x = value_x-2
        details_y = 13
        details_rows = box_height-details_y-6
        try:
            while True:
                label = names[focus]
                window.erase()
                window.attrset(self.color(7))
                window.box()
                put(window, 0, 2, f" {heading} ", self.color(3) | c.A_BOLD, box_width-4)
                line_color = self.color(7)
                for separator in (11, box_height-6):
                    window.hline(separator, 1, c.ACS_HLINE, box_width-2, line_color)
                    window.addch(separator, 0, c.ACS_LTEE, line_color)
                    window.addch(separator, box_width-1, c.ACS_RTEE, line_color)
                window.vline(1, divider_x, c.ACS_VLINE, 10, line_color)
                window.addch(11, divider_x, c.ACS_BTEE, line_color)
                put(window, 1, 2, "Field", self.color(3) | c.A_BOLD, divider_x-2)
                put(window, 1, value_x, "Value", self.color(3) | c.A_BOLD, value_width)
                for index, name in enumerate(names[:-1], 2):
                    active = not read_only and name == label
                    attr = self.color(6) | (c.A_REVERSE if active else 0)
                    value = fields[name]
                    if name == "Days" and fields["Repeat"] not in weekday_repeats:
                        value = "—"
                    if not read_only and name in options and name not in locked_fields:
                        value = f"< {value} >"
                    offset = max(0, cursor-value_width+1) if active and name not in options else 0
                    put(window, index, 2, name, self.color(1), divider_x-2)
                    put(window, index, value_x, value[offset:offset+value_width].ljust(value_width), attr, value_width)
                put(window, 12, 2, "Details", self.color(3) | c.A_BOLD)
                line_width = box_width-4
                paragraphs = fields["Details"].split("\n")
                detail_lines = [paragraph[pos:pos+line_width] for paragraph in paragraphs
                                for pos in range(0, max(1, len(paragraph)), line_width)]
                if label == "Details" and not read_only:
                    prefix = fields["Details"][:cursor].split("\n")
                    earlier_lines = sum(max(1, (len(line)+line_width-1)//line_width)
                                        for line in prefix[:-1])
                    paragraph = paragraphs[len(prefix)-1]
                    column_offset = len(prefix[-1])
                    chunk, caret_column = divmod(column_offset, line_width)
                    if column_offset and column_offset == len(paragraph) and not caret_column:
                        chunk -= 1
                        caret_column = line_width-1
                    cursor_line = earlier_lines+chunk
                    details_top = max(0, min(details_top, cursor_line), cursor_line-details_rows+1)
                details_top = min(details_top, max(0, len(detail_lines)-details_rows))
                for line, value in enumerate(detail_lines[details_top:details_top+details_rows], details_y):
                    attr = self.color(6) | (c.A_REVERSE if label == "Details" and not read_only else 0)
                    put(window, line, 2, value.ljust(box_width-4), attr, box_width-4)
                if row and read_only:
                    source = row.get("source") or "Local calendar"
                    status = "Complete" if row["done"] else ("Open" if row["kind"] == "Task" else "")
                    put(window, box_height-5, 2, f"{source}" + (f" · {status}" if status else ""), self.color(1), box_width-4)
                else:
                    put(window, box_height-5, 2, "MM-DD-YYYY · H:MM AM/PM", self.color(1), box_width-4)
                hint = ("PgUp/Dn Details  Esc Close" if read_only else
                        "Type days: Mon, Wed, Fri · Tab Field" if label == "Days" else
                        "Tab Field  ←→ Change  F2 New line")
                put(window, box_height-3, 2, hint, width=box_width-4)
                footer = "Enter Close" if read_only else "Enter/F10 Save  Ctrl+U Clear  Esc Cancel"
                put(window, box_height-2, 2, footer, width=box_width-4)
                put(window, box_height-4, 2, error, self.color(4) | c.A_BOLD, box_width-4)
                c.curs_set(int(not read_only and label not in options))
                if not read_only and label not in options:
                    if label == "Details":
                        window.move(details_y+cursor_line-details_top, 2+caret_column)
                    else:
                        window.move(focus+2, value_x+min(cursor, value_width-1))
                window.refresh()
                key = window.get_wch()
                if key in ("\x1b", c.KEY_RESIZE):
                    return None
                if read_only:
                    if key in ("\n", "\r", c.KEY_ENTER):
                        return None
                    if key in (c.KEY_UP, c.KEY_PPAGE, c.KEY_DOWN, c.KEY_NPAGE):
                        step = {c.KEY_UP: -1, c.KEY_DOWN: 1, c.KEY_PPAGE: -details_rows,
                                c.KEY_NPAGE: details_rows}[key]
                        details_top = max(0, details_top+step)
                    continue
                if key in ("\t", c.KEY_BTAB, c.KEY_UP, c.KEY_DOWN):
                    step = -1 if key in (c.KEY_BTAB, c.KEY_UP) else 1
                    focus = (focus+step) % len(names)
                    while hidden_field(names[focus]):
                        focus = (focus+step) % len(names)
                    cursor = len(fields[names[focus]])
                    continue
                if key in ("\n", "\r", c.KEY_ENTER, c.KEY_F10):
                    validation_fields = dict(fields, Repeat=REPEATS[0]) if occurrence else fields
                    validated, invalid, error = self.validate_entry(validation_fields)
                    if validated is not None:
                        return fields, validated
                    focus = names.index(invalid)
                    cursor = len(fields[invalid])
                    continue
                if label in options:
                    if key in (c.KEY_LEFT, c.KEY_RIGHT, " "):
                        choices = options[label]
                        step = -1 if key == c.KEY_LEFT else 1
                        fields[label] = choices[(choices.index(fields[label])+step) % len(choices)]
                        if label == "Repeat" and not days_customized:
                            fields["Days"] = (", ".join(REPEAT_DAYS) if fields[label] == "Daily"
                                              else start_weekday)
                    continue
                value = fields[label]
                if key in (c.KEY_LEFT, c.KEY_RIGHT):
                    cursor = max(0, min(len(value), cursor+(-1 if key == c.KEY_LEFT else 1)))
                elif key in (c.KEY_HOME, c.KEY_END):
                    cursor = 0 if key == c.KEY_HOME else len(value)
                elif key in (c.KEY_BACKSPACE, "\x7f", "\b") and cursor:
                    fields[label] = value[:cursor-1]+value[cursor:]
                    cursor -= 1
                    if label == "Days":
                        days_customized = True
                elif key == c.KEY_DC:
                    fields[label] = value[:cursor]+value[cursor+1:]
                    if label == "Days":
                        days_customized = True
                elif key == "\x15":
                    fields[label] = ""
                    cursor = 0
                    if label == "Days":
                        days_customized = True
                elif (len(value) < 4096 and (isinstance(key, str) and key.isprintable()
                                            or label == "Details" and key == c.KEY_F2)):
                    fields[label] = value[:cursor]+("\n" if key == c.KEY_F2 else key)+value[cursor:]
                    cursor += 1
                    if label == "Days":
                        days_customized = True
        finally:
            c.curs_set(0)
            self.screen.touchwin()

    @staticmethod
    def validate_entry(fields):
        if not fields["Title"].strip():
            return None, "Title", "A title is required."
        try:
            start = parse_when(fields["Start"])
        except (ValueError, OverflowError, OSError):
            return None, "Start", "Start format: MM-DD-YYYY H:MM AM/PM"
        try:
            finish = parse_when(fields["End"]) if fields["End"].strip() else start
        except (ValueError, OverflowError, OSError):
            return None, "End", "End format: MM-DD-YYYY H:MM AM/PM"
        if finish < start:
            return None, "End", "End cannot be before Start."
        first = datetime.fromtimestamp(start).date()
        frequency = fields["Repeat"] if fields["Repeat"] != REPEATS[0] else ""
        end = first
        if frequency:
            try:
                end = parse_date(fields["Through"])
                if end < first:
                    return None, "Through", "Through date cannot be before Start."
            except ValueError:
                return None, "Through", "Enter the Through date as MM-DD-YYYY."
        repeat_days = ""
        if frequency in ("Daily", "Weekly", "Every two weeks"):
            try:
                repeat_days = ", ".join(REPEAT_DAYS[index] for index in parse_repeat_days(fields["Days"]))
            except ValueError as error:
                return None, "Days", str(error)
        try:
            starts = repeat_dates(first, frequency, end, repeat_days)
        except ValueError as error:
            return None, "Through", str(error)
        if frequency and not starts:
            return None, "Days", "No selected weekday falls between Start and Through."
        return (start, finish, first, end, starts, frequency, repeat_days), None, ""

    def edit(self, row=None, occurrence=False, seed=None):
        if row and row["series"] and not occurrence:
            group = [item for item in self.store.read()["items"] if item["series"] == row["series"]]
            originals = [item for item in group if item.get("exception", 0) != 1]
            if group:
                lead = min(group, key=occurrence_anchor)
                if lead.get("exception") == 1:
                    template = min(originals or group, key=occurrence_anchor)
                    anchor = occurrence_anchor(lead)
                    duration = template["finish"]-template["start"]
                    row = dict(template, start=anchor, finish=anchor+duration)
                else:
                    row = lead
        form = self.entry_window(row, seed=seed, occurrence=occurrence)
        if form is None:
            return
        fields, (start, finish, first, end, starts, frequency, repeat_days) = form
        kind, title, notes = fields["Type"], fields["Title"].strip(), fields["Details"]
        tags = clean_tags(fields["Tags"])
        priority = PRIORITIES.index(fields["Priority"])
        local_time = datetime.fromtimestamp(start).time()
        duration = finish-start
        current_time = int(time.time())
        with self.store.update() as data:
            current = next((item for item in data["items"] if row and item["id"] == row["id"]), None)
            if row and current is None:
                self.status = "This item was deleted in another window."
                return
            if occurrence:
                original_start = str(occurrence_anchor(current))
                current.update(kind=kind, title=title, notes=notes, tags=tags, priority=priority,
                               start=start, finish=finish, exception=1, original_start=original_start)
                if kind != "Task":
                    current["done"] = 0
                self.day = first
                self.jump_to_id = current["id"]
                self.status = "Occurrence updated."
                return
            existing = [item for item in data["items"] if row and
                        (item["id"] == row["id"] or (row["series"] and item["series"] == row["series"]))]
            previous = {occurrence_anchor(item): item for item in existing}
            removed = {item["id"] for item in existing}
            series = (row["series"] if row else "") or (os.urandom(16).hex() if frequency else "")
            if not frequency:
                series = ""
            data["items"] = [item for item in data["items"] if item["id"] not in removed]
            for day in starts:
                occurrence = int(datetime.combine(day, local_time).timestamp())
                before = previous.pop(occurrence, None)
                if before and before.get("exception") and frequency:
                    before.update(repeat=frequency, repeat_end=end.isoformat(), repeat_days=repeat_days)
                    data["items"].append(before)
                    continue
                if not before and row and not row["series"] and day == starts[0]:
                    before = row
                data["items"].append(dict(
                    id=before["id"] if before else os.urandom(16).hex(), feed=None,
                    kind=kind, title=title, start=occurrence, finish=occurrence+duration,
                    all_day=0, priority=priority, notes=notes, tags=tags,
                    done=before["done"] if before and kind == "Task" else 0,
                    created=before["created"] if before and occurrence == before["start"] else current_time,
                    series=series, repeat=frequency, repeat_end=end.isoformat() if frequency else "",
                    repeat_days=repeat_days,
                    reminders=before.get("reminders", "") if before else (row or {}).get("reminders", ""),
                    checklist=before.get("checklist", "") if before and kind == "Task" else "",
                ))
            for item in previous.values():
                if item.get("exception") == 1:
                    item.update(series="", repeat="", repeat_end="", exception=0, original_start="")
                    data["items"].append(item)
        self.day = starts[0]
        self.status = f"{kind} saved. {len(starts)} occurrences." if frequency else f"{kind} saved."

    def search_grid(self, window, matches, index, top, focused, searched):
        height, width = window.getmaxyx()
        compact = width < 84
        date_width = 10 if compact else 19
        extra = width-6-2*date_width-20
        title_extra = extra*2//5
        widths = (date_width, date_width, 5+title_extra, 8, 7+extra-title_extra)
        headings = ("Start", "End", "Title", "Priority", "Details") if compact else (
            "Start date/time", "End date/time", "Title", "Priority", "Details")
        edges = [0]
        for size in widths:
            edges.append(edges[-1]+size+1)
        for x, heading, size in zip(edges, headings, widths):
            put(window, 1, x+1, heading, self.color(1) | c.A_BOLD, size)

        row_lines = 2 if compact else 1
        stride = row_lines+1
        visible = max(1, (height-3)//stride)
        top = max(0, min(top, index), index-visible+1)
        if not matches:
            empty = "No matching events or tasks." if searched else "Enter filters and press F5 to search."
            put(window, 3, 2, empty, width=width-4)
        else:
            for x in edges[1:-1]:
                window.vline(1, x, c.ACS_VLINE, height-2, self.color(7))
                window.addch(height-1, x, c.ACS_BTEE, self.color(7))
            for offset, item in enumerate(matches[top:top+visible]):
                y = 3+offset*stride
                selected = top+offset == index and focused
                attr = self.item_color(item) | (c.A_REVERSE if selected else 0)
                details = " ".join(item["notes"].split())
                if item["tags"]:
                    details = f"{details} [{item['tags']}]".strip()
                cells = (
                    self.search_time(item["start"], item["all_day"], compact),
                    self.search_time(item["finish"], item["all_day"], compact)
                    if item["finish"] > item["start"] else ["—"],
                    textwrap.wrap(item["title"][:width], widths[2]),
                    [PRIORITIES[item["priority"]]],
                    textwrap.wrap(details[:width], widths[4]),
                )
                for x, size, lines in zip(edges, widths, cells):
                    for line in range(row_lines):
                        content = lines[line] if line < len(lines) else ""
                        put(window, y+line, x+1, content.ljust(size), attr, size)
        separators = 1 if not matches else min(visible, len(matches)-top)
        for row in range(separators):
            y = 2+row*stride
            window.hline(y, 1, c.ACS_HLINE, width-2, self.color(7))
            window.addch(y, 0, c.ACS_LTEE, self.color(7))
            window.addch(y, width-1, c.ACS_RTEE, self.color(7))
            if matches:
                for x in edges[1:-1]:
                    window.addch(y, x, c.ACS_PLUS, self.color(7))
        return top

    @staticmethod
    def search_time(value, all_day, compact):
        timestamp = datetime.fromtimestamp(value)
        day = format_date(timestamp.date())
        time_text = "All day" if all_day else format_time(timestamp)
        return [day, time_text] if compact else [f"{day} {time_text}"]

    def search(self):
        labels = ("Keywords", "Title", "From date", "Through")
        fields = [""]*len(labels)
        results_focus = len(labels)
        focus = index = top = 0
        matches = []
        status = "Dates are optional · MM-DD-YYYY"
        searched = False
        try:
            while True:
                height, width = self.screen.getmaxyx()
                if height < 24 or width < 46:
                    return
                self.screen.erase()
                header_height = self.header("MERIDIAN  ·  Search", f"Calendar & Tasks  {VERSION}")
                body_y, body_x, body_height, body_width = self.workspace(header_height, 2, 14)
                filter_height = 6
                field_width = body_width-17
                filters = self.panel(body_y, body_x, filter_height, body_width, "Search filters")
                for line, (label, value) in enumerate(zip(labels, fields), 1):
                    active = line-1 == focus
                    put(filters, line, 2, f"{label:<10}", self.color(1), 10)
                    shown = value[-field_width:]
                    attr = self.color(6) | (c.A_REVERSE if active else 0)
                    put(filters, line, 14, shown.ljust(field_width), attr, field_width)
                y = body_y+filter_height
                results = self.panel(y, body_x, body_height-filter_height, body_width, "Search results")
                top = self.search_grid(results, matches, index, top, focus == results_focus, searched)
                self.bar(height-2, status, 9)
                self.bar(height-1, "Tab Field F5 Search ↑↓ Pick Enter Open Esc", 10)
                c.curs_set(int(focus < results_focus))
                if focus < results_focus:
                    caret = min(len(fields[focus]), field_width)
                    self.screen.move(body_y+focus+1, body_x+14+caret)
                self.screen.refresh()
                while True:
                    try:
                        key = self.screen.get_wch()
                        break
                    except c.error:
                        continue
                if key in ("\x1b", c.KEY_RESIZE):
                    return
                if key in ("\t", c.KEY_BTAB):
                    focus = (focus + (-1 if key == c.KEY_BTAB else 1)) % (results_focus+1)
                    continue
                enter = key in ("\n", "\r", c.KEY_ENTER)
                if key == c.KEY_F5 or (enter and focus < results_focus):
                    try:
                        first = parse_date(fields[2]) if fields[2].strip() else None
                        last = parse_date(fields[3]) if fields[3].strip() else None
                    except ValueError:
                        status = "Enter dates as MM-DD-YYYY."
                        continue
                    if first and last and last < first:
                        status = "Through date must be on or after From date."
                        continue
                    matches = [row for row in search_items(self.store, fields[0], fields[1], first, last)
                               if self.filter_item(row)]
                    searched = True
                    index = top = 0
                    status = f"{len(matches)} match" if len(matches) == 1 else f"{len(matches)} matches"
                    if matches:
                        focus = results_focus
                elif focus == results_focus:
                    if enter and matches:
                        chosen = matches[index]
                        self.day = datetime.fromtimestamp(chosen["start"]).date()
                        self.jump_to_id = chosen["id"]
                        self.index = self.top = 0
                        return
                    if key in (c.KEY_UP, c.KEY_DOWN, "j", "k"):
                        step = -1 if key in (c.KEY_UP, "k") else 1
                        index = max(0, min(len(matches)-1, index+step))
                elif key in (c.KEY_UP, c.KEY_DOWN):
                    focus = (focus + (-1 if key == c.KEY_UP else 1)) % (results_focus+1)
                elif key in (c.KEY_BACKSPACE, "\x7f", "\b"):
                    fields[focus] = fields[focus][:-1]
                elif key == "\x15":
                    fields[focus] = ""
                elif isinstance(key, str) and key.isprintable() and len(fields[focus]) < 4096:
                    fields[focus] += key
        finally:
            c.curs_set(0)

    def add_feed_dialog(self):
        providers = (
            ("Outlook", "Outlook on the web: Settings > Shared calendars > Publish a calendar. Copy the ICS link."),
            ("Canvas", "Canvas: Open Calendar > Calendar Feed. Copy the iCal feed URL."),
            ("Other ICS", "Copy the HTTPS or webcal link for your calendar feed."),
        )
        height, width = self.screen.getmaxyx()
        dialog_height, dialog_width = 12, min(width-2, 74)
        window = c.newwin(dialog_height, dialog_width, (height-dialog_height)//2,
                          (width-dialog_width)//2)
        window.keypad(True)
        window.bkgd(" ", self.color(6))
        provider = focus = 0
        fields = ["", ""]
        error = ""
        value_x = 14
        value_width = dialog_width-value_x-2
        window.redrawwin()
        sys.stdout.write("\x1b[?2004h")
        sys.stdout.flush()
        try:
            while True:
                provider_name, help_text = providers[provider]
                default_name = "Calendar" if provider_name == "Other ICS" else provider_name
                values = (f"< {provider_name} >", fields[0] or default_name, "*"*len(fields[1]))
                window.erase()
                window.box()
                put(window, 0, 2, " Add Calendar ", self.color(1) | c.A_BOLD, dialog_width-4)
                for index, (label, value) in enumerate(zip(("Provider", "Name", "Feed URL"), values)):
                    y = index+2
                    attr = self.color(6) | (c.A_REVERSE if index == focus else 0)
                    put(window, y, 2, label, self.color(1), value_x-3)
                    put(window, y, value_x, value[-value_width:].ljust(value_width), attr, value_width)
                for line, help_line in enumerate(textwrap.wrap(help_text, dialog_width-4), 6):
                    put(window, line, 2, help_line, width=dialog_width-4)
                put(window, 9, 2, error, self.color(4) | c.A_BOLD, dialog_width-4)
                put(window, 10, 2, "←→ Provider  Tab Field  Ctrl+Shift+V Paste  Enter Save  Esc",
                    width=dialog_width-4)
                c.curs_set(int(focus != 0))
                if focus:
                    caret = min(len(fields[focus-1]), value_width-1)
                    window.move(focus+2, value_x+caret)
                window.refresh()
                key = window.get_wch()
                if key == "\x1b":
                    pasted = read_bracketed_paste(window)
                    if pasted is None:
                        return None
                    if focus:
                        fields[focus-1] = (fields[focus-1]+pasted)[:4096]
                        error = ""
                    continue
                if key == c.KEY_RESIZE:
                    return None
                if key in ("\t", c.KEY_BTAB, c.KEY_UP, c.KEY_DOWN):
                    step = -1 if key in (c.KEY_BTAB, c.KEY_UP) else 1
                    focus = (focus+step) % 3
                elif focus == 0 and key in (c.KEY_LEFT, c.KEY_RIGHT, " "):
                    step = -1 if key == c.KEY_LEFT else 1
                    provider = (provider+step) % len(providers)
                elif key in ("\n", "\r", c.KEY_ENTER):
                    try:
                        url = normalize_url(fields[1].strip())
                    except ValueError:
                        focus = 2
                        error = "Enter an HTTPS or webcal feed URL."
                    else:
                        return fields[0].strip() or default_name, url
                elif focus:
                    value = fields[focus-1]
                    if key in (c.KEY_BACKSPACE, "\x7f", "\b"):
                        fields[focus-1] = value[:-1]
                    elif key == "\x15":
                        fields[focus-1] = ""
                    elif isinstance(key, str) and key.isprintable() and len(value) < 4096:
                        fields[focus-1] = value+key
        finally:
            sys.stdout.write("\x1b[?2004l")
            sys.stdout.flush()
            c.curs_set(0)
            self.screen.touchwin()

    def filter_item(self, row, sources_only=False):
        if row["feed"] in self.hidden_sources or not visible_item(row):
            return False
        if sources_only:
            return True
        tag_matches = (not self.tag_filter or any(
            tag.strip().casefold() == self.tag_filter for tag in row["tags"].split(",")))
        return tag_matches and (
            self.entry_filter == "All entries"
            or self.entry_filter == "Events" and row["kind"] == "Event"
            or self.entry_filter == "Tasks" and row["kind"] == "Task"
            or self.entry_filter == "Open tasks" and row["kind"] == "Task" and not row["done"]
        )

    def text_list(self, title, lines, index, footer):
        height, width = self.screen.getmaxyx()
        self.screen.erase()
        header = self.header(f"MERIDIAN · {title}", f"Calendar & Tasks  {VERSION}")
        y, x, rows, columns = self.workspace(header, 2, 12)
        panel = self.panel(y, x, rows, columns, title)
        visible = rows-2
        top = max(0, index-visible+1)
        for number, line in enumerate(lines[top:top+visible], 1):
            attr = self.color(6) | (c.A_REVERSE if top+number-1 == index else 0)
            put(panel, number, 2, line, attr, columns-4)
        self.bar(height-2, self.status, 9)
        self.bar(height-1, footer, 10)
        self.screen.refresh()
        while (key := self.screen.getch()) == -1:
            pass
        return key

    def filters(self):
        modes = ("All entries", "Events", "Tasks", "Open tasks")
        index = 0
        while True:
            feeds = self.store.read()["feeds"]
            sources = [(None, "Local calendar"), ("holiday", "U.S. holidays")]
            sources.extend((feed["id"], feed["name"]) for feed in feeds)
            lines = [f"Show: {self.entry_filter}", f"Tag: {self.tag_filter or 'Any'}"]
            lines.extend(f"[{' ' if source in self.hidden_sources else 'x'}] {name}" for source, name in sources)
            index = min(index, len(lines)-1)
            key = self.text_list("Calendar Filters", lines, index, "↑↓ Pick Enter Change Esc Back")
            if key in (27, ord("q"), c.KEY_RESIZE):
                return
            if key in (c.KEY_UP, c.KEY_DOWN, ord("j"), ord("k")):
                index = (index+(-1 if key in (c.KEY_UP, ord("k")) else 1)) % len(lines)
            elif key in (10, 13, c.KEY_ENTER, ord(" ")):
                if index == 0:
                    self.entry_filter = modes[(modes.index(self.entry_filter)+1) % len(modes)]
                elif index == 1:
                    tag = self.prompt("Filter by tag (blank clears)", self.tag_filter)
                    if tag is not None:
                        self.tag_filter = tag.lstrip("#").strip().casefold()
                else:
                    source = sources[index-2][0]
                    self.hidden_sources.symmetric_difference_update({source})
                self.status = "Calendar filters updated."

    def checklist(self, row):
        if row["kind"] != "Task" or row["feed"] is not None:
            self.status = "Checklists are available for local tasks."
            return
        index = 0
        while True:
            current = next((item for item in self.store.read()["items"] if item["id"] == row["id"]), None)
            if current is None:
                return
            before = current.get("checklist") or ""
            parts = json.loads(before or "[]")
            index = max(0, min(index, len(parts)-1))
            lines = [f"[{'x' if part['done'] else ' '}] {part['text']}" for part in parts]
            key = self.text_list("Task Checklist", lines or ["Press A to add a checklist item."], index,
                                 "A Add ↑↓ Pick Space Toggle D Delete Esc")
            if key in (27, ord("q"), c.KEY_RESIZE):
                return
            if key in (c.KEY_UP, c.KEY_DOWN, ord("j"), ord("k")):
                index = max(0, min(len(parts)-1, index+(-1 if key in (c.KEY_UP, ord("k")) else 1)))
                continue
            if key == ord("a"):
                text = self.prompt("Checklist item")
                if not text:
                    continue
                parts.append({"text": text, "done": False})
                index = len(parts)-1
            elif parts and key == ord(" "):
                parts[index]["done"] = not parts[index]["done"]
            elif parts and key == ord("d"):
                if self.prompt("Delete checklist item? Type yes") != "yes":
                    continue
                del parts[index]
            else:
                continue
            with self.store.update() as data:
                current = next((item for item in data["items"] if item["id"] == row["id"]), None)
                if current is None:
                    return
                if (current.get("checklist") or "") != before:
                    self.status = "Checklist changed in another window."
                    continue
                current["checklist"] = json.dumps(parts, ensure_ascii=False) if parts else ""

    def set_reminders(self, row):
        if row["feed"] is not None:
            self.status = "Custom reminders are available for local entries."
            return
        value = row.get("reminders") or "Default"
        label = "Reminders: Default, Off, or 1d, 2h, 10m"
        while True:
            value = self.prompt(label, value)
            if value is None:
                return
            try:
                reminder_offsets(value)
                break
            except ValueError as error:
                label = str(error)
        with self.store.update() as data:
            current = next((item for item in data["items"] if item["id"] == row["id"]), None)
            if current is None:
                self.status = "The entry was deleted."
                return
            current["reminders"] = "" if value.casefold() == "default" else value
        self.status = "Reminders updated for this entry."

    def show_plan(self, title, matches, description, find_time=False):
        index = top = 0
        while True:
            height, width = self.screen.getmaxyx()
            if height < 24 or width < 46:
                return
            self.screen.erase()
            header = self.header(f"MERIDIAN · {title}", f"Calendar & Tasks  {VERSION}")
            y, x, rows, columns = self.workspace(header, 2, 12)
            panel = self.panel(y, x, rows, columns, title)
            top = self.search_grid(panel, matches, index, top, True, True)
            self.bar(height-2, description, 9)
            self.bar(height-1, "↑↓ Pick Enter Open Esc Back", 10)
            self.screen.refresh()
            while (key := self.screen.getch()) == -1:
                pass
            if key in (27, ord("q"), c.KEY_RESIZE):
                return
            if matches and key in (10, 13, c.KEY_ENTER):
                entry = matches[index]
                if find_time:
                    self.edit(seed={"Start": format_when(entry["start"]), "End": format_when(entry["finish"])})
                else:
                    self.day = datetime.fromtimestamp(entry["start"]).date()
                    self.jump_to_id = entry["id"]
                return
            if matches and key in (c.KEY_UP, c.KEY_DOWN, ord("j"), ord("k")):
                index = max(0, min(len(matches)-1, index+(-1 if key in (c.KEY_UP, ord("k")) else 1)))

    def upcoming(self):
        today = date.today()
        first, last = stamp(today), stamp(today+timedelta(days=7))
        items = [row for row in self.store.read()["items"] if self.filter_item(row)
                 and not row["done"] and (row["kind"] == "Task" and row["start"] < first
                                          or row["start"] < last and
                                          (row["start"] >= first or row["finish"] > first))]
        matches = sorted(items, key=lambda row: (row["start"], -row["priority"], row["title"].casefold()))
        self.show_plan("Upcoming", matches, "Overdue tasks and the next seven days")

    def find_free(self):
        today = date.today()
        defaults = ("30", format_date(today), format_date(today+timedelta(days=6)))
        fields = []
        for label, default in zip(("Duration in minutes", "From · MM-DD-YYYY", "Through · MM-DD-YYYY"), defaults):
            value = self.prompt(label, default)
            if value is None:
                return
            fields.append(value)
        try:
            source_items = [row for row in self.store.read()["items"] if self.filter_item(row, sources_only=True)]
            slots = free_windows(source_items, parse_date(fields[1]), parse_date(fields[2]), int(fields[0]))
        except (ValueError, OverflowError) as error:
            self.status = str(error)
            return
        matches = [dict(start=start, finish=end, title="Available", notes="", tags="", priority=1,
                        kind="Event", all_day=0) for start, end in slots]
        self.show_plan("Free Time", matches, "9 AM–5 PM · Enter starts a new event", find_time=True)

    def quick_add(self):
        value = self.prompt("Quick add · task Review packet tomorrow 3 PM #work")
        if value is None:
            return
        try:
            seed = quick_entry(value, date.today())
        except ValueError as error:
            self.status = str(error)
            return
        self.edit(seed=seed)

    def email_entry(self, row):
        recipient = self.prompt("Gmail recipient")
        if not recipient:
            return
        try:
            url = gmail_draft_url(row, recipient)
        except ValueError as error:
            self.status = str(error)
            return
        launcher = shutil.which("xdg-open")
        if not launcher:
            self.status = "Gmail drafts require a desktop browser and xdg-open."
            return
        subprocess.Popen([launcher, url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True)
        self.status = "Review and send the draft in Gmail."

    def commands(self):
        self.text_list("Meridian Shortcuts", [
            "Tab   Cycle Calendar, Agenda, and Details panels",
            "↑↓    Move date in Calendar; select entries in Agenda/Details",
            "←→    Move the selected date by one day",
            "V     Switch between month and week views",
            "U   Upcoming and overdue",
            "N   Quick add",
            "G   Calendar and tag filters",
            "L   Find free time",
            "C   Checklist for selected task",
            "R   Reminders for selected entry",
            "M   Draft email in Gmail",
            "X   Mark selected task done",
            "E   Edit an entry or one occurrence",
            "D   Delete an entry or skip one occurrence",
        ], 0, "Press any key to close")

    def draw_feeds(self, window):
        height, width = window.getmaxyx()
        feeds = sorted(self.store.read()["feeds"], key=lambda feed: feed["id"])
        visible = height-2
        self.feed_top = min(self.feed_top, max(0, len(feeds)-visible))
        for line, feed in enumerate(feeds[self.feed_top:self.feed_top+visible], 1):
            put(window, line, 2, f"{feed['id']}  {feed['name']}  ·  {feed['status']}", width=width-4)
        if not feeds:
            put(window, 1, 2, "Press A to add Outlook or Canvas.")

    def feeds(self):
        self.feed_top = 0
        while True:
            if not self.render(feed_mode=True):
                return
            key = self.screen.getch()
            if key in (ord("q"), 27, c.KEY_RESIZE):
                return
            if key in (c.KEY_UP, c.KEY_DOWN, ord("j"), ord("k")):
                step = -1 if key in (c.KEY_UP, ord("k")) else 1
                self.feed_top = max(0, self.feed_top+step)
            elif key == ord("a"):
                subscription = self.add_feed_dialog()
                if subscription is None:
                    continue
                name, url = subscription
                with self.store.update() as data:
                    existing = any(feed["url"] == url for feed in data["feeds"])
                    if not existing:
                        feed_id = int.from_bytes(os.urandom(4))
                        while any(feed["id"] == feed_id for feed in data["feeds"]):
                            feed_id = int.from_bytes(os.urandom(4))
                        data["feeds"].append(dict(id=feed_id, name=name, url=url, checked=0,
                                                  status="Waiting to sync"))
                self.status = "Subscription already added." if existing else "Subscription added. Press R to sync."
            elif key == ord("d"):
                value = self.prompt("Subscription ID to remove")
                if not value or not value.isascii() or not value.isdecimal() or len(value)>18:
                    continue
                if self.prompt("Remove subscription and its cached events? Type yes") == "yes":
                    with self.store.update() as data:
                        feed_id = int(value)
                        data["items"] = [item for item in data["items"] if item["feed"] != feed_id]
                        data["feeds"] = [feed for feed in data["feeds"] if feed["id"] != feed_id]
                    self.status = "Subscription removed."
            elif key == ord("r"):
                if self.feed_refreshing:
                    self.status = "A feed refresh is already running."
                    continue
                self.feed_refreshing = True
                self.status = "Refreshing calendar feeds…"

                def refresh():
                    try:
                        result = subprocess.run(
                            ["/bin/bash", os.environ["MERIDIAN_SCRIPT"], "sync", "--force"],
                            capture_output=True, text=True, timeout=180, check=False,
                        )
                        message = (result.stdout or result.stderr).strip()
                        if result.returncode == 0:
                            self.status = message or "Feed refresh finished. Check the feed status above."
                        else:
                            self.status = clean(message or f"Feed refresh failed (exit {result.returncode}).")[:180]
                    except subprocess.TimeoutExpired:
                        self.status = "Feed refresh timed out after 3 minutes. Check the daily log."
                    except OSError as error:
                        self.status = f"Could not start feed refresh: {clean(error)}"[:180]
                    finally:
                        self.feed_refreshing = False

                import threading
                threading.Thread(target=refresh, daemon=True).start()

    def run(self):
        shifts = {c.KEY_LEFT: -1, c.KEY_RIGHT: 1, c.KEY_UP: -7, c.KEY_DOWN: 7}
        painted = None
        ready = False
        while True:
            revision = vault_revision(), date.today()
            if revision != painted:
                ready = self.render()
                painted = revision
            key = self.screen.getch()
            if key in (ord("q"), ord("Q")):
                return
            if key == -1:
                continue
            painted = None
            if not ready:
                continue
            try:
                self.handle_key(key, shifts)
            except CalendarBusy as error:
                log("Calendar change deferred because the data folder was busy")
                self.status = str(error)

    def handle_key(self, key, shifts):
        row = self.rows[self.index] if self.rows else None
        if key in shifts:
            if key in (c.KEY_UP, c.KEY_DOWN) and self.panel_index != 0 and self.rows:
                self.index = max(0, min(len(self.rows)-1,
                                        self.index+(1 if key == c.KEY_DOWN else -1)))
            else:
                self.day += shifts[key]*DAY
                self.index = self.top = 0
        elif key == ord("t"):
            self.day, self.index, self.top = date.today(), 0, 0
        elif key in (9, c.KEY_BTAB):
            step = -1 if key == c.KEY_BTAB else 1
            self.panel_index = (self.panel_index+step) % 3
        elif key == ord("v"):
            self.panel_index = 0
            self.month = not self.month
        elif key in (ord("["), ord("]"), c.KEY_PPAGE, c.KEY_NPAGE):
            step = -1 if key in (ord("["), c.KEY_PPAGE) else 1
            if self.month or key in (c.KEY_PPAGE, c.KEY_NPAGE):
                self.day = month_shift(self.day, step)
            else:
                self.day += step*7*DAY
            self.index = self.top = 0
        elif key in (ord("j"), ord("k")):
            self.index = max(0, min(len(self.rows)-1, self.index+(1 if key == ord("j") else -1)))
        elif key == ord("/"):
            self.search()
        elif key == ord("?"):
            self.commands()
        elif key == ord("u"):
            self.upcoming()
        elif key == ord("n"):
            self.quick_add()
        elif key == ord("g"):
            self.filters()
        elif key == ord("l"):
            self.find_free()
        elif key == ord("r") and row:
            self.set_reminders(row)
        elif key == ord("c") and row:
            self.checklist(row)
        elif key == ord("m") and row:
            self.email_entry(row)
        elif key == ord("f"):
            self.feeds()
        elif key == ord("a"):
            self.edit()
        elif key in (10, 13, c.KEY_ENTER) and row:
            self.entry_window(row, read_only=True)
        elif key in (ord("e"), ord("d"), ord("x")) and row:
            if row["feed"] is not None:
                self.status = "Holidays and subscribed events are read-only."
            elif key == ord("e"):
                scope = self.prompt("O This occurrence · S Entire series", "S") if row["series"] else "S"
                if scope and scope.lower() in ("o", "s"):
                    self.edit(row, occurrence=scope.lower() == "o")
            elif key == ord("d"):
                scope = self.prompt("O Skip this occurrence · S Delete series", "O") if row["series"] else "S"
                if not scope or scope.lower() not in ("o", "s"):
                    return
                if scope.lower() == "o":
                    with self.store.update() as data:
                        current = next((item for item in data["items"] if item["id"] == row["id"]), None)
                        if current:
                            current["exception"] = 2
                            current["original_start"] = str(occurrence_anchor(current))
                    self.status = "Occurrence skipped."
                    return
                label = "Delete entire series? Type yes" if row["series"] else "Delete selected item? Type yes"
                if self.prompt(label) == "yes":
                    with self.store.update() as data:
                        data["items"] = [item for item in data["items"] if item["id"] != row["id"]
                                         and (not row["series"] or item["series"] != row["series"])]
                    self.status = "Series deleted." if row["series"] else "Item deleted."
            elif row["kind"] == "Task":
                with self.store.update() as data:
                    item = next((item for item in data["items"] if item["id"] == row["id"]), None)
                    if item is not None and item["kind"] == "Task":
                        item["done"] = 1-item["done"]
                        self.status = "Task completed." if item["done"] else "Task reopened."
                    else:
                        self.status = "This task changed in another window."
            else:
                self.status = "Only tasks can be marked done."


def main():
    parser = argparse.ArgumentParser(description="Meridian terminal calendar · Teo Espero")
    parser.add_argument("--version", action="version", version=f"Meridian {VERSION} · Teo Espero")
    parser.add_argument("action", choices=("calendar","setup","sync","notify","test-notification","lock","backup","restore"),
                        nargs="?", default="calendar")
    parser.add_argument("path", nargs="?", type=Path, help="File for backup or restore")
    parser.add_argument("--force", action="store_true", help="Refresh feeds immediately")
    args = parser.parse_args()
    try:
        initialize_storage()
        prune_logs()
        if args.action in ("backup", "restore") and args.path is None:
            parser.error("backup and restore require a file path")
        if args.action == "backup":
            backup_calendar(args.path)
            return 0
        if args.action == "setup":
            setup(force=True)
            return 0
        if args.action == "test-notification":
            subprocess.run(["notify-send", "-a", "Meridian", "Meridian",
                            "Desktop notifications are working."], check=True, timeout=10)
            return 0
        if args.action == "lock":
            path = runtime_key_path()
            if path is not None:
                path.unlink(missing_ok=True)
            print("Background reminders and sync are locked. Close any open Meridian windows.")
            return 0

        if args.action in ("calendar", "restore") and not setup_current():
            setup()
        interpreter = ROOT/"venv/bin/python"
        if not interpreter.is_file():
            if args.action == "calendar":
                raise ValueError("Meridian is missing its Python environment. Run meridian.sh setup.")
            return 0
        if sys.executable != str(interpreter):
            os.environ["MERIDIAN_PYTHON"] = str(interpreter)
            os.execv("/bin/bash", ["bash", os.environ["MERIDIAN_SCRIPT"], *sys.argv[1:]])

        if args.action == "restore":
            restore_calendar(args.path)
            return 0

        if args.action == "calendar":
            log(f"Opening Meridian {VERSION}")
            store = unlock()
            log("Calendar opened")
            locale.setlocale(locale.LC_ALL, "")
            c.wrapper(lambda screen: Interface(screen, store).run())
            log("Calendar closed")
            return 0

        with open(ROOT/f"{args.action}.lock", "w") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return 0
            key = cached_key()
            if key is None or not VAULT.exists():
                if args.force:
                    print("Open Meridian and unlock the calendar first.")
                return 0
            store = CsvStore(key)
            if args.action == "notify":
                reminders(store)
            else:
                print(sync(store, args.force))
    except KeyboardInterrupt:
        log(f"{args.action} cancelled")
        print("\nMeridian cancelled.", file=sys.stderr)
        return 130
    except (OSError, ValueError, ImportError, EOFError, subprocess.SubprocessError, zipfile.BadZipFile, c.error) as error:
        frame = traceback.extract_tb(error.__traceback__)[-1]
        log(f"{args.action} failed: {type(error).__name__} in {frame.name}:{frame.lineno}")
        print(f"Meridian: {error}", file=sys.stderr)
        return 1
    except Exception as error:
        frame = traceback.extract_tb(error.__traceback__)[-1]
        log(f"{args.action} failed unexpectedly: {type(error).__name__} in {frame.name}:{frame.lineno}")
        print("Meridian encountered an unexpected error. See the daily log.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
