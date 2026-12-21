# Work Tracker

A small desktop widget for Windows that tracks how many hours you work each day,
alerts you when you reach your target, and records how long each app was running
and in focus. It runs on the PowerShell 5.1 that ships with Windows; nothing to install.

## Run it

- Double-click `Start-WorkTracker.vbs` (starts the widget with no console window).
- To start it at every login: `powershell -ExecutionPolicy Bypass -File install-startup.ps1`
  (undo with `-Remove`).

## What it does

- Greets you at startup; the timer begins when you press **Start work**.
- Counts work time while you are active (keyboard or mouse within the idle threshold).
- While you are away or the screen is locked, time still counts if a Claude agent is busy.
- Shows start and stop times, time remaining, and a per-app list of running / in-focus time.
- Notifies you at 90% and 100% of the daily target, then every 15 minutes of overtime.
- Sits on the desktop behind other windows, with a taskbar button that shows the time on hover.
- **History** shows the last 30 days. **Reset** asks first and keeps a backup of the erased day.

## Files

- `WorkTracker.ps1` - the widget and tracking loop.
- `config.json` - created on first run: target hours, idle threshold, alert timing, pinned apps,
  background-work detection, `alwaysOnTop`.
- `data\YYYY-MM.json` - daily totals, saved every minute. `data\reset-backups.jsonl` - days erased by Reset.

`config.json` and `data\` are personal and are not committed.
