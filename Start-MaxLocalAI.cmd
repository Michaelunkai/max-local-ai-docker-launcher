@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-MaxLocalAI.ps1" %*
exit /b %ERRORLEVEL%
