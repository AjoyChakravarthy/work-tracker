' Starts the Work Tracker widget without showing a console window.
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\WorkTracker.ps1"""
CreateObject("WScript.Shell").Run cmd, 0, False
