' Opens the Kodi Shared Library dashboard in the browser, with no console window.
' Asks for administrator rights (needed to read the library settings and run backups/restores).
' The dashboard stops with its Stop button, or by itself after an hour without use.
Dim fso, shell, dir
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
Set shell = CreateObject("Shell.Application")
shell.ShellExecute "powershell.exe", _
    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\Start-KodiDashboard.ps1""", _
    dir, "runas", 0
