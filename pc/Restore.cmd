@echo off
rem Restore the Kodi shared library from a backup (asks for administrator rights).
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\KodiSharedLibrary\Restore-KodiDatabase.ps1"
