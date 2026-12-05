# Meridian 1.6.5

**A keyboard-driven calendar and task planner for Ubuntu**  
**Author:** Teo Espero  
**Release documented:** December 4, 2026

Meridian puts a monthly or weekly calendar, agenda, and entry details into a boxed terminal interface inspired by classic Novell NetWare screens. Add local events and tasks, subscribe to Outlook or Canvas calendars, and receive desktop reminders while the computer is awake and the Meridian user session is active.

> Meridian is a Bash launcher with an embedded Python application. It is not pure Bash. Python handles the terminal interface, calendar files, encryption, and calendar-feed parsing.

## Contents

- [Start Meridian](#start-meridian)
- [Move around the interface](#move-around-the-interface)
- [Work with entries](#work-with-entries)
- [Search, plan, and manage feeds](#search-plan-and-manage-feeds)
- [Notifications and Gmail drafts](#notifications-and-gmail-drafts)
- [Encrypted storage, backup, and logs](#encrypted-storage-backup-and-logs)
- [How the important code works](#how-the-important-code-works)
- [Dependencies and links](#dependencies-and-links)
- [Revision history](#revision-history)

## Start Meridian

Run the script from a terminal:

```bash
bash meridian.sh
```

On first launch, Meridian checks and installs missing dependencies, creates its user-level systemd timers, and asks you to create a calendar password. You enter the password each time you open the calendar. The password protects local entries stored in the encrypted CSV vault.

Useful command-line actions:

```bash
bash meridian.sh setup
bash meridian.sh test-notification
bash meridian.sh lock
bash meridian.sh backup "$HOME/meridian-backup.zip"
bash meridian.sh restore "$HOME/meridian-backup.zip"
```

`setup` checks dependencies and recreates the background timers. `test-notification` sends a sample Ubuntu notification. `lock` removes the session's cached encryption key, pausing background reminders and feed refresh until Meridian is opened and unlocked again. `backup` creates a copy of the encrypted vault. `restore` loads a backup into an empty Meridian data folder and asks for the backup calendar password.

## Move around the interface

Meridian lays out the calendar and the agenda/details panels in a resizable terminal grid. The calendar starts on Sunday. Use **Tab** to move focus between the calendar, agenda, and details panels. A highlighted panel has keyboard focus. In the Calendar panel, the up/down arrows move the selected date by a week. In the Agenda or Details panel, up/down moves through that date's entries. Left/right continues to move between dates.

| Key | Action |
|---|---|
| Arrow keys | In Calendar, move the date by one day left/right or one week up/down. In Agenda/Details, up/down selects another entry; left/right changes date. |
| `v` | Switch between month and week view |
| `[` / `]` | Previous or next month in month view, or previous or next week in week view |
| Page Up / Page Down | Previous or next month in either view |
| `t` | Jump to today |
| `j` / `k` | Move through the selected day's agenda entries |
| `/` | Open event/task search |
| `?` | Show the shortcut guide |
| `q` | Quit Meridian |

The status and footer bars show the main calendar controls. In the entry form, use **Tab** to move between fields, the arrow keys to change selector values, **F2** to add a line in Details, and **Enter** or **F10** to save. Dates and times accept the U.S. format `MM-DD-YYYY H:MM AM/PM`, such as `12-08-2026 6:00 PM`.

## Work with entries

Select a date and use these actions:

| Key | Action |
|---|---|
| `a` | Add an entry. Choose Event or Task with the Type selector. |
| `e` | Edit an entry. For a recurring item, choose one occurrence or the whole series. |
| `d` | Delete an entry. For a recurring item, skip one occurrence or delete the series. |
| Enter | View all entry details in one window. |
| `x` | Mark a selected task done or reopen it. |
| `c` | Add, toggle, or remove checklist items for a local task. |
| `r` | Set reminders for a local entry. |
| `m` | Open a Gmail draft containing the selected entry's details. |

Entries support a title, details, start/end time, priority, tags, and recurrence. The Repeat selector offers Daily, Weekly, Every two weeks, Monthly, and Annual, followed by an end date. Daily, Weekly, and Every two weeks show a **Days** field. Enter one or more weekdays separated by commas, such as `Mon, Wed, Fri`; full names such as `Monday` also work. Daily starts with all seven days selected. Weekly and Every two weeks start with the entry date’s weekday selected. The selected days repeat through the end date; Every two weeks uses those weekdays on alternating weeks. If the start date is not one of the selected weekdays, the first occurrence is the next selected day on or after the start date. Monthly and Annual entries keep the start day of the month (clamped to the last day when needed). Priority options are Low, Normal, High, and Urgent, with color coding. The default reminders are one day, two hours, and ten minutes before an entry; choose `Off` or enter a custom list such as `2h, 15m` to change them.

Quick add (`n`) accepts a short form like:

```text
task Review packet tomorrow 3 PM #work
```

Meridian fills the entry form with the parsed title, date, time, type, and tags so you can review it before saving.

## Search, plan, and manage feeds

- **Search (`/`)** opens a parameter window for keywords, title, date range, and other filters. Results appear in a grid. Select a result and Meridian jumps to its date and highlights it.
- **Upcoming (`u`)** shows unfinished overdue tasks and entries in the next seven days.
- **Filters (`g`)** lets you show events or tasks, limit results by tag, and hide calendar sources. Filters last for the current session.
- **Find free time (`l`)** looks for an open time window of your chosen length between 9 AM and 5 PM on selected dates. It accounts for visible local and subscribed events. Select a result to start an event in that time slot.
- **Feeds (`f`)** lets you add, refresh, and remove calendar subscriptions. In Add Calendar, choose Outlook or Canvas, Tab to Feed URL, then paste the copied iCalendar (`.ics`) link with your terminal’s Paste shortcut (commonly Ctrl+Shift+V). Subscribed events and U.S. holidays are read-only in Meridian.

Subscriptions are imports for viewing and reminders. Meridian does not write edits back to Outlook or Canvas. Keep feed URLs private because some providers use secret URLs as access credentials.

## Notifications and Gmail drafts

Meridian uses Ubuntu's `notify-send` command for desktop alerts. A systemd user timer checks for reminders once a minute; another checks subscribed calendars every 15 minutes. The timers continue after you close the calendar window while you remain logged into your Ubuntu desktop. Since entries are encrypted, background services need the key cached after you unlock Meridian. After signing out or restarting, open and unlock Meridian again before alerts can resume. The computer must be awake, and Ubuntu notifications must be enabled.

Press `m` on an entry, enter one recipient address, then review and send the resulting draft in Gmail. Meridian opens the browser through `xdg-open` and fills in the subject and body with the entry details. It does not send the message automatically or create a calendar invitation.

## Encrypted storage, backup, and logs

By default, Meridian keeps its data in:

```text
~/.local/share/meridian/
```

If `XDG_DATA_HOME` is set, it uses `$XDG_DATA_HOME/meridian/` instead. The folder holds the encrypted calendar vault (`calendar.csv.enc`), the password salt, lock files, setup state, and daily troubleshooting logs. Logs older than 30 days are removed.

The program serializes its CSV tables in memory, places them in a ZIP container, and encrypts the container with AES-GCM. The item table stores weekday selections in the `repeat_days` column, inside that encrypted vault. The vault file is encrypted; opening it with a text editor will not reveal the CSV rows. The password is processed with scrypt to derive the encryption key. A fresh random nonce is generated for each save. The salt is stored beside the vault and is not the password. Keep the password and a backup safe: Meridian cannot decrypt a vault without the correct password.

Backups are ZIP files containing the encrypted vault and salt. Restoring requires the same calendar password and an empty Meridian data folder. The backup ZIP is not a second layer of encryption; the calendar vault inside it remains encrypted.

## How the important code works

### Bash starts the embedded Python program

The file begins as a Bash script, then passes the Python source embedded after the here-document marker to Python 3:

```bash
exec "${MERIDIAN_PYTHON:-python3}" /dev/fd/3 "$@" 3<<'PY'
import argparse
import curses as c
import csv
# Python application continues here
```

This lets one file provide a simple Bash launch command while Python supplies the richer terminal UI and data handling.

### Password-based key and encrypted CSV vault

Meridian derives a key from the password with scrypt. `CsvStore.save()` first writes the CSV tables into an in-memory ZIP, then encrypts those bytes. The essential encryption step is:

```python
nonce = os.urandom(12)
write_private(
    VAULT,
    VAULT_HEADER + nonce + self.cipher.encrypt(
        nonce, output.getvalue(), VAULT_HEADER
    ),
)
```

`AESGCM` authenticates the encrypted content as well as concealing it. A wrong password or altered file fails authentication instead of returning untrusted rows. The code creates the per-user data directory with restrictive permissions and writes vault files through private temporary files before replacing them.

The password-to-key step uses Python's `hashlib.scrypt` with a random salt stored beside the vault:

```python
return hashlib.scrypt(
    password.encode(), salt=salt,
    n=2**17, r=8, p=1,
    maxmem=192*1024*1024, dklen=32,
)
```

### Weekday-based recurrence

The Repeat field selects the cadence. For daily and weekly patterns, `parse_repeat_days()` normalizes weekday names, then the date generator includes only selected weekdays. Every-two-weeks uses the same selection but keeps dates in alternating calendar weeks.

```python
weekday_repeat = frequency in ("Daily", "Weekly", "Every two weeks")
selected_days = set(parse_repeat_days(repeat_days)) if weekday_repeat else set()
on_selected_day = (
    not weekday_repeat or day.weekday() in selected_days
    and (frequency != "Every two weeks" or weeks_from_start % 2 == 0)
)
if on_selected_day:
    result.append(day)
```

### One-minute reminder timer

Meridian installs a service and a timer for reminder checks. The timer repeats after the one-shot service finishes:

```ini
[Timer]
OnActiveSec=5s
OnUnitInactiveSec=1min
AccuracySec=1s
```

When a reminder is due, the application calls the desktop notification command:

```python
subprocess.run([
    "notify-send", "-a", "Meridian",
    "--", title, escape(body),
], check=False, timeout=10)
```

A sent-reminder record prevents the same alert from appearing again on every timer pass.

### Pasting an Outlook or Canvas feed URL

The feed dialog temporarily enables terminal bracketed-paste mode. When a paste arrives, Meridian strips the terminal markers and inserts the URL into the focused field. The UI caps pasted values at 4,096 characters.

```python
sys.stdout.write("\x1b[?2004h")  # Enable bracketed paste while the dialog is open.
...
pasted = read_bracketed_paste(window)
if pasted is not None and focus:
    fields[focus-1] = (fields[focus-1]+pasted)[:4096]
```

The dialog disables bracketed-paste mode when it closes.

### Feed and notification setup

During first-run setup, Meridian checks for the required commands and Python modules. It creates a virtual environment under the Meridian data folder and enables two systemd user timers: notifications every minute and feed refresh every 15 minutes. Feeds use `icalendar` to parse iCalendar data and `recurring-ical-events` to expand recurring feed entries.

## Dependencies and links

Meridian checks and installs most requirements on Ubuntu. Network access is needed the first time Python packages are installed. Package version limits below match the installer in Meridian 1.6.5.

| Dependency | Used for | Install/source |
|---|---|---|
| Bash | Launches the single-file app | [GNU Bash manual](https://www.gnu.org/software/bash/manual/bash.html) |
| Python 3 | Terminal UI, files, dates, encryption, feeds | [Python documentation](https://docs.python.org/3/) |
| `python3-venv` | Creates Meridian's isolated Python environment when venv support is missing | [Ubuntu package](https://packages.ubuntu.com/search?keywords=python3-venv) |
| `cryptography` (`>=43`) | AES-GCM encrypted vault | [Authenticated encryption docs](https://cryptography.io/en/latest/hazmat/primitives/aead/) · [PyPI](https://pypi.org/project/cryptography/) |
| `icalendar` (`>=6,<8`) | Reads iCalendar feed files | [Documentation](https://icalendar.readthedocs.io/en/latest/) · [PyPI](https://pypi.org/project/icalendar/) |
| `recurring-ical-events` (`>=3,<4`) | Reads recurring items from subscribed calendars | [PyPI](https://pypi.org/project/recurring-ical-events/) |
| `libnotify-bin` (`notify-send`) | Ubuntu desktop notifications | [Ubuntu package](https://packages.ubuntu.com/libnotify-bin) · [notify-send manual](https://manpages.ubuntu.com/manpages/noble/man1/notify-send.1.html) |
| `systemd` user services | Runs background reminder and feed timers | [systemd timer manual](https://freedesktop.org/software/systemd/man/latest/systemd.timer.html) |
| `xdg-utils` (`xdg-open`) | Opens Gmail drafts in the default browser | [Ubuntu package](https://packages.ubuntu.com/search?keywords=xdg-utils) |
| `sqlcipher3-binary` (`>=0.5,<1`) | Optional migration from an older encrypted SQLite Meridian vault | [PyPI](https://pypi.org/project/sqlcipher3-binary/) |

`xdg-open` is used by the Gmail action but is not installed by Meridian's automatic dependency check. If the command is missing, install it with `sudo apt install xdg-utils`. The SQLCipher package is only needed when upgrading a legacy encrypted SQLite calendar; the current calendar store is encrypted CSV.

## Revision history

| Version | Change |
|---|---|
| 1.6.5 | Accept pasted calendar feed URLs in the Outlook/Canvas subscription dialog. |
| 1.6.4 | Add daily, weekly, monthly, and annual recurrence choices with weekday selection. |
| 1.6.3 | Use up/down arrows to change selected entries while Agenda or Details has focus. |
| 1.6.2 | Start weeks on Sunday. |
| 1.6.1 | Match the shades in the framed header. |
| 1.6.0 | Add planning tools, entry actions, Gmail drafts, and encrypted backup/restore. |
| 1.5.4 | Enlarge the framed console header. |
| 1.5.3 | Enlarge the calendar and stack the feed and details panels. |
| 1.5.2 | Add an inset header, equal-size main panels, and Tab navigation. |
| 1.5.1 | Add entry grids, scrolling day cells, and panel padding. |
| 1.5.0 | Add the unified entry form and refine the console style. |
| 1.4.5 | Expand calendar panels to 98 percent of the usable terminal area. |
| 1.4.4 | Scale calendar and grid panels to 90 percent of the terminal. |
| 1.4.3 | Center the console panels and restyle the background and bars. |
| 1.4.2 | Display search results in a five-column grid. |
| 1.4.1 | Add the Outlook and Canvas calendar feed dialog. |
| 1.4.0 | Add the teal header and footer, entry tags, and calendar search. |
| 1.3.1 | Accept month-day-year dates and AM/PM times. |
| 1.3.0 | Add the bordered calendar, recurring entries, and responsive startup. |
| 1.2.0 | Store calendar data in encrypted CSV files. |
| 1.1.0 | Encrypt local calendar data and require a password. |
| 1.0.1 | Install missing dependencies on first launch. |
| 1.0.0 | Initial release with calendar, tasks, feeds, and desktop alerts. |

**Authorship:** Teo Espero  
**License:** No separate license file is included with this script. Check the project owner before redistributing it.
