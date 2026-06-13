@echo off
REM Launches Linux Drive Mounter. The script self-elevates to Administrator.
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0LinuxDriveMounter.ps1"
