# Work Hours Tracker - a small always-on-top widget for Windows.
# Tracks active work time against a daily target and records how long
# selected apps (Herdr, Claude, ...) were running and in focus.
# Runs on the PowerShell 5.1 that ships with Windows. Keep this file ASCII-only.

param(
    [string]$DataRoot,           # testing: use another folder for config.json and data\
    [string]$SnapshotPath,       # testing: save a PNG of the widget before exiting
    [int]$ExitAfterSeconds = 0,  # testing: quit automatically after this many seconds
    [switch]$NoGreeting          # skip the "start your work" window and begin tracking at once
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Windows.Forms, System.Drawing

Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class WtNative {
    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint GetTickCount();
    [DllImport("shell32.dll")] static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string id);

    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

    // Pushes a window behind all others so it sits on the desktop (no move, no resize, no activate).
    public static void SendToBottom(IntPtr hWnd) { SetWindowPos(hWnd, new IntPtr(1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010); }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, System.Text.StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);

    // True while the desktop itself has focus (Win+D / Show desktop, or a click on the wallpaper).
    public static bool DesktopIsForeground() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return false;
        System.Text.StringBuilder sb = new System.Text.StringBuilder(64);
        GetClassName(h, sb, 64);
        string c = sb.ToString();
        return c == "Progman" || c == "WorkerW";
    }
    // Un-minimizes if needed and lifts the window above the desktop without taking focus.
    public static void ShowOnDesktop(IntPtr hWnd) {
        if (IsIconic(hWnd)) ShowWindow(hWnd, 4);
        uint f = 0x0001 | 0x0002 | 0x0010;
        SetWindowPos(hWnd, new IntPtr(-1), 0, 0, 0, 0, f);
        SetWindowPos(hWnd, new IntPtr(-2), 0, 0, 0, 0, f);
    }

    delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr hWnd, int index);
    [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr hWnd, uint cmd);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out int value, int size);

    // Process ids that own a real application window (what Alt+Tab would list), minimized or not.
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder s, int n);
    static string TitleOf(IntPtr h) {
        System.Text.StringBuilder sb = new System.Text.StringBuilder(128);
        GetWindowText(h, sb, 128);
        return sb.ToString();
    }
    public static string ForegroundTitle() { return TitleOf(GetForegroundWindow()); }

    // One "pid<TAB>title" entry per real application window.
    public static string[] AppWindows() {
        System.Collections.Generic.List<string> pids = new System.Collections.Generic.List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            if (!IsWindowVisible(h) || GetWindowTextLength(h) == 0) return true;
            int ex = GetWindowLong(h, -20);
            bool appWindow = (ex & 0x00040000) != 0;
            if ((ex & 0x00000080) != 0 && !appWindow) return true;                 // tool window
            if (GetWindow(h, 4) != IntPtr.Zero && !appWindow) return true;         // owned dialog/popup
            int cloaked = 0;
            DwmGetWindowAttribute(h, 14, out cloaked, 4);
            if (cloaked != 0) return true;                                         // hidden store app
            System.Text.StringBuilder sb = new System.Text.StringBuilder(64);
            GetClassName(h, sb, 64);
            string c = sb.ToString();
            if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd") return true;
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pid != 0) pids.Add(pid.ToString() + "\t" + TitleOf(h));
            return true;
        }, IntPtr.Zero);
        return pids.ToArray();
    }

    // Gives the widget its own taskbar button instead of grouping with PowerShell windows.
    public static void SetAppId(string id) { SetCurrentProcessExplicitAppUserModelID(id); }

    // Seconds since the last keyboard or mouse input.
    public static double IdleSeconds() {
        LASTINPUTINFO lii = new LASTINPUTINFO();
        lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref lii)) return 0;
        uint diff = unchecked(GetTickCount() - lii.dwTime);
        return diff / 1000.0;
    }
    public static int ForegroundPid() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        return (int)pid;
    }
    // While the screen is locked the input desktop belongs to Winlogon and cannot be opened.
    public static bool IsLocked() {
        IntPtr h = OpenInputDesktop(0, false, 0x0100);
        if (h == IntPtr.Zero) return true;
        CloseDesktop(h);
        return false;
    }
}
"@

# ---------------------------------------------------------------- paths

$script:Root = if ($DataRoot) { $DataRoot } else { $PSScriptRoot }
$script:ConfigPath = Join-Path $script:Root 'config.json'
$script:DataDir = Join-Path $script:Root 'data'
if (-not (Test-Path $script:DataDir)) { New-Item -ItemType Directory -Force $script:DataDir | Out-Null }

$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Log($msg) {
    try {
        $line = "{0}  {1}`r`n" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg
        [System.IO.File]::AppendAllText((Join-Path $script:DataDir 'error.log'), $line, $script:Utf8)
    } catch { }
}

function Write-TextFile($path, $text) {
    $tmp = "$path.tmp"
    [System.IO.File]::WriteAllText($tmp, $text, $script:Utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# ---------------------------------------------------------------- single instance

$script:Mutex = $null
if (-not $DataRoot) {
    $created = $false
    $script:Mutex = New-Object System.Threading.Mutex($true, 'Local\WorkHoursTrackerWidget', [ref]$created)
    if (-not $created) { exit }
}

# ---------------------------------------------------------------- config

$script:Config = [ordered]@{
    targetHours             = 8
    weeklyTargetHours       = 40       # 0 turns the weekly target off
    weekStartsOn            = 'Monday'
    idleMinutes            = 5
    tickSeconds             = 5
    warnAtPercent           = 90
    overtimeReminderMinutes = 15
    sound                   = $true
    windowLeft              = $null
    windowTop               = $null
    alwaysOnTop             = $false   # false: widget sits on the desktop behind other windows
    trackAllApps            = $true    # false: only the pinned apps listed under "apps" are tracked
    # While you are idle (screen not locked), time still counts as work if one of these
    # processes is busy: using at least cpuPercent of a core within the last graceSeconds.
    # A locked screen never counts.
    backgroundWork          = [ordered]@{
        enabled      = $true
        processes    = @('claude')
        cpuPercent   = 2
        graceSeconds = 60
    }
    apps                   = @(
        [ordered]@{ name = 'Herdr';  processes = @('herdr-app') },
        [ordered]@{ name = 'Claude'; processes = @('claude') }
    )
}

function Save-Config {
    try { Write-TextFile $script:ConfigPath ($script:Config | ConvertTo-Json -Depth 5) }
    catch { Write-Log "Save-Config: $_" }
}

function Read-Config {
    if (-not (Test-Path $script:ConfigPath)) { Save-Config; return }
    try {
        $json = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
        foreach ($key in @($script:Config.Keys)) {
            if ($key -eq 'apps') { continue }
            $prop = $json.PSObject.Properties[$key]
            if ($prop -and $null -ne $prop.Value) { $script:Config[$key] = $prop.Value }
        }
        if ($json.PSObject.Properties['apps']) {
            $apps = @()
            foreach ($a in @($json.apps)) {
                if (-not $a.name) { continue }
                $procs = @(@($a.processes) | Where-Object { $_ } | ForEach-Object { ([string]$_) -replace '\.exe$', '' })
                $apps += [ordered]@{ name = [string]$a.name; processes = $procs }
            }
            $script:Config.apps = $apps
        }
    } catch {
        Write-Log "Read-Config (using defaults): $_"
    }
}

Read-Config
if ([double]$script:Config.tickSeconds -lt 1) { $script:Config.tickSeconds = 1 }

# ---------------------------------------------------------------- daily data

function ConvertTo-Hash($o) {
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = ConvertTo-Hash $p.Value }
        return $h
    }
    return $o
}

function Get-MonthPath($monthKey) { Join-Path $script:DataDir "$monthKey.json" }

function Read-Month($monthKey) {
    $path = Get-MonthPath $monthKey
    if (-not (Test-Path $path)) { return [ordered]@{} }
    try {
        $h = ConvertTo-Hash (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
        if ($null -eq $h) { return [ordered]@{} }
        return $h
    } catch {
        Write-Log "Read-Month $monthKey unreadable, kept as .bad: $_"
        try { Move-Item -LiteralPath $path -Destination "$path.bad" -Force } catch { }
        return [ordered]@{}
    }
}

function Get-Num($h, $key) {
    if ($h -and $h.Contains($key) -and $null -ne $h[$key]) { return [double]$h[$key] }
    return 0.0
}

# First day of the week that contains $date, honouring weekStartsOn.
function Get-WeekStart($date) {
    $first = [System.DayOfWeek]::Monday
    try { $first = [System.DayOfWeek][string]$script:Config.weekStartsOn } catch { }
    $back = (([int]$date.DayOfWeek - [int]$first) + 7) % 7
    return $date.Date.AddDays(-$back)
}

# Adds up the days of this week before today, so the weekly total is that plus today's live time.
function Update-WeekPrior {
    $todayDate = [DateTime]::ParseExact($script:Today.date, 'yyyy-MM-dd', $script:Inv)
    $sum = 0.0
    $alerted = [bool]$script:Today.weekAlerted
    $months = @{}
    $d = Get-WeekStart $todayDate
    while ($d -lt $todayDate) {
        $mk = $d.ToString('yyyy-MM', $script:Inv)
        if (-not $months.ContainsKey($mk)) { $months[$mk] = if ($mk -eq $script:MonthKey) { $script:Month } else { Read-Month $mk } }
        $key = $d.ToString('yyyy-MM-dd', $script:Inv)
        if ($months[$mk].Contains($key)) {
            $rec = $months[$mk][$key]
            $sum += Get-Num $rec 'workedSec'
            if ($rec.Contains('weekAlerted') -and $rec['weekAlerted']) { $alerted = $true }
        }
        $d = $d.AddDays(1)
    }
    $script:WeekPriorSec = $sum
    $script:WeekAlerted = $alerted
}

function Start-Day($dateKey) {
    $monthKey = $dateKey.Substring(0, 7)
    $script:MonthKey = $monthKey
    $script:Month = Read-Month $monthKey
    $rec = $null
    if ($script:Month.Contains($dateKey)) { $rec = $script:Month[$dateKey] }

    $today = @{
        date         = $dateKey
        workedSec    = Get-Num $rec 'workedSec'
        backgroundSec = Get-Num $rec 'backgroundSec'
        startedAt    = ''          # 'HH:mm' when work first counted today
        endedAt      = ''          # 'HH:mm' when work last counted today
        weekAlerted  = $false      # the weekly-target alert fired on this day
        targetHours  = [double]$script:Config.targetHours
        warned       = $false
        alerted      = $false
        lastRemindAt = Get-Num $rec 'lastRemindAt'
        apps         = @{}
    }
    if ($rec) {
        if ($rec.Contains('targetHours') -and $null -ne $rec['targetHours']) { $today.targetHours = [double]$rec['targetHours'] }
        if ($rec.Contains('startedAt') -and $rec['startedAt']) { $today.startedAt = [string]$rec['startedAt'] }
        if ($rec.Contains('endedAt') -and $rec['endedAt']) { $today.endedAt = [string]$rec['endedAt'] }
        if ($rec.Contains('weekAlerted')) { $today.weekAlerted = [bool]$rec['weekAlerted'] }
        $today.warned = [bool]$rec['warned']
        $today.alerted = [bool]$rec['alerted']
        if ($rec.Contains('apps') -and $rec['apps']) {
            foreach ($name in @($rec['apps'].Keys)) {
                $today.apps[$name] = @{
                    runningSec = Get-Num $rec['apps'][$name] 'runningSec'
                    focusSec   = Get-Num $rec['apps'][$name] 'focusSec'
                }
            }
        }
    }
    foreach ($app in $script:Config.apps) {
        if (-not $today.apps.ContainsKey($app.name)) { $today.apps[$app.name] = @{ runningSec = 0.0; focusSec = 0.0 } }
    }
    $script:Today = $today
    Update-WeekPrior
}

function Save-Today {
    try {
        $t = $script:Today
        $apps = [ordered]@{}
        foreach ($name in ($t.apps.Keys | Sort-Object)) {
            $apps[$name] = [ordered]@{
                runningSec = [int][Math]::Round($t.apps[$name].runningSec)
                focusSec   = [int][Math]::Round($t.apps[$name].focusSec)
            }
        }
        $script:Month[$t.date] = [ordered]@{
            workedSec    = [int][Math]::Round($t.workedSec)
            backgroundSec = [int][Math]::Round($t.backgroundSec)
            startedAt    = $t.startedAt
            endedAt      = $t.endedAt
            weekAlerted  = $t.weekAlerted
            targetHours  = $t.targetHours
            warned       = $t.warned
            alerted      = $t.alerted
            lastRemindAt = [int][Math]::Round($t.lastRemindAt)
            apps         = $apps
        }
        Write-TextFile (Get-MonthPath $script:MonthKey) ($script:Month | ConvertTo-Json -Depth 6)
        $script:LastSave = [DateTime]::UtcNow
    } catch {
        Write-Log "Save-Today: $_"
    }
}

# ---------------------------------------------------------------- formatting

function Format-Dur($sec) {
    $m = [int][Math]::Floor([Math]::Max(0, [double]$sec) / 60)
    return ('{0}h {1:00}m' -f [int][Math]::Floor($m / 60), ($m % 60))
}

# 'HH:mm' -> '9:42 AM'
function Format-Clock($hhmm) {
    if (-not $hhmm) { return '' }
    try { return ([DateTime]::ParseExact([string]$hhmm, 'HH:mm', $script:Inv)).ToString('h:mm tt', $script:Inv) } catch { return [string]$hhmm }
}

function Format-Target($hours) {
    $m = [int][Math]::Round([double]$hours * 60)
    if ($m % 60 -eq 0) { return ('{0}h' -f ($m / 60)) }
    return ('{0}h {1:00}m' -f [int][Math]::Floor($m / 60), ($m % 60))
}

function Get-Brush($hex) { (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex) }

# ---------------------------------------------------------------- widget window

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Work Tracker" Width="320" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="False" ShowInTaskbar="True" ResizeMode="CanMinimize"
        FontFamily="Segoe UI" UseLayoutRounding="True">
  <Window.TaskbarItemInfo>
    <TaskbarItemInfo/>
  </Window.TaskbarItemInfo>
  <Window.Resources>
    <Style x:Key="Flat" TargetType="Button">
      <Setter Property="Foreground" Value="#D5DBE3"/>
      <Setter Property="Background" Value="#1FFFFFFF"/>
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="Padding" Value="9,3"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="B" Background="{TemplateBinding Background}" CornerRadius="5" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="B" Property="Background" Value="#40FFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border x:Name="Root" CornerRadius="10" Background="#F5171B22" BorderBrush="#30FFFFFF" BorderThickness="1" Padding="14,10,14,12">
    <StackPanel>
      <DockPanel LastChildFill="False">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Ellipse x:Name="Dot" Width="8" Height="8" Fill="#4ADE80" VerticalAlignment="Center"/>
          <TextBlock x:Name="TxtState" Text="Active" Foreground="#9AA4B2" FontSize="11" Margin="6,0,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <Button x:Name="BtnHide" DockPanel.Dock="Right" Style="{StaticResource Flat}" Content="Hide" Margin="5,0,0,0" ToolTip="Minimize to the taskbar"/>
        <Button x:Name="BtnHistory" DockPanel.Dock="Right" Style="{StaticResource Flat}" Content="History"/>
      </DockPanel>

      <StackPanel Orientation="Horizontal" Margin="0,6,0,0">
        <TextBlock x:Name="TxtWorked" Text="0h 00m" Foreground="White" FontSize="30" FontWeight="SemiBold"/>
        <TextBlock x:Name="TxtTarget" Text="/ 8h" Foreground="#9AA4B2" FontSize="14" Margin="7,0,0,6" VerticalAlignment="Bottom"/>
      </StackPanel>

      <Grid Height="6" Margin="0,4,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition x:Name="BarFillCol" Width="0*"/>
          <ColumnDefinition x:Name="BarRestCol" Width="1*"/>
        </Grid.ColumnDefinitions>
        <Border Grid.ColumnSpan="2" Background="#26FFFFFF" CornerRadius="3"/>
        <Border x:Name="BarFill" Grid.Column="0" Background="#4ADE80" CornerRadius="3"/>
      </Grid>
      <TextBlock x:Name="TxtRemain" Text="" Foreground="#C3CAD4" FontSize="12" Margin="0,6,0,0"/>
      <DockPanel Margin="0,4,0,0" LastChildFill="False">
        <TextBlock x:Name="TxtStarted" Text="" Foreground="#9AA4B2" FontSize="12" ToolTip="When work first counted today"/>
        <TextBlock x:Name="TxtEnded" DockPanel.Dock="Right" Text="" Foreground="#9AA4B2" FontSize="12" ToolTip="When work last counted today"/>
      </DockPanel>

      <DockPanel Margin="0,12,0,0" LastChildFill="False">
        <TextBlock Text="This week" Foreground="#9AA4B2" FontSize="12"/>
        <TextBlock x:Name="TxtWeek" DockPanel.Dock="Right" Text="" Foreground="#E6EAF0" FontSize="12"/>
      </DockPanel>
      <Grid Height="4" Margin="0,5,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition x:Name="WeekFillCol" Width="0*"/>
          <ColumnDefinition x:Name="WeekRestCol" Width="1*"/>
        </Grid.ColumnDefinitions>
        <Border Grid.ColumnSpan="2" Background="#26FFFFFF" CornerRadius="2"/>
        <Border x:Name="WeekFill" Grid.Column="0" Background="#60A5FA" CornerRadius="2"/>
      </Grid>

      <Border Height="1" Background="#22FFFFFF" Margin="0,10,0,8"/>

      <ScrollViewer x:Name="AppsScroll" MaxHeight="250" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
        <Grid x:Name="AppsGrid">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
        </Grid>
      </ScrollViewer>

      <Border Height="1" Background="#22FFFFFF" Margin="0,8,0,10"/>

      <DockPanel LastChildFill="False">
        <TextBlock Text="Day" Foreground="#9AA4B2" FontSize="12" VerticalAlignment="Center" ToolTip="Daily target in hours"/>
        <TextBox x:Name="TxtTargetInput" Width="40" Margin="6,0,10,0" Padding="3,2" FontSize="12"
                 Background="#22FFFFFF" Foreground="White" CaretBrush="White" BorderBrush="#40FFFFFF"
                 TextAlignment="Center" VerticalAlignment="Center" ToolTip="Daily target in hours, e.g. 8, 7.5 or 7:30. Press Enter to apply."/>
        <TextBlock Text="Week" Foreground="#9AA4B2" FontSize="12" VerticalAlignment="Center" ToolTip="Weekly target in hours"/>
        <TextBox x:Name="TxtWeekInput" Width="40" Margin="6,0,0,0" Padding="3,2" FontSize="12"
                 Background="#22FFFFFF" Foreground="White" CaretBrush="White" BorderBrush="#40FFFFFF"
                 TextAlignment="Center" VerticalAlignment="Center" ToolTip="Weekly target in hours, e.g. 40. Press Enter to apply. 0 turns it off."/>
        <Button x:Name="BtnReset" DockPanel.Dock="Right" Style="{StaticResource Flat}" Content="Reset" Margin="5,0,0,0" ToolTip="Reset today's totals"/>
        <Button x:Name="BtnPause" DockPanel.Dock="Right" Style="{StaticResource Flat}" Content="Pause"/>
      </DockPanel>
    </StackPanel>
  </Border>
</Window>
'@

# Slim, dark scrollbars that match the widget (used by the app list and the History window).
[xml]$scrollXaml = @'
<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">
  <Style x:Key="WtThumb" TargetType="Thumb">
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Thumb">
          <Border x:Name="T" Background="#45FFFFFF" CornerRadius="3"/>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="#75FFFFFF"/></Trigger>
            <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="#4ADE80"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="WtPage" TargetType="RepeatButton">
    <Setter Property="Focusable" Value="False"/>
    <Setter Property="IsTabStop" Value="False"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style TargetType="ScrollBar">
    <Setter Property="Width" Value="6"/>
    <Setter Property="MinWidth" Value="6"/>
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ScrollBar">
          <Border Background="#14FFFFFF" CornerRadius="3">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageUpCommand" Style="{StaticResource WtPage}"/></Track.DecreaseRepeatButton>
              <Track.Thumb><Thumb Style="{StaticResource WtThumb}"/></Track.Thumb>
              <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageDownCommand" Style="{StaticResource WtPage}"/></Track.IncreaseRepeatButton>
            </Track>
          </Border>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
    <Style.Triggers>
      <Trigger Property="Orientation" Value="Horizontal">
        <Setter Property="Width" Value="Auto"/>
        <Setter Property="MinWidth" Value="0"/>
        <Setter Property="Height" Value="6"/>
        <Setter Property="MinHeight" Value="6"/>
        <Setter Property="Template">
          <Setter.Value>
            <ControlTemplate TargetType="ScrollBar">
              <Border Background="#14FFFFFF" CornerRadius="3">
                <Track x:Name="PART_Track">
                  <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageLeftCommand" Style="{StaticResource WtPage}"/></Track.DecreaseRepeatButton>
                  <Track.Thumb><Thumb Style="{StaticResource WtThumb}"/></Track.Thumb>
                  <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageRightCommand" Style="{StaticResource WtPage}"/></Track.IncreaseRepeatButton>
                </Track>
              </Border>
            </ControlTemplate>
          </Setter.Value>
        </Setter>
      </Trigger>
    </Style.Triggers>
  </Style>
</ResourceDictionary>
'@
function New-ScrollStyles { [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $scrollXaml)) }

try { [WtNative]::SetAppId('WorkHoursTracker.Widget') } catch { }
$window = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$window.Resources.MergedDictionaries.Add((New-ScrollStyles))
$ui = @{}
foreach ($n in 'Root', 'Dot', 'TxtState', 'BtnHide', 'BtnHistory', 'TxtWorked', 'TxtTarget', 'BarFillCol', 'BarRestCol',
    'BarFill', 'TxtRemain', 'TxtStarted', 'TxtEnded', 'AppsGrid', 'AppsScroll', 'TxtTargetInput', 'BtnReset', 'BtnPause',
    'TxtWeek', 'WeekFillCol', 'WeekRestCol', 'WeekFill', 'TxtWeekInput') {
    $ui[$n] = $window.FindName($n)
}

$script:Colors = @{
    green = Get-Brush '#4ADE80'
    blue  = Get-Brush '#60A5FA'
    amber = Get-Brush '#FBBF24'
    gray  = Get-Brush '#7B8594'
    red   = Get-Brush '#F87171'
    bg    = Get-Brush '#F5171B22'
    bgRed = Get-Brush '#F53A1518'
    muted = Get-Brush '#9AA4B2'
    text  = Get-Brush '#E6EAF0'
}

function Add-GridText($grid, $row, $col, $text, $brush, $size, $align) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $text
    $tb.Foreground = $brush
    $tb.FontSize = $size
    $tb.HorizontalAlignment = $align
    $tb.Margin = New-Object System.Windows.Thickness(0, 1, $(if ($col -eq 2) { 0 } else { 14 }), 1)
    if ($col -eq 0) { $tb.TextTrimming = 'CharacterEllipsis'; $tb.ToolTip = $text }
    [System.Windows.Controls.Grid]::SetRow($tb, $row)
    [System.Windows.Controls.Grid]::SetColumn($tb, $col)
    [void]$grid.Children.Add($tb)
    return $tb
}

# App rows: name, running time, in-focus time.
# Leave a gap between the list and its scrollbar whenever the scrollbar is showing.
$ui.AppsScroll.add_ScrollChanged({
    $gap = if ($ui.AppsScroll.ComputedVerticalScrollBarVisibility -eq 'Visible') { 10 } else { 0 }
    if ($ui.AppsGrid.Margin.Right -ne $gap) { $ui.AppsGrid.Margin = New-Object System.Windows.Thickness(0, 0, $gap, 0) }
})

# The list is rebuilt on every refresh: pinned apps from config.json first, then every
# other app seen today, most used first. Apps that are closed now are shown dimmed.
$script:RunningNow = @{}
$script:AppRowsKey = ''

function Get-AppOrder {
    $t = $script:Today
    $pinned = @($script:Config.apps | ForEach-Object { $_.name })
    $others = @($t.apps.Keys | Where-Object { $pinned -notcontains $_ } | Where-Object {
            $script:RunningNow.ContainsKey($_) -or $t.apps[$_].focusSec -gt 0 -or $t.apps[$_].runningSec -ge 60
        } | Sort-Object @{ Expression = { $t.apps[$_].focusSec }; Descending = $true },
        @{ Expression = { $t.apps[$_].runningSec }; Descending = $true }, @{ Expression = { $_ } })
    return @($pinned) + @($others)
}

function Update-AppRows {
    $t = $script:Today
    $grid = $ui.AppsGrid
    $names = @(Get-AppOrder)
    $key = ($names | ForEach-Object {
            $a = $t.apps[$_]
            '{0}|{1}|{2}|{3}' -f $_, [int][Math]::Floor($a.runningSec / 60), [int][Math]::Floor($a.focusSec / 60), $script:RunningNow.ContainsKey($_)
        }) -join ';'
    if ($key -eq $script:AppRowsKey) { return }      # nothing visible changed
    $script:AppRowsKey = $key

    $grid.Children.Clear()
    $grid.RowDefinitions.Clear()
    [void]$grid.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition))
    [void](Add-GridText $grid 0 0 "Apps today ($($names.Count))" $script:Colors.muted 10.5 'Left')
    [void](Add-GridText $grid 0 1 'Running' $script:Colors.muted 10.5 'Right')
    [void](Add-GridText $grid 0 2 'In focus' $script:Colors.muted 10.5 'Right')
    $r = 1
    foreach ($name in $names) {
        $a = $t.apps[$name]
        $brush = if ($script:RunningNow.ContainsKey($name)) { $script:Colors.text } else { $script:Colors.gray }
        [void]$grid.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition))
        [void](Add-GridText $grid $r 0 $name $brush 12 'Left')
        [void](Add-GridText $grid $r 1 (Format-Dur $a.runningSec) $brush 12 'Right')
        [void](Add-GridText $grid $r 2 (Format-Dur $a.focusSec) $brush 12 'Right')
        $r++
    }
}

# Maps a process to the app name shown in the list: the pinned name from config.json,
# else the program's own description (e.g. "Google Chrome"), else the process name.
$script:AppNameCache = @{}
function Get-AppName($proc, $title) {
    $pn = $proc.ProcessName
    if ($pn -eq 'ApplicationFrameHost' -and $title) {
        # Store apps (Settings, Calculator, ...) all share this host process; use the window title.
        $title = ([string]$title).Trim()
        if ($title.Length -gt 40) { $title = $title.Substring(0, 40) }
        return $title
    }
    if ($script:AppNameCache.ContainsKey($pn)) { return $script:AppNameCache[$pn] }
    $name = $null
    foreach ($app in $script:Config.apps) { if ($app.processes -contains $pn) { $name = $app.name; break } }
    if (-not $name) {
        try { $name = ([string]$proc.MainModule.FileVersionInfo.FileDescription).Trim() } catch { }
        if (-not $name) { $name = $pn }
        if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
    }
    $script:AppNameCache[$pn] = $name
    return $name
}

# ---------------------------------------------------------------- tray icon

function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 23, 27, 34))), 1, 1, 30, 30)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 74, 222, 128), 3)
    $g.DrawEllipse($pen, 3, 3, 26, 26)
    $g.DrawLine($pen, 16, 16, 16, 8)
    $g.DrawLine($pen, 16, 16, 22, 19)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = New-TrayIcon
try {
    $window.Icon = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($tray.Icon.Handle,
        [System.Windows.Int32Rect]::Empty, [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
} catch { }
$tray.Text = 'Work Tracker'
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miShow = $menu.Items.Add('Show / hide widget')
$miPause = $menu.Items.Add('Pause')
$miHistory = $menu.Items.Add('History')
[void]$menu.Items.Add('-')
$miQuit = $menu.Items.Add('Quit')
$tray.ContextMenuStrip = $menu
$tray.Visible = $true

# ---------------------------------------------------------------- state

$script:Started = [bool]$NoGreeting      # false until "Start work" is clicked
$script:Paused = -not $script:Started
$script:Quitting = $false
$script:State = 'Active'
$script:CpuPrev = @{}
$script:LastBusy = [DateTime]::MinValue
$script:LastTick = [DateTime]::UtcNow
$script:LastSave = [DateTime]::UtcNow
$script:MaxGap = [Math]::Max(30, [double]$script:Config.tickSeconds * 4)   # longer gaps mean sleep or a hang
Start-Day (Get-Date).ToString('yyyy-MM-dd')

function Show-Alert($title, $text) {
    try {
        if ($script:Config.sound) { [System.Media.SystemSounds]::Exclamation.Play() }
        $tray.ShowBalloonTip(10000, $title, $text, [System.Windows.Forms.ToolTipIcon]::Info)
        if (-not $window.IsVisible) { $window.Show() }
        if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
        # Bring the widget in front of everything so the alert is seen.
        $window.Topmost = $true
        if (-not $script:Config.alwaysOnTop) { $window.Topmost = $false }
    } catch { Write-Log "Show-Alert: $_" }
}

function Test-Alerts {
    $t = $script:Today
    $target = $t.targetHours * 3600
    if ($target -le 0) { return }

    if ($t.alerted -and $t.workedSec -lt $target) {
        # The target was raised after the alert fired.
        $t.alerted = $false
        $t.warned = ($t.workedSec -ge $target * [double]$script:Config.warnAtPercent / 100)
    }

    if (-not $t.alerted -and $t.workedSec -ge $target) {
        $t.alerted = $true
        $t.warned = $true
        $t.lastRemindAt = $t.workedSec
        Show-Alert 'Work target reached' ("You have worked {0} today. Target was {1}." -f (Format-Dur $t.workedSec), (Format-Target $t.targetHours))
        Save-Today
        return
    }

    $repeat = [double]$script:Config.overtimeReminderMinutes * 60
    if ($t.alerted -and $repeat -gt 0 -and ($t.workedSec - $t.lastRemindAt) -ge $repeat) {
        $t.lastRemindAt = $t.workedSec
        Show-Alert 'Still working' ("{0} over your {1} target." -f (Format-Dur ($t.workedSec - $target)), (Format-Target $t.targetHours))
        Save-Today
        return
    }

    $warnPct = [double]$script:Config.warnAtPercent
    if (-not $t.warned -and $warnPct -gt 0 -and $warnPct -lt 100 -and $t.workedSec -ge $target * $warnPct / 100) {
        $t.warned = $true
        Show-Alert 'Almost there' ("{0} left to reach your {1} target." -f (Format-Dur ($target - $t.workedSec)), (Format-Target $t.targetHours))
        Save-Today
    }
}

function Get-WeekSec { return ([double]$script:WeekPriorSec + $script:Today.workedSec) }

# One alert per week when the weekly target is reached.
function Test-WeekAlert {
    $target = [double]$script:Config.weeklyTargetHours * 3600
    if ($target -le 0) { return }
    $week = Get-WeekSec
    if ($script:WeekAlerted -and $week -lt $target) {
        # The weekly target was raised after the alert fired.
        $script:WeekAlerted = $false
        $script:Today.weekAlerted = $false
    }
    if (-not $script:WeekAlerted -and $week -ge $target) {
        $script:WeekAlerted = $true
        $script:Today.weekAlerted = $true
        Show-Alert 'Weekly target reached' ("You have worked {0} this week. Target was {1}." -f (Format-Dur $week), (Format-Target $script:Config.weeklyTargetHours))
        Save-Today
    }
}

function Update-UI {
    $t = $script:Today
    $target = $t.targetHours * 3600
    $ui.TxtWorked.Text = Format-Dur $t.workedSec
    $ui.TxtTarget.Text = if ($target -gt 0) { '/ ' + (Format-Target $t.targetHours) } else { '' }

    $pct = if ($target -gt 0) { [Math]::Min(1.0, $t.workedSec / $target) } else { 0.0 }
    $ui.BarFillCol.Width = New-Object System.Windows.GridLength($pct, [System.Windows.GridUnitType]::Star)
    $ui.BarRestCol.Width = New-Object System.Windows.GridLength((1 - $pct), [System.Windows.GridUnitType]::Star)

    $over = ($target -gt 0 -and $t.workedSec -ge $target)
    if ($target -le 0) { $ui.TxtRemain.Text = 'No target set' }
    elseif ($over) { $ui.TxtRemain.Text = 'Target reached - ' + (Format-Dur ($t.workedSec - $target)) + ' over' }
    else { $ui.TxtRemain.Text = (Format-Dur ($target - $t.workedSec)) + ' remaining' }
    # Weekly total: earlier days of this week plus today so far.
    $week = Get-WeekSec
    $weekTarget = [double]$script:Config.weeklyTargetHours * 3600
    $weekPct = if ($weekTarget -gt 0) { [Math]::Min(1.0, $week / $weekTarget) } else { 0.0 }
    $weekMet = ($weekTarget -gt 0 -and $week -ge $weekTarget)
    $ui.TxtWeek.Text = if ($weekTarget -le 0) { Format-Dur $week }
        elseif ($weekMet) { '{0} / {1} - {2} over' -f (Format-Dur $week), (Format-Target $script:Config.weeklyTargetHours), (Format-Dur ($week - $weekTarget)) }
        else { '{0} / {1} - {2} left' -f (Format-Dur $week), (Format-Target $script:Config.weeklyTargetHours), (Format-Dur ($weekTarget - $week)) }
    $ui.WeekFillCol.Width = New-Object System.Windows.GridLength($weekPct, [System.Windows.GridUnitType]::Star)
    $ui.WeekRestCol.Width = New-Object System.Windows.GridLength((1 - $weekPct), [System.Windows.GridUnitType]::Star)
    $ui.WeekFill.Background = if ($weekMet) { $script:Colors.green } else { $script:Colors.blue }
    $ui.TxtWeek.Foreground = if ($weekMet) { $script:Colors.green } else { $script:Colors.text }

    $ui.TxtStarted.Text = if ($t.startedAt) { 'Started ' + (Format-Clock $t.startedAt) } else { 'Not started yet' }
    $working = ($script:State -eq 'Active' -or $script:State -eq 'Agents working')
    $ui.TxtEnded.Text = if ($working) { 'Working now' } elseif ($t.endedAt) { 'Stopped ' + (Format-Clock $t.endedAt) } else { '' }
    $ui.TxtEnded.Foreground = if ($working) { $script:Colors.green } else { $script:Colors.text }
    $ui.Root.Background = if ($over) { $script:Colors.bgRed } else { $script:Colors.bg }
    $ui.BarFill.Background = if ($over) { $script:Colors.red } else { $script:Colors.green }

    $ui.TxtState.Text = $script:State
    $ui.Dot.Fill = switch ($script:State) {
        'Active' { $script:Colors.green }
        'Agents working' { $script:Colors.blue }
        'Paused' { $script:Colors.amber }
        'Not started' { $script:Colors.amber }
        default { $script:Colors.gray }
    }
    $label = if (-not $script:Started) { 'Start' } elseif ($script:Paused) { 'Resume' } else { 'Pause' }
    $ui.BtnPause.Content = $label
    $miPause.Text = $label

    Update-AppRows

    $tip = 'Work Tracker - ' + (Format-Dur $t.workedSec)
    if ($target -gt 0) { $tip += ' / ' + (Format-Target $t.targetHours) }
    $tray.Text = $tip

    # Taskbar button: time in the title (shown on hover) and a progress bar on the icon.
    $title = Format-Dur $t.workedSec
    if ($target -gt 0) { $title += ' / ' + (Format-Target $t.targetHours) }
    $window.Title = "$title - $($script:State) - Work Tracker"
    $tb = $window.TaskbarItemInfo
    if ($tb) {
        $tb.Description = $ui.TxtRemain.Text + ' | Week: ' + $ui.TxtWeek.Text
        $tb.ProgressValue = $pct
        $tb.ProgressState = if ($target -le 0) { 'None' }
            elseif ($over) { 'Error' }
            elseif ($script:Paused) { 'Paused' }
            else { 'Normal' }
    }
}

# True when a background-work process (e.g. a Claude agent) has been busy recently.
function Test-BackgroundBusy($now, $elapsed) {
    $bw = $script:Config.backgroundWork
    if (-not $bw -or -not $bw.enabled) { return $false }
    $current = @{}
    foreach ($name in @($bw.processes)) {
        $procName = ([string]$name) -replace '\.exe$', ''
        foreach ($p in [System.Diagnostics.Process]::GetProcessesByName($procName)) {
            try {
                $ms = $p.TotalProcessorTime.TotalMilliseconds
                $current[$p.Id] = $ms
                if ($elapsed -gt 0 -and $script:CpuPrev.ContainsKey($p.Id)) {
                    $pct = ($ms - $script:CpuPrev[$p.Id]) / ($elapsed * 10)
                    if ($pct -ge [double]$bw.cpuPercent) { $script:LastBusy = $now }
                }
            } catch { }
            $p.Dispose()
        }
    }
    $script:CpuPrev = $current
    return (($now - $script:LastBusy).TotalSeconds -le [double]$bw.graceSeconds)
}

function Invoke-Tick {
    $now = [DateTime]::UtcNow
    $delta = ($now - $script:LastTick).TotalSeconds
    $script:LastTick = $now
    if ($delta -lt 0 -or $delta -gt $script:MaxGap) { $delta = 0 }
    $busy = Test-BackgroundBusy $now $delta

    $dateKey = (Get-Date).ToString('yyyy-MM-dd')
    if ($dateKey -ne $script:Today.date) {
        Save-Today
        Start-Day $dateKey
    }
    $t = $script:Today

    $locked = [WtNative]::IsLocked()
    $present = (-not $locked) -and ([WtNative]::IdleSeconds() -lt ([double]$script:Config.idleMinutes * 60))
    $script:State = if (-not $script:Started) { 'Not started' }
        elseif ($script:Paused) { 'Paused' }
        elseif ($present) { 'Active' }
        elseif ($locked) { 'Locked' }
        elseif ($busy) { 'Agents working' }
        else { 'Idle' }
    if ($script:State -eq 'Active') { $t.workedSec += $delta }
    elseif ($script:State -eq 'Agents working') { $t.workedSec += $delta; $t.backgroundSec += $delta }
    if ($script:State -eq 'Active' -or $script:State -eq 'Agents working') {
        $clock = (Get-Date).ToString('HH:mm', $script:Inv)
        if (-not $t.startedAt) { $t.startedAt = $clock }
        $t.endedAt = $clock
    }

    # Which apps are running now: pinned apps by process name (they may have no window,
    # like Claude Code in a terminal), plus every app that has a window open.
    $runningNow = @{}
    $pinnedNames = @($script:Config.apps | ForEach-Object { $_.name })
    foreach ($app in $script:Config.apps) {
        foreach ($p in $app.processes) {
            $found = [System.Diagnostics.Process]::GetProcessesByName($p)
            if ($found.Length -gt 0) { $runningNow[$app.name] = $true }
            foreach ($f in $found) { $f.Dispose() }
        }
    }
    foreach ($entry in [WtNative]::AppWindows()) {
        $parts = $entry.Split("`t", 2)
        $appPid = [int]$parts[0]
        if ($appPid -eq $PID) { continue }
        try {
            $proc = [System.Diagnostics.Process]::GetProcessById($appPid)
            $appName = Get-AppName $proc $parts[1]
            $proc.Dispose()
            if ($script:Config.trackAllApps -or $pinnedNames -contains $appName) { $runningNow[$appName] = $true }
        } catch { }
    }

    # Which app is being used: the one owning the foreground window, while you are at the PC.
    $fgApp = $null
    if ($present -and -not [WtNative]::DesktopIsForeground()) {
        try {
            $fgPid = [WtNative]::ForegroundPid()
            if ($fgPid -gt 0 -and $fgPid -ne $PID) {
                $proc = [System.Diagnostics.Process]::GetProcessById($fgPid)
                $fgApp = Get-AppName $proc ([WtNative]::ForegroundTitle())
                $proc.Dispose()
                if (-not $script:Config.trackAllApps -and $pinnedNames -notcontains $fgApp) { $fgApp = $null }
            }
        } catch { }
    }
    if ($fgApp) { $runningNow[$fgApp] = $true }

    foreach ($name in $runningNow.Keys) {
        if (-not $t.apps.ContainsKey($name)) { $t.apps[$name] = @{ runningSec = 0.0; focusSec = 0.0 } }
        $t.apps[$name].runningSec += $delta
    }
    if ($fgApp) { $t.apps[$fgApp].focusSec += $delta }
    $script:RunningNow = $runningNow

    Test-Alerts
    Test-WeekAlert
    if (($now - $script:LastSave).TotalSeconds -ge 15) { Save-Today }
    Update-UI
}

function Invoke-SafeTick {
    try { Invoke-Tick } catch { Write-Log "Tick: $_" }
}

# ---------------------------------------------------------------- actions

function Set-Paused($value) {
    Invoke-SafeTick            # bank the time up to this moment under the old state
    $script:Paused = [bool]$value
    if (-not $script:Paused) { $script:Started = $true }
    Invoke-SafeTick
}

function Switch-Visible {
    if ($window.IsVisible -and $window.WindowState -ne 'Minimized') {
        $window.WindowState = 'Minimized'
        $script:UserHidden = $true
    } else {
        if (-not $window.IsVisible) { $window.Show() }
        $window.WindowState = 'Normal'
        [void]$window.Activate()
    }
}

# '8', '7.5', '7,5' or '7:30' -> hours as a number; $null when it is not a valid amount.
function ConvertFrom-HoursText($raw) {
    $raw = ([string]$raw).Trim()
    if ($raw -match '^(\d{1,3}):(\d{1,2})$') { return ([int]$Matches[1] + ([int]$Matches[2] / 60.0)) }
    $d = 0.0
    if ([double]::TryParse($raw.Replace(',', '.'), [System.Globalization.NumberStyles]::Float, $script:Inv, [ref]$d)) { return $d }
    return $null
}

function Set-WeekTargetFromInput {
    $hours = ConvertFrom-HoursText $ui.TxtWeekInput.Text
    if ($null -ne $hours -and $hours -ge 0 -and $hours -le 168) {
        $hours = [Math]::Round($hours, 4)
        if ($hours -ne [double]$script:Config.weeklyTargetHours) {
            $script:Config.weeklyTargetHours = $hours
            Save-Config
            Invoke-SafeTick
        }
    }
    $ui.TxtWeekInput.Text = ([Math]::Round([double]$script:Config.weeklyTargetHours, 2)).ToString('0.##', $script:Inv)
}

function Set-TargetFromInput($raw) {
    if ($null -eq $raw) { $raw = $ui.TxtTargetInput.Text }
    $hours = ConvertFrom-HoursText $raw
    if ($null -ne $hours -and $hours -ge 0 -and $hours -le 24) {
        $hours = [Math]::Round($hours, 4)
        if ($hours -ne $script:Today.targetHours) {
            $script:Today.targetHours = $hours
            $script:Config.targetHours = $hours
            Save-Config
            Invoke-SafeTick
            Save-Today
        }
    }
    $ui.TxtTargetInput.Text = ([Math]::Round($script:Today.targetHours, 2)).ToString('0.##', $script:Inv)
}

[xml]$greetXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Work Tracker" Width="400" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="True" ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" UseLayoutRounding="True">
  <Border x:Name="GRoot" CornerRadius="14" Background="#FA171B22" BorderBrush="#30FFFFFF" BorderThickness="1" Padding="30,26,30,24">
    <StackPanel>
      <TextBlock x:Name="GDate" Foreground="#9AA4B2" FontSize="12"/>
      <TextBlock x:Name="GHello" Foreground="White" FontSize="28" FontWeight="SemiBold" Margin="0,4,0,0"/>
      <TextBlock x:Name="GMessage" Foreground="#C3CAD4" FontSize="14" Margin="0,8,0,0" TextWrapping="Wrap"/>
      <StackPanel Orientation="Horizontal" Margin="0,20,0,0">
        <TextBlock Text="Today's target" Foreground="#9AA4B2" FontSize="13" VerticalAlignment="Center"/>
        <TextBox x:Name="GTarget" Width="56" Margin="10,0,6,0" Padding="4,3" FontSize="14"
                 Background="#22FFFFFF" Foreground="White" CaretBrush="White" BorderBrush="#40FFFFFF"
                 TextAlignment="Center" VerticalAlignment="Center"/>
        <TextBlock Text="hours" Foreground="#9AA4B2" FontSize="13" VerticalAlignment="Center"/>
      </StackPanel>
      <Grid Margin="0,22,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Button x:Name="GStart" Content="Start work" Cursor="Hand" FontSize="14" FontWeight="SemiBold" Foreground="#0B1F12">
          <Button.Template>
            <ControlTemplate TargetType="Button">
              <Border x:Name="B" Background="#4ADE80" CornerRadius="7" Padding="0,9">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="#6EE7A0"/></Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Button.Template>
        </Button>
        <Button x:Name="GLater" Grid.Column="1" Content="Not now" IsCancel="True" Cursor="Hand" FontSize="13" Foreground="#C3CAD4" Margin="10,0,0,0">
          <Button.Template>
            <ControlTemplate TargetType="Button">
              <Border x:Name="B" Background="#1FFFFFFF" CornerRadius="7" Padding="16,9">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="#40FFFFFF"/></Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Button.Template>
        </Button>
      </Grid>
    </StackPanel>
  </Border>
</Window>
'@

# The "start your work" window shown when the tracker starts (at login).
function Show-Greeting {
    $script:Greet = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $greetXaml))
    $g = $script:Greet
    $now = Get-Date
    $hello = if ($now.Hour -lt 5) { 'Working late' } elseif ($now.Hour -lt 12) { 'Good morning' } elseif ($now.Hour -lt 17) { 'Good afternoon' } else { 'Good evening' }
    $g.FindName('GDate').Text = $now.ToString('dddd, d MMMM', $script:Inv)
    $g.FindName('GHello').Text = "$hello!"
    $t = $script:Today
    $g.FindName('GMessage').Text = if ($t.workedSec -ge 60) {
        "Welcome back. You have worked $(Format-Dur $t.workedSec) so far today. Ready to continue?"
    } else {
        'Ready to start your work day? The timer begins when you press Start work.'
    }
    $weekSoFar = Get-WeekSec
    if ($weekSoFar -ge 60 -and [double]$script:Config.weeklyTargetHours -gt 0) {
        $g.FindName('GMessage').Text += " This week: $(Format-Dur $weekSoFar) of $(Format-Target $script:Config.weeklyTargetHours)."
    }
    $script:GreetTarget = $g.FindName('GTarget')
    $script:GreetTarget.Text = ([Math]::Round($t.targetHours, 2)).ToString('0.##', $script:Inv)
    $g.FindName('GStart').add_Click({
        try { Set-TargetFromInput $script:GreetTarget.Text } catch { Write-Log "Greeting target: $_" }
        Set-Paused $false
        $script:Greet.Close()
    })
    $g.FindName('GLater').add_Click({ $script:Greet.Close() })
    $g.FindName('GRoot').add_MouseLeftButtonDown({ try { $script:Greet.DragMove() } catch { } })
    $g.Show()
    [void]$g.Activate()
}

function Reset-Today {
    $t = $script:Today
    $msg = "Warning: this erases everything tracked today.`n`n" +
        "    Worked time:  $(Format-Dur $t.workedSec)`n" +
        "    Start and stop times`n" +
        "    Running and in-focus time for $($t.apps.Count) apps`n`n" +
        "Past days are not affected.`n`nReset today's tracking to zero?"
    # Default button is No, so an accidental Enter or Space does not wipe the day.
    $answer = [System.Windows.MessageBox]::Show($window, $msg, 'Reset today? - Work Tracker', 'YesNo', 'Warning', 'No')
    if ($answer -ne 'Yes') { return }
    # Keep a copy of what was erased, in case the reset was a mistake after all.
    try {
        Save-Today
        $copy = [ordered]@{ resetAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $script:Inv); date = $t.date; record = $script:Month[$t.date] }
        [System.IO.File]::AppendAllText((Join-Path $script:DataDir 'reset-backups.jsonl'), (($copy | ConvertTo-Json -Depth 6 -Compress) + "`r`n"), $script:Utf8)
    } catch { Write-Log "Reset backup: $_" }
    $t.workedSec = 0.0
    $t.backgroundSec = 0.0
    $t.startedAt = ''
    $t.endedAt = ''
    $t.weekAlerted = $false
    Update-WeekPrior
    $t.warned = $false
    $t.alerted = $false
    $t.lastRemindAt = 0.0
    foreach ($name in @($t.apps.Keys)) { $t.apps[$name] = @{ runningSec = 0.0; focusSec = 0.0 } }
    $script:LastTick = [DateTime]::UtcNow
    Save-Today
    Update-UI
}

function Show-History {
    Save-Today
    $rows = @()
    $first = Get-Date -Day 1
    foreach ($back in 0, 1, 2) {
        $m = Read-Month ($first.AddMonths(-$back).ToString('yyyy-MM'))
        foreach ($k in @($m.Keys)) { $rows += [pscustomobject]@{ date = $k; rec = $m[$k] } }
    }
    $rows = @($rows | Sort-Object date -Descending | Select-Object -First 30)

    # Columns for the pinned apps only; other apps are summarised in a "Most used" column.
    $appNames = @($script:Config.apps | ForEach-Object { $_.name })

    $win = New-Object System.Windows.Window
    $win.Title = 'Work Tracker - last 30 days'
    $win.Background = Get-Brush '#171B22'
    $win.FontFamily = 'Segoe UI'
    $win.SizeToContent = 'Width'
    $win.Height = 420
    $win.MinWidth = 320
    $win.WindowStartupLocation = 'CenterScreen'
    $win.Topmost = $true

    $g = New-Object System.Windows.Controls.Grid
    $g.Margin = New-Object System.Windows.Thickness(18, 14, 18, 14)
    $headers = @('Date', 'Started', 'Stopped', 'Worked', 'Target')
    foreach ($n in $appNames) { $headers += "$n running"; $headers += "$n focus" }
    $headers += 'Most used (in focus)'
    foreach ($h in $headers) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = [System.Windows.GridLength]::Auto
        [void]$g.ColumnDefinitions.Add($cd)
    }
    $addCell = {
        param($rowIdx, $colIdx, $text, $brush, $weight)
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $text
        $tb.Foreground = $brush
        $tb.FontSize = 12.5
        $tb.FontWeight = $weight
        $tb.Margin = New-Object System.Windows.Thickness(0, 4, 26, 4)
        if ($colIdx -gt 0) { $tb.HorizontalAlignment = 'Right' }
        [System.Windows.Controls.Grid]::SetRow($tb, $rowIdx)
        [System.Windows.Controls.Grid]::SetColumn($tb, $colIdx)
        [void]$g.Children.Add($tb)
    }
    [void]$g.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition))
    for ($c = 0; $c -lt $headers.Count; $c++) { & $addCell 0 $c $headers[$c] $script:Colors.muted 'SemiBold' }

    $ri = 1
    foreach ($row in $rows) {
        [void]$g.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition))
        $rec = $row.rec
        $worked = Get-Num $rec 'workedSec'
        $targetH = Get-Num $rec 'targetHours'
        $label = try { ([DateTime]::ParseExact($row.date, 'yyyy-MM-dd', $script:Inv)).ToString('ddd dd MMM', $script:Inv) } catch { $row.date }
        $met = ($targetH -gt 0 -and $worked -ge $targetH * 3600)
        & $addCell $ri 0 $label $script:Colors.text 'Normal'
        $started = if ($rec.Contains('startedAt') -and $rec['startedAt']) { Format-Clock $rec['startedAt'] } else { '-' }
        $ended = if ($rec.Contains('endedAt') -and $rec['endedAt']) { Format-Clock $rec['endedAt'] } else { '-' }
        & $addCell $ri 1 $started $script:Colors.text 'Normal'
        & $addCell $ri 2 $ended $script:Colors.text 'Normal'
        & $addCell $ri 3 (Format-Dur $worked) $(if ($met) { $script:Colors.green } else { $script:Colors.text }) 'SemiBold'
        & $addCell $ri 4 $(if ($targetH -gt 0) { Format-Target $targetH } else { '-' }) $script:Colors.muted 'Normal'
        $c = 5
        foreach ($n in $appNames) {
            $a = $null
            if ($rec.Contains('apps') -and $rec['apps'] -and $rec['apps'].Contains($n)) { $a = $rec['apps'][$n] }
            & $addCell $ri $c $(if ($a) { Format-Dur (Get-Num $a 'runningSec') } else { '-' }) $script:Colors.text 'Normal'
            & $addCell $ri ($c + 1) $(if ($a) { Format-Dur (Get-Num $a 'focusSec') } else { '-' }) $script:Colors.text 'Normal'
            $c += 2
        }
        $top = ''
        if ($rec.Contains('apps') -and $rec['apps']) {
            $apps = $rec['apps']
            $top = (@($apps.Keys | Where-Object { (Get-Num $apps[$_] 'focusSec') -ge 60 } |
                    Sort-Object { Get-Num $apps[$_] 'focusSec' } -Descending | Select-Object -First 4 |
                    ForEach-Object { '{0} {1}' -f $_, (Format-Dur (Get-Num $apps[$_] 'focusSec')) }) -join ',  ')
        }
        & $addCell $ri $c $(if ($top) { $top } else { '-' }) $script:Colors.muted 'Normal'
        $ri++
    }

    $sv = New-Object System.Windows.Controls.ScrollViewer
    $sv.VerticalScrollBarVisibility = 'Auto'
    $sv.Content = $g
    $win.Content = $sv
    $win.Resources.MergedDictionaries.Add((New-ScrollStyles))
    $script:HistoryWin = $win
    $win.Show()
    [void]$win.Activate()
}

function Stop-App {
    if ($script:Quitting) { return }
    $script:Quitting = $true
    try { $timer.Stop() } catch { }
    Invoke-SafeTick
    Save-Today
    try { $tray.Visible = $false; $tray.Dispose() } catch { }
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
}

# Renders a window to a PNG at 2x scale (used for tests and README screenshots).
function Save-Snapshot($path, $target) {
    try {
        if (-not $target) { $target = $window }
        $visual = $target
        if ($target.Content -is [System.Windows.FrameworkElement]) { $visual = $target.Content }
        $visual.UpdateLayout()
        $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap([int]($visual.ActualWidth * 2), [int]($visual.ActualHeight * 2), 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
        if ($target.Background -and $target.Background.ToString() -ne '#00FFFFFF') {
            # Opaque windows: paint the window background behind the content.
            $dv = New-Object System.Windows.Media.DrawingVisual
            $dc = $dv.RenderOpen()
            $dc.DrawRectangle($target.Background, $null, (New-Object System.Windows.Rect(0, 0, $visual.ActualWidth, $visual.ActualHeight)))
            $dc.Close()
            $rtb.Render($dv)
        }
        $rtb.Render($visual)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        [void]$enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $fs = [System.IO.File]::Create($path)
        $enc.Save($fs)
        $fs.Dispose()
    } catch { Write-Log "Save-Snapshot: $_" }
}

# ---------------------------------------------------------------- wiring

$ui.BtnPause.add_Click({ Set-Paused (-not $script:Paused) })
$ui.BtnHide.add_Click({ $window.WindowState = 'Minimized'; $script:UserHidden = $true })
$ui.BtnHistory.add_Click({ try { Show-History } catch { Write-Log "History: $_" } })
$ui.BtnReset.add_Click({ try { Reset-Today } catch { Write-Log "Reset: $_" } })

$ui.TxtTargetInput.Text = ([Math]::Round($script:Today.targetHours, 2)).ToString('0.##', $script:Inv)
$ui.TxtTargetInput.add_LostFocus({ try { Set-TargetFromInput } catch { Write-Log "Target: $_" } })
$ui.TxtTargetInput.add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Return') {
        try { Set-TargetFromInput } catch { Write-Log "Target: $_" }
        [System.Windows.Input.Keyboard]::ClearFocus()
        $e.Handled = $true
    }
})

$ui.TxtWeekInput.Text = ([Math]::Round([double]$script:Config.weeklyTargetHours, 2)).ToString('0.##', $script:Inv)
$ui.TxtWeekInput.add_LostFocus({ try { Set-WeekTargetFromInput } catch { Write-Log "Week target: $_" } })
$ui.TxtWeekInput.add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Return') {
        try { Set-WeekTargetFromInput } catch { Write-Log "Week target: $_" }
        [System.Windows.Input.Keyboard]::ClearFocus()
        $e.Handled = $true
    }
})

$ui.Root.add_MouseLeftButtonDown({
    try {
        $window.DragMove()
        $script:Config.windowLeft = [int]$window.Left
        $script:Config.windowTop = [int]$window.Top
        Save-Config
    } catch { }
})

$miShow.add_Click({ Switch-Visible })
$miPause.add_Click({ Set-Paused (-not $script:Paused) })
$miHistory.add_Click({ try { Show-History } catch { Write-Log "History: $_" } })
$miQuit.add_Click({ Stop-App })
$tray.add_MouseDoubleClick({ Switch-Visible })

$window.add_Loaded({
    $area = [System.Windows.SystemParameters]::WorkArea
    $left = $script:Config.windowLeft
    $top = $script:Config.windowTop
    $vs = New-Object System.Windows.Rect([System.Windows.SystemParameters]::VirtualScreenLeft, [System.Windows.SystemParameters]::VirtualScreenTop,
        [System.Windows.SystemParameters]::VirtualScreenWidth, [System.Windows.SystemParameters]::VirtualScreenHeight)
    $onScreen = ($null -ne $left -and $null -ne $top -and
        ([double]$left + 60) -lt $vs.Right -and ([double]$left + $window.ActualWidth - 60) -gt $vs.Left -and
        [double]$top -ge $vs.Top -and ([double]$top + 40) -lt $vs.Bottom)
    if ($onScreen) {
        $window.Left = [double]$left
        $window.Top = [double]$top
    } else {
        $window.Left = $area.Right - $window.ActualWidth - 20
        $window.Top = $area.Bottom - $window.ActualHeight - 20
    }
})
function Send-WidgetToDesktop {
    if ($script:Config.alwaysOnTop -or $window.WindowState -eq 'Minimized') { return }
    try {
        $h = (New-Object System.Windows.Interop.WindowInteropHelper $window).Handle
        if ($h -ne [IntPtr]::Zero) { [WtNative]::SendToBottom($h) }
    } catch { }
}
$window.Topmost = [bool]$script:Config.alwaysOnTop

# Keeps the widget visible on the desktop: "Show desktop" (Win+D) minimizes every window,
# so whenever the desktop has focus the widget is put back, without stealing focus.
$script:UserHidden = $false      # true after the Hide button, until the widget is restored
$script:RaisedOnDesktop = $false
$window.add_StateChanged({ if ($window.WindowState -ne 'Minimized') { $script:UserHidden = $false } })
$desktopTimer = New-Object System.Windows.Threading.DispatcherTimer
$desktopTimer.Interval = [TimeSpan]::FromMilliseconds(700)
$desktopTimer.add_Tick({
    try {
        if ($script:Config.alwaysOnTop -or $script:UserHidden -or -not $window.IsVisible) { return }
        if ([WtNative]::DesktopIsForeground()) {
            if (-not $script:RaisedOnDesktop -or $window.WindowState -eq 'Minimized') {
                $h = (New-Object System.Windows.Interop.WindowInteropHelper $window).Handle
                if ($h -ne [IntPtr]::Zero) { [WtNative]::ShowOnDesktop($h); $script:RaisedOnDesktop = $true }
            }
        } elseif ($script:RaisedOnDesktop) {
            $script:RaisedOnDesktop = $false
            if (-not $window.IsActive) { Send-WidgetToDesktop }
        }
    } catch { Write-Log "Desktop watcher: $_" }
})
$desktopTimer.Start()
$window.add_ContentRendered({ Send-WidgetToDesktop })
$window.add_Deactivated({ Send-WidgetToDesktop })
$window.add_Closing({ Stop-App })
# Save right away when the PC goes to sleep / hibernates, or when Windows shuts
# down, restarts or signs out, so nothing is lost if the process never comes back.
try {
    [Microsoft.Win32.SystemEvents]::add_PowerModeChanged({
        param($s, $e)
        try {
            if ($e.Mode -eq [Microsoft.Win32.PowerModes]::Suspend) {
                Invoke-SafeTick
                Save-Today
            } elseif ($e.Mode -eq [Microsoft.Win32.PowerModes]::Resume) {
                $script:LastTick = [DateTime]::UtcNow   # the time asleep is not work
            }
        } catch { Write-Log "PowerModeChanged: $_" }
    })
    [Microsoft.Win32.SystemEvents]::add_SessionEnding({
        try { Invoke-SafeTick; Save-Today } catch { Write-Log "SessionEnding: $_" }
    })
} catch { Write-Log "SystemEvents: $_" }
$window.Dispatcher.add_UnhandledException({
    param($s, $e)
    Write-Log "Unhandled: $($e.Exception)"
    $e.Handled = $true
})

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds([double]$script:Config.tickSeconds)
$timer.add_Tick({ Invoke-SafeTick })

if ($ExitAfterSeconds -gt 0) {
    $exitTimer = New-Object System.Windows.Threading.DispatcherTimer
    $exitTimer.Interval = [TimeSpan]::FromSeconds($ExitAfterSeconds)
    $exitTimer.add_Tick({
        $exitTimer.Stop()
        Invoke-SafeTick
        if ($SnapshotPath) {
            Save-Snapshot $SnapshotPath
            if ($script:Greet -and $script:Greet.IsVisible) { Save-Snapshot ($SnapshotPath -replace '\.png$', '-greeting.png') $script:Greet }
            if ($script:HistoryWin -and $script:HistoryWin.IsVisible) { Save-Snapshot ($SnapshotPath -replace '\.png$', '-history.png') $script:HistoryWin }
        }
        Stop-App
    })
    $exitTimer.Start()
}

Update-UI
$window.Show()
$timer.Start()
Invoke-SafeTick
if (-not $script:Started) {
    try { Show-Greeting } catch { Write-Log "Greeting: $_"; Set-Paused $false }
}
[System.Windows.Threading.Dispatcher]::Run()

if ($script:Mutex) { try { $script:Mutex.ReleaseMutex() } catch { } }
