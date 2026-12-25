@echo off
setlocal
title Deadlock Mod Fixer
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Fix-DeadlockMods.ps1" %*
echo.
pause
