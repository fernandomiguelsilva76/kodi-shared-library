@echo off
rem Opens the Kodi Shared Library dashboard in the browser (asks for administrator rights).
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs -WindowStyle Minimized"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-KodiDashboard.ps1"
