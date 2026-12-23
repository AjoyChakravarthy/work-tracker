# Work Tracker

A small desktop widget for Windows that tracks how many hours you work each day,
alerts you when you reach your target, and records how long each app was running
and in focus.

It is a single PowerShell script using the PowerShell 5.1 and WPF that ship with
Windows 10 and 11. There is nothing to install and nothing leaves your computer.

<p align="center">
  <img src="docs/widget-working.png" alt="The widget while working" width="320">
</p>

## Contents

- [Quick start](#quick-start)
- [How to use it](#how-to-use-it)
- [How it works](#how-it-works)
- [Settings](#settings)
- [Your data](#your-data)
- [Limitations](#limitations)

## Quick start

1. Download or clone this repository to any folder.
2. Double-click `Start-WorkTracker.vbs`. The widget starts with no console window.
3. To start it automatically at every Windows login, run this once from the folder:

   ```powershell
   powershell -ExecutionPolicy Bypass -File install-startup.ps1
   ```

   Undo it with `install-startup.ps1 -Remove`.

To quit, right-click the clock icon in the system tray and choose **Quit**.

## How to use it

### 1. Start your day

When the tracker starts, it greets you and asks for today's target. The timer does
not run until you press **Start work**. **Not now** leaves it stopped; press **Start**
on the widget when you are ready.

<p align="center">
  <img src="docs/greeting.png" alt="Start your work window" width="400">
</p>

If the tracker restarts mid-day, the greeting says "Welcome back" and continues from
the hours already recorded.

### 2. Read the widget

| Part | Meaning |
|---|---|
| Status dot | **Active** (green), **Agents working** (blue), **Paused** / **Not started** (amber), **Idle** / **Locked** (gray) |
| Big number | Time worked today, next to your target |
| Bar and line below | Progress to the target and time remaining |
| Started / Stopped | When work first counted today, and when it last counted. Shows **Working now** while the timer runs |
| This week | Hours worked this week against the weekly target, with time left. The bar is blue and turns green when the weekly target is met |
| Apps today | Every app open or used today. **Running** is how long it was open; **In focus** is how long it was the window you were using. Closed apps are dimmed |
| Day / Week boxes | Daily and weekly targets in hours. Type `8`, `7.5` or `7:30` and press Enter. A weekly target of `0` turns it off |

The widget sits on the desktop behind your other windows. Drag it anywhere; it
remembers its position. Its taskbar button shows the current time on hover and fills
up as a progress bar.

### 3. Take a break or stop

Press **Pause** and the timer stops; the widget shows when you stopped. Press
**Resume** to continue. You do not have to pause for short breaks: the timer also
stops by itself after 5 minutes without keyboard or mouse input, and when you lock
the screen.

<p align="center">
  <img src="docs/widget-paused.png" alt="The widget while paused" width="310">
</p>

### 4. Reach your target

You get a Windows notification at 90% of the target, and another with a sound at
100%. The widget turns red and comes to the front, and it reminds you every 15
minutes for as long as you keep working.

The weekly target works alongside it: you get one notification when the week's
total reaches the weekly target, and the weekly line turns green.

<p align="center">
  <img src="docs/widget-target-reached.png" alt="The widget after the target is reached" width="310">
</p>

### 5. Look back

**History** lists the last 30 days: start and stop times, hours worked (green when the
target was met), the pinned apps, and the most-used apps of each day.

<p align="center">
  <img src="docs/history.png" alt="History window" width="900">
</p>

### Other controls

- **Hide** minimizes the widget to the taskbar until you click its taskbar button.
- **Reset** clears today's totals. It warns you first, **No** is the default answer,
  and the erased day is copied to `data\reset-backups.jsonl`.
- The **tray icon** shows the time on hover. Double-click it to show or hide the
  widget; right-click for Pause, History and Quit.

## How it works

Every 5 seconds the tracker asks Windows a few questions and adds those 5 seconds to
the right counters.

**Are you working?**

- It reads the time of the last keyboard or mouse input. Within the idle threshold
  (5 minutes by default) you count as present, and the time counts as work.
- A locked screen never counts as work, even if agents are still running.
- While you are idle with the screen unlocked, time still counts if a background-work process is
  busy. By default that is `claude` (Claude Code): the tracker compares each process's
  CPU time between checks, and at least 2% of a core within the last 60 seconds counts
  as busy. This is how agent work is credited while you are away from the keyboard.
- Nothing counts while paused, before you press Start, or while the PC sleeps. A gap
  of more than 30 seconds between checks is treated as sleep and discarded.

**Which apps?**

- Every app with a real window open (minimized included) gets running time.
- The app that owns the foreground window gets in-focus time, only while you are present.
- Pinned apps are matched by process name instead, so they are tracked even without
  a window of their own.

**Saving**

- Today's record is written to `data\YYYY-MM.json` every 15 seconds and on quit, pause,
  target changes and alerts. It is also written the moment the PC goes to sleep or
  hibernates, and when Windows shuts down, restarts or signs out. A crash or power
  cut loses at most 15 seconds.
- At midnight the day is closed and a new one starts.
- The weekly total is the saved days of the current week plus today's live time. The
  week starts on Monday unless `weekStartsOn` says otherwise.

**Staying on the desktop**

- The widget is a normal window pushed behind all others. "Show desktop" (Win+D)
  minimizes every window, so the tracker checks for that and puts the widget back
  without taking focus.

## Settings

`config.json` is created next to the script on first run. Edit it and restart the widget.

| Setting | Default | Meaning |
|---|---|---|
| `targetHours` | `8` | Daily target; also set from the widget |
| `weeklyTargetHours` | `40` | Weekly target; also set from the widget. `0` turns it off |
| `weekStartsOn` | `Monday` | First day of the week, e.g. `Sunday` |
| `idleMinutes` | `5` | Minutes without input before you count as away |
| `tickSeconds` | `5` | How often the tracker checks |
| `warnAtPercent` | `90` | Early heads-up; `0` turns it off |
| `overtimeReminderMinutes` | `15` | Repeat reminder after the target; `0` turns it off |
| `sound` | `true` | Play a sound with alerts |
| `alwaysOnTop` | `false` | `true` floats the widget above all windows |
| `trackAllApps` | `true` | `false` tracks only the pinned apps |
| `apps` | Herdr, Claude | Pinned apps: a display name and the process names that belong to it |
| `backgroundWork` | `claude`, 2%, 60 s | Which processes count as work while you are idle with the screen unlocked, and how busy they must be |

Example of pinning another app:

```json
"apps": [
  { "name": "Herdr",  "processes": ["herdr-app"] },
  { "name": "Claude", "processes": ["claude"] },
  { "name": "VS Code", "processes": ["Code"] }
]
```

## Your data

Everything stays in the `data` folder next to the script. The tracker makes no
network connections.

- `data\YYYY-MM.json` - one record per day: worked seconds, start and stop times,
  target, and per-app running and in-focus seconds.
- `data\reset-backups.jsonl` - days erased with Reset.
- `data\error.log` - only created if something goes wrong.

`config.json` and `data\` are listed in `.gitignore`, so they are never committed.

## Limitations

- Windows only.
- The first minutes after you walk away still count, until the idle threshold passes.
- Claude Code runs inside a terminal, so its in-focus time is credited to the terminal
  app; only its running time and background work are tracked under Claude.
- With Do Not Disturb on, Windows hides the notification; the widget still turns red.
- Clicking the wallpaper brings the widget in front of other open windows until you
  click back into an app.
