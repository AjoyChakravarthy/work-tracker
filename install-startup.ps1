# Adds (or with -Remove, deletes) a Startup shortcut so Work Tracker runs at Windows login.
param([switch]$Remove)

$link = Join-Path ([Environment]::GetFolderPath('Startup')) 'Work Tracker.lnk'

if ($Remove) {
    if (Test-Path $link) { Remove-Item -LiteralPath $link -Confirm:$false; "Removed $link" } else { 'No startup shortcut found.' }
    return
}

$shell = New-Object -ComObject WScript.Shell
$s = $shell.CreateShortcut($link)
$s.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
$s.Arguments = '"' + (Join-Path $PSScriptRoot 'Start-WorkTracker.vbs') + '"'
$s.WorkingDirectory = $PSScriptRoot
$s.Description = 'Work Hours Tracker widget'
$s.Save()
"Created $link"
