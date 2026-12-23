@echo off
rem Copyright (c) 2026 wolfloat
rem SPDX-License-Identifier: GPL-3.0-or-later
cd /d "%~dp0"
if not exist "%~dp0fill.ps1" (
  echo fill.ps1 was not found next to this file.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0fill.ps1"
if errorlevel 1 pause
