@echo off
rem Update ARTIFEX: gets the latest setup branch and the original project
rem (github.com/sebastian93921/ARTIFEX), rebuilds and restarts. Your data, model and
rem password are kept. If the update clashes with the setup changes, nothing is changed.
rem   update-windows.cmd             update (double-click)
rem   update-windows.cmd -Rollback   go back to the version before the last update
rem The commands sit in one block because Windows reads a .cmd file while running it, and an
rem update can rewrite this file; a block is read in full before it runs.
setlocal EnableDelayedExpansion
(
  if /i "%~1"=="-Rollback" (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-windows.ps1" -Rollback
  ) else (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-windows.ps1" -Update
  )
  set "rc=!ERRORLEVEL!"
  pause
  exit /b !rc!
)
