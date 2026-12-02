' Opens the Kodi Shared Library dashboard in the browser, with no console window.
' Asks for administrator rights (needed to read the library settings and run backups/restores).
' Normally the dashboard already runs (started with Windows) and this just opens the page.
' Otherwise it starts one that stops with its Stop button, or an hour after its page was closed.
Dim fso, shell, dir
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
Set shell = CreateObject("Shell.Application")
shell.ShellExecute "powershell.exe", _
    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\Start-KodiDashboard.ps1""", _
    dir, "runas", 0
