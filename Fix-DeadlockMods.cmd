@echo off
setlocal
cd /d "%~dp0"
title Deadlock Mod Fixer
if not exist "%~dp0Fix-DeadlockMods.ps1" (
    echo Fix-DeadlockMods.ps1 is missing.
    echo Extract the whole DeadlockModFixer zip into a folder first, then run Fix-DeadlockMods.cmd.
    echo.
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Fix-DeadlockMods.ps1" %*
echo.
pause
